import json
import subprocess
from types import SimpleNamespace

import collector.archive as archive
import collector.retire as retire
from test_stage_runs import SETTINGS, FakeHk, summary


class ArchiveCm:
    server_name, database_name = "cm", "CM_CAS"

    def __init__(self, _conn):
        pass

    def query(self, sql, params=()):
        return [{"PackageID": params[0], "Name": "Legacy Viewer"}]

    def close(self):
        pass


class RetireHk(FakeHk):
    def query(self, sql, params=()):
        if "LifecycleStage = N'Archived'" in sql:
            rows = [o for o in self.objects if o["LifecycleStage"] == "Archived"]
            return [o for o in rows if o["ObjectKey"] == params[0]] if params else rows
        return super().query(sql, params)


def ps_runner(*results, calls=None):
    """Fake subprocess.run returning the script's JSON line(s) in order."""
    queue = list(results)

    def run(cmd, **_kwargs):
        if calls is not None:
            calls.append(cmd)
        item = queue.pop(0)
        if isinstance(item, Exception):
            raise item
        stdout = item if isinstance(item, str) else "WARNING: noise\n" + json.dumps(item)
        return SimpleNamespace(stdout=stdout, stderr="", returncode=0)
    return run


def renamed(old, new):
    return {"Status": "Renamed", "OldName": old, "NewName": new, "Message": f"Renamed '{old}' to '{new}'."}


def name_updates(hk):
    return [s for s in hk.statements if s.startswith("UPDATE hk.ManagedObject SET ObjectName")]


def under_review(**extra):
    return {"ObjectKey": "Package:CAS00001", "ObjectType": "Package", "ObjectId": "CAS00001",
            "ObjectName": "Legacy Viewer", "LifecycleStage": "UnderReview", **extra}


def test_successful_archive_renames_with_retired_prefix(monkeypatch):
    hk = FakeHk(objects=[under_review()])
    calls = []
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", ArchiveCm)
    runner = ps_runner(renamed("Legacy Viewer", "RETIRED_Legacy Viewer"), calls=calls)
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "EXAMPLE\\admin", runner=runner) == 0
    cmd = calls[0]
    assert cmd[cmd.index("-File") + 1].endswith("Rename-CMArchivedObject.ps1")
    assert cmd[cmd.index("-ObjectType") + 1:cmd.index("-ObjectType") + 6] == [
        "Package", "-ObjectId", "CAS00001", "-Prefix", "RETIRED_"]
    assert len(name_updates(hk)) == 1
    assert summary(hk) == [("Archived", "Succeeded", 1, 0)]
    assert "'Legacy Viewer' -> 'RETIRED_Legacy Viewer'" in hk.stage_runs[0]["Notes"]


def test_failed_rename_keeps_archive_but_reports_partial(monkeypatch):
    hk = FakeHk(objects=[under_review()])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", ArchiveCm)
    runner = ps_runner({"Status": "Failed", "OldName": "Legacy Viewer", "NewName": None,
                        "Message": "Access denied"})
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "EXAMPLE\\admin", runner=runner) == 0
    assert any("@ToStage=N'Archived'" in s for s in hk.statements)
    assert not name_updates(hk)
    assert summary(hk) == [("Archived", "PartiallySucceeded", 1, 0)]
    assert "NOT renamed" in hk.stage_runs[0]["Notes"] and "collector retire --object" in hk.stage_runs[0]["Notes"]


def test_no_rename_and_refused_archive_never_run_the_script(monkeypatch):
    hk = FakeHk(objects=[under_review()])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", ArchiveCm)
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "x", rename=False, runner=ps_runner()) == 0
    assert "rename skipped" in hk.stage_runs[0]["Notes"]

    hk = FakeHk(objects=[under_review(LifecycleStage="Discovered")])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "x", runner=ps_runner()) == 1


def test_rename_script_problems_become_failed_results():
    assert retire.rename_in_configmgr("Package", "CAS00001", ps_runner("garbage only")).status == "Failed"
    res = retire.rename_in_configmgr("Package", "CAS00001", ps_runner(FileNotFoundError("powershell.exe")))
    assert res.status == "Failed" and "FileNotFoundError" in res.message
    res = retire.rename_in_configmgr("Package", "CAS00001", ps_runner(subprocess.TimeoutExpired("ps", 600)))
    assert res.status == "Failed"


def test_retire_sweep_renames_only_unprefixed_archived_objects(monkeypatch):
    objs = [
        {"ObjectKey": "Package:CAS00001", "ObjectType": "Package", "ObjectId": "CAS00001",
         "ObjectName": "Legacy Viewer", "LifecycleStage": "Archived"},
        {"ObjectKey": "Collection:CAS00101", "ObjectType": "Collection", "ObjectId": "CAS00101",
         "ObjectName": "retired_Old Pilots", "LifecycleStage": "Archived"},
        {"ObjectKey": "Deployment:16777301", "ObjectType": "Deployment", "ObjectId": "16777301",
         "ObjectName": "App deployment", "LifecycleStage": "Archived"},
        {"ObjectKey": "TaskSequence:CAS00042", "ObjectType": "TaskSequence", "ObjectId": "CAS00042",
         "ObjectName": "Win7 Capture", "LifecycleStage": "UnderReview"},
    ]
    hk = RetireHk(objects=objs)
    calls = []
    monkeypatch.setattr(retire, "HkDb", lambda _conn: hk)
    runner = ps_runner(renamed("Legacy Viewer", "RETIRED_Legacy Viewer"),
                       {"Status": "NotSupported", "Message": "Deployments have no editable name."}, calls=calls)
    assert retire.run_retire(SETTINGS, "collector", runner=runner) == 0
    assert [c[c.index("-ObjectId") + 1] for c in calls] == ["CAS00001", "16777301"]
    assert len(name_updates(hk)) == 1
    assert summary(hk) == [("Archived", "Succeeded", 1, 0)]


def test_retire_single_object_must_be_archived(monkeypatch):
    hk = RetireHk(objects=[under_review()])
    monkeypatch.setattr(retire, "HkDb", lambda _conn: hk)
    assert retire.run_retire(SETTINGS, "collector", "Package:CAS00001", runner=ps_runner()) == 1
    assert summary(hk) == [("Archived", "Failed", 0, 1)]
    assert "not Archived" in hk.stage_runs[0]["Notes"]
