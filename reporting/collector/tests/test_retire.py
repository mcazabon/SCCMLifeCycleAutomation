import json
import sqlite3
import subprocess
from contextlib import closing
from types import SimpleNamespace

import pytest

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


def renamed(old, new, folder="Moved"):
    return {"Status": "Renamed", "OldName": old, "NewName": new, "Message": f"Renamed '{old}' to '{new}'.",
            "FolderStatus": folder, "FolderPath": "CAS:\\Package\\Retired",
            "FolderMessage": "Access denied" if folder == "Failed" else None}


def name_updates(hk):
    return [s for s in hk.statements if s.startswith("UPDATE hk.ManagedObject SET ObjectName")]


@pytest.mark.parametrize("path,expected", [
    ("CAS:\\UserCollection\\Retired", "/Retired"),
    ("CAS:\\Package\\SCANTEST\\Retired", "/SCANTEST/Retired"),
    ("CAS:\\Package", "/"),
    (None, None),
    ("Retired", None),
])
def test_console_folder_converts_provider_path(path, expected):
    assert retire.console_folder(path) == expected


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
    assert cmd[cmd.index("-ObjectType") + 1:cmd.index("-ObjectType") + 8] == [
        "Package", "-ObjectId", "CAS00001", "-Prefix", "RETIRED_", "-RetiredFolder", "Retired"]
    assert len(name_updates(hk)) == 1
    assert summary(hk) == [("Archived", "Succeeded", 1, 0)]
    assert "'Legacy Viewer' -> 'RETIRED_Legacy Viewer'" in hk.stage_runs[0]["Notes"]
    assert "Moved to 'CAS:\\Package\\Retired'" in hk.stage_runs[0]["Notes"]


def test_failed_folder_move_keeps_rename_but_reports_partial(monkeypatch):
    hk = FakeHk(objects=[under_review()])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", ArchiveCm)
    runner = ps_runner(renamed("Legacy Viewer", "RETIRED_Legacy Viewer", folder="Failed"))
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "EXAMPLE\\admin", runner=runner) == 0
    assert len(name_updates(hk)) == 1
    assert summary(hk) == [("Archived", "PartiallySucceeded", 1, 0)]
    notes = hk.stage_runs[0]["Notes"]
    assert "NOT moved to the Retired folder (Failed): Access denied" in notes and "collector retire --object" in notes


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


@pytest.mark.parametrize("protected,broken_lookup,expected_error", [
    (False, False, None),
    (True, False, "SkipAutomationRemoval"),
    (False, True, "applicationReferences"),
])
def test_task_sequence_archive_captures_related_objects_without_retiring_them(
        monkeypatch, protected, broken_lookup, expected_error):
    task_id = "CAS00003"
    key = f"TaskSequence:{task_id}"
    transitions, calls = [], []

    class ArchiveHk(FakeHk):
        def execute(self, sql, params=()):
            if "@ToStage=N'Archived'" in sql:
                transitions.append((params[0], json.loads(params[-1])["configMgr"]))
            return super().execute(sql, params)

    class TaskSequenceCm(ArchiveCm):
        def query(self, sql, params=()):
            assert params == [task_id]
            if "vSMS_TaskSequencePackageEx" in sql:
                return [{"PkgID": task_id}]
            if any(view in sql for view in ("v_Program", "v_PackageStatusRootSummarizer", "fn_DeploymentSummary")):
                return []
            return [dict(row) for row in db.execute(sql, params)]

    obj = {"ObjectType": "TaskSequence", "ObjectKey": key, "ObjectId": task_id,
           "ObjectName": "Legacy Sequence", "LifecycleStage": "UnderReview"}
    hk = ArchiveHk(objects=[obj])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", TaskSequenceCm)
    with closing(sqlite3.connect(":memory:")) as db:
        db.row_factory = sqlite3.Row
        db.executescript("""
            CREATE TABLE v_Package (PackageID TEXT, Name TEXT, PkgSourcePath TEXT, Description TEXT);
            INSERT INTO v_Package VALUES ('CAS00003', 'Legacy Sequence', NULL, NULL),
                ('CAS00004', 'Child Sequence', NULL, NULL);
            CREATE TABLE v_TaskSequencePackage (PackageID TEXT, BootImageID TEXT);
            INSERT INTO v_TaskSequencePackage VALUES ('CAS00003', 'CAS00005');
            CREATE TABLE v_BootImagePackage (PackageID TEXT, Name TEXT, PkgSourcePath TEXT);
            INSERT INTO v_BootImagePackage VALUES ('CAS00005', 'Boot', 'source');
            CREATE TABLE v_TaskSequenceReferencesInfo (PackageID TEXT, ReferencePackageID TEXT);
            INSERT INTO v_TaskSequenceReferencesInfo VALUES
                ('CAS00003', 'CAS00004'), ('CAS00006', 'CAS00003'), ('CAS00006', 'CAS00005');
            CREATE TABLE v_TaskSequenceAppReferencesInfo (PackageID TEXT, RefAppModelName TEXT);
            INSERT INTO v_TaskSequenceAppReferencesInfo VALUES ('CAS00003', 'SelectedApp'), ('CAS00006', 'OtherApp');
            CREATE TABLE v_Advertisement (
                AdvertisementID TEXT, AdvertisementName TEXT, CollectionID TEXT, PackageID TEXT);
            INSERT INTO v_Advertisement VALUES
                ('CAS00007', 'Selected deployment', 'CAS00008', 'CAS00003'),
                ('CAS00009', 'Other deployment', 'CAS00010', 'CAS00006');
            CREATE TABLE v_Collections (CollectionID INTEGER, SiteID TEXT, CollectionName TEXT);
            INSERT INTO v_Collections VALUES (8, 'CAS00008', 'Pilot'), (10, 'CAS00010', 'Other');
        """)
        if protected:
            db.execute("UPDATE v_Package SET Description = 'SkipAutomationRemoval' WHERE PackageID = ?", [task_id])
        if broken_lookup:
            db.execute("DROP TABLE v_TaskSequenceAppReferencesInfo")
        runner = ps_runner(renamed("Legacy Sequence", "RETIRED_Legacy Sequence"), calls=calls)
        assert archive.run_archive(SETTINGS, key, "Reviewer", runner=runner) == int(expected_error is not None)
    if expected_error:
        assert not transitions and not calls
        assert summary(hk) == [("Archived", "Failed", 0, 1)]
        assert expected_error in hk.stage_runs[0]["Notes"]
    else:
        [(transitioned, snapshot)] = transitions
        assert transitioned == key
        assert [row["PackageID"] for row in snapshot["referencedPackages"]] == ["CAS00004"]
        assert [row["PackageID"] for row in snapshot["bootImage"]] == ["CAS00005"]
        assert [row["PackageID"] for row in snapshot["referencedByTaskSequences"]] == ["CAS00006"]
        assert [row["RefAppModelName"] for row in snapshot["applicationReferences"]] == ["SelectedApp"]
        assert [(row["AdvertisementID"], row["CollectionName"]) for row in snapshot["deploymentTargets"]] == [
            ("CAS00007", "Pilot")]
        [command] = calls
        assert command[command.index("-ObjectId") + 1] == task_id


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


def test_retire_sweep_renames_and_moves_every_archived_object(monkeypatch):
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
                       {"Status": "AlreadyRetired", "OldName": "retired_Old Pilots", "NewName": "retired_Old Pilots",
                        "FolderStatus": "Moved", "FolderPath": "CAS:\\DeviceCollection\\Retired"},
                       {"Status": "NotSupported", "Message": "Deployments have no editable name."}, calls=calls)
    assert retire.run_retire(SETTINGS, "collector", runner=runner) == 0
    assert [c[c.index("-ObjectId") + 1] for c in calls] == ["CAS00001", "CAS00101", "16777301"]
    assert len(name_updates(hk)) == 1
    assert summary(hk) == [("Archived", "Succeeded", 2, 0)]
    assert "Moved to 'CAS:\\DeviceCollection\\Retired'" in hk.stage_runs[0]["Notes"]


def test_retire_sweep_counts_a_failed_folder_move_as_failed(monkeypatch):
    obj = {"ObjectKey": "Package:CAS00001", "ObjectType": "Package", "ObjectId": "CAS00001",
           "ObjectName": "RETIRED_Legacy Viewer", "LifecycleStage": "Archived"}
    hk = RetireHk(objects=[obj])
    monkeypatch.setattr(retire, "HkDb", lambda _conn: hk)
    runner = ps_runner({"Status": "AlreadyRetired", "NewName": "RETIRED_Legacy Viewer",
                        "FolderStatus": "Failed", "FolderMessage": "Folder not found"})
    assert retire.run_retire(SETTINGS, "collector", runner=runner) == 1
    assert summary(hk) == [("Archived", "Failed", 0, 1)]


def test_retire_single_object_must_be_archived(monkeypatch):
    hk = RetireHk(objects=[under_review()])
    monkeypatch.setattr(retire, "HkDb", lambda _conn: hk)
    assert retire.run_retire(SETTINGS, "collector", "Package:CAS00001", runner=ps_runner()) == 1
    assert summary(hk) == [("Archived", "Failed", 0, 1)]
    assert "not Archived" in hk.stage_runs[0]["Notes"]
