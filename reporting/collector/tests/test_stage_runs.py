import datetime as dt
import json
import re
import sqlite3
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace

import pytest

import collector.archive as archive
import collector.delete as delete
import collector.discover as discover
from collector.cmqueries import archive_sections
from collector.config import Settings
from collector.db import HkDb

SETTINGS = Settings(hk_conn="hk", cm_conn="Server=cm;Database=CM_CAS", site_code="CAS",
                    rules_dir=Path("."), actor="collector")


class FakeHk(HkDb):
    def __init__(self, objects=(), rules=()):
        self.objects = list(objects)
        self.rules = list(rules)
        self.stage_runs = []
        self.statements = []

    def query(self, sql, params=()):
        if "FROM hk.ManagedObject WHERE ObjectKey" in sql:
            return [o for o in self.objects if o["ObjectKey"] == params[0]]
        if "WHERE LifecycleStage = N'UnderReview'" in sql:
            return [o for o in self.objects if o["LifecycleStage"] == "UnderReview"]
        if "WHERE m.LifecycleStage = N'Archived'" in sql:
            return [o for o in self.objects if o["LifecycleStage"] == "Archived"]
        if "FROM hk.RuleDefinition" in sql:
            return self.rules
        return []

    def execute(self, sql, params=()):
        self.statements.append(sql)
        if "usp_RecordStageRun" in sql:
            keys = ("Stage", "ProcessName", "Actor", "StartedUtc", "Status", "ObjectsProcessed", "ObjectsFailed",
                    "CollectionRunId", "Notes")
            self.stage_runs.append(dict(zip(keys, params)))
            return [{"StageRunId": len(self.stage_runs)}]
        if "usp_StartRun" in sql:
            return [{"RunId": 7}]
        if "usp_TransitionStage" in sql and getattr(self, "fail_transition", None) == params[0]:
            raise RuntimeError("transition failed")
        return []

    def commit(self):
        pass

    def rollback(self):
        pass

    def close(self):
        pass


class FakeCm:
    server_name, database_name = "cm", "CM_CAS"

    def __init__(self, _conn):
        pass

    def query(self, sql, params=()):
        return []

    def close(self):
        pass


def summary(hk):
    return [(r["Stage"], r["Status"], r["ObjectsProcessed"], r["ObjectsFailed"]) for r in hk.stage_runs]


def test_archive_attempt_failing_before_snapshot_is_recorded(monkeypatch):
    hk = FakeHk()
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "EXAMPLE\\admin") == 1
    assert summary(hk) == [("Archived", "Failed", 0, 1)]
    assert "not tracked" in hk.stage_runs[0]["Notes"]


def test_review_first_records_review_and_refused_archive(monkeypatch):
    hk = FakeHk(objects=[{"ObjectKey": "Package:CAS00001", "ObjectType": "Package", "ObjectId": "CAS00001",
                          "LifecycleStage": "Discovered"}])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", FakeCm)
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "EXAMPLE\\admin", review_first=True) == 1
    assert summary(hk) == [("UnderReview", "Succeeded", 1, 0), ("Archived", "Failed", 0, 1)]
    assert "refusing to archive" in hk.stage_runs[1]["Notes"]


def _bulk_objects():
    def obj(key, stage, protected=False):
        object_type, object_id = key.split(":")
        return {"ObjectKey": key, "ObjectType": object_type, "ObjectId": object_id, "ObjectName": object_id,
                "LifecycleStage": stage, "IsProtected": protected}
    return [obj("Package:CAS00001", "UnderReview"), obj("Package:CAS00002", "UnderReview", protected=True),
            obj("Package:CAS00003", "Discovered"), obj("Collection:CAS00004", "UnderReview"),
            obj("TaskSequence:CAS00005", "UnderReview")]


def test_archive_all_processes_only_unprotected_under_review_objects_and_continues_after_failures(monkeypatch):
    hk = FakeHk(objects=_bulk_objects())
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    calls = []

    def fake_run_archive(settings, key, actor, notes=None, **kwargs):
        calls.append((key, actor, kwargs["rename"]))
        if key == "Collection:CAS00004":
            raise RuntimeError("snapshot broke")
        return 1 if key == "Package:CAS00001" else 0

    monkeypatch.setattr(archive, "run_archive", fake_run_archive)
    assert archive.run_archive_all(SETTINGS, "Reviewer", rename=False) == 1
    assert calls == [("Package:CAS00001", "Reviewer", False), ("Collection:CAS00004", "Reviewer", False),
                     ("TaskSequence:CAS00005", "Reviewer", False)]


def test_archive_all_dry_run_changes_nothing(monkeypatch):
    hk = FakeHk(objects=_bulk_objects())
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "run_archive", lambda *a, **k: pytest.fail("dry run must not archive"))
    assert archive.run_archive_all(SETTINGS, "Reviewer", dry_run=True) == 0
    assert not hk.statements and not hk.stage_runs


def test_archive_all_end_to_end_archives_each_candidate(monkeypatch):
    hk = FakeHk(objects=[o for o in _bulk_objects() if o["ObjectType"] == "Package"])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", FakeCm)
    assert archive.run_archive_all(SETTINGS, "Reviewer", allow_missing=True, rename=False) == 0
    assert summary(hk) == [("Archived", "PartiallySucceeded", 1, 0)]
    assert "Package:CAS00001 archived" in hk.stage_runs[0]["Notes"]


def _archived_objects():
    def obj(key, archived_days_ago, protected=False, stage="Archived"):
        object_type, object_id = key.split(":")
        archived = None if archived_days_ago is None else dt.datetime(2026, 12, 20, 9) - dt.timedelta(days=archived_days_ago)
        return {"ObjectKey": key, "ObjectType": object_type, "ObjectId": object_id, "ObjectName": f"RETIRED_{object_id}",
                "LifecycleStage": stage, "IsProtected": protected, "LastArchivedUtc": archived}
    return [obj("Package:CAS00001", 45), obj("Package:CAS00002", 45, protected=True), obj("Package:CAS00003", 29),
            obj("Package:CAS00004", None), obj("Collection:CAS00005", 30), obj("TaskSequence:CAS00006", 31),
            obj("Application:ScopeId_1/Application_2", 60), obj("Package:CAS00008", 90, stage="UnderReview")]


class FakeRemover:
    def __init__(self, statuses):
        self.statuses = statuses
        self.calls = []

    def __call__(self, cmd, **kwargs):
        object_id = cmd[cmd.index("-ObjectId") + 1]
        self.calls.append((cmd[cmd.index("-ObjectType") + 1], object_id))
        status = self.statuses.get(object_id, "Deleted")
        return SimpleNamespace(returncode=0, stderr="", stdout=json.dumps({"Status": status, "Name": object_id,
                                                                            "Message": f"{status} message"}))


def test_delete_removes_only_due_unprotected_archived_objects_and_marks_them_deleted(monkeypatch):
    hk = FakeHk(objects=_archived_objects())
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    remover = FakeRemover({"CAS00006": "Protected"})
    assert delete.run_delete(SETTINGS, "Reviewer", runner=remover, today=dt.date(2026, 12, 20)) == 0
    assert remover.calls == [("Package", "CAS00001"), ("Collection", "CAS00005"), ("TaskSequence", "CAS00006"),
                             ("Application", "ScopeId_1/Application_2")]
    transitions = [s for s in hk.statements if "usp_TransitionStage" in s]
    assert len(transitions) == 3 and all("@ToStage=N'Deleted'" in s and "N'Deletion'" in s for s in transitions)
    assert summary(hk) == [("Deleted", "Succeeded", 3, 0)]
    notes = hk.stage_runs[0]["Notes"]
    assert "4 due, 1 not yet due, 1 Protected and 1 without an archive date" in notes
    assert "TaskSequence:CAS00006 not deleted (Protected)" in notes


def test_delete_continues_after_failures_and_reports_partial_success(monkeypatch):
    hk = FakeHk(objects=_archived_objects())
    hk.fail_transition = "Collection:CAS00005"
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    remover = FakeRemover({"CAS00001": "Failed"})
    assert delete.run_delete(SETTINGS, "Reviewer", runner=remover, today=dt.date(2026, 12, 20)) == 1
    assert len(remover.calls) == 4
    assert summary(hk) == [("Deleted", "PartiallySucceeded", 2, 2)]
    notes = hk.stage_runs[0]["Notes"]
    assert "Package:CAS00001 NOT deleted (Failed)" in notes
    assert "Collection:CAS00005 deleted from ConfigMgr, but marking it Deleted failed" in notes


def test_delete_dry_run_changes_nothing(monkeypatch):
    hk = FakeHk(objects=_archived_objects())
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    assert delete.run_delete(SETTINGS, "Reviewer", dry_run=True, runner=lambda *a, **k: pytest.fail("dry run ran"),
                             today=dt.date(2026, 12, 20)) == 0
    assert not hk.statements and not hk.stage_runs


def test_delete_preserves_failures_after_long_provider_diagnostics(monkeypatch):
    hk = FakeHk(objects=_archived_objects())
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(delete, "delete_in_configmgr", lambda object_type, object_id, runner:
                        delete.DeleteResult("Failed", message="HY007 " * 800 if object_type == "Collection"
                                            else f"Could not remove {object_id}"))
    assert delete.run_delete(SETTINGS, "Reviewer", today=dt.date(2026, 12, 20)) == 1
    notes = hk.stage_runs[0]["Notes"]
    assert "TaskSequence:CAS00006 NOT deleted (Failed): Could not remove CAS00006" in notes[4000:]


def test_delete_retention_override_makes_recent_archives_due_and_is_recorded(monkeypatch):
    hk = FakeHk(objects=_archived_objects())
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    remover = FakeRemover({})
    assert delete.run_delete(SETTINGS, "Reviewer", runner=remover, today=dt.date(2026, 12, 20),
                             retention_days=0) == 0
    assert ("Package", "CAS00003") in remover.calls and ("Package", "CAS00002") not in remover.calls
    notes = hk.stage_runs[0]["Notes"]
    assert "5 due, 0 not yet due, 1 Protected" in notes and "OVERRIDE of the standard 30 days" in notes


def test_archive_with_snapshot_issues_is_partial(monkeypatch):
    hk = FakeHk(objects=[{"ObjectKey": "Package:CAS00001", "ObjectType": "Package", "ObjectId": "CAS00001",
                          "LifecycleStage": "UnderReview"}])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", FakeCm)
    assert archive.run_archive(SETTINGS, "Package:CAS00001", "EXAMPLE\\admin", allow_missing=True) == 0
    assert summary(hk) == [("Archived", "PartiallySucceeded", 1, 0)]
    assert "was not found in CM_CAS" in hk.stage_runs[0]["Notes"]


@pytest.mark.parametrize("comment,built_in,broken_section,expected", [
    ("", False, False, None),
    ("Keep for recovery: SkipAutomationRemoval", False, False, "SkipAutomationRemoval"),
    ("", True, False, "built-in collection"),
    ("", None, False, "missing the ConfigMgr IsBuiltIn flag"),
    ("", False, True, "limitedCollections: RuntimeError: association view is unavailable"),
])
def test_collection_archive_captures_associations_but_only_transitions_target(
        monkeypatch, comment, built_in, broken_section, expected):
    collection_id = "CAS00123"
    key = f"Collection:{collection_id}"
    transitions = []

    class ArchiveHk(FakeHk):
        def execute(self, sql, params=()):
            if "usp_TransitionStage" in sql:
                transitions.append((params[0], json.loads(params[-1])))
            return super().execute(sql, params)

    class CollectionCm(FakeCm):
        def query(self, sql, params=()):
            assert params == [collection_id]
            if "v_Collections WHERE SiteID" in sql:
                return [{"CollectionID": 16777300, "SiteID": collection_id, "CollectionComment": comment,
                         "IsBuiltIn": built_in}]
            if "fn_DeploymentSummary" in sql:
                return [{"CollectionID": collection_id, "DeploymentID": "CAS00100", "PackageID": "CAS00008"}]
            if "v_FullCollectionMembership" in sql:
                return [{"ResourceID": 42}]
            if "LimitToCollectionID" in sql and broken_section:
                raise RuntimeError("association view is unavailable")
            if "vSMS_CollectionDependencies" in sql:
                return [{"SourceCollectionID": collection_id, "DependentCollectionID": "CAS00124",
                         "RelationshipType": 2}]
            return []

    hk = ArchiveHk(objects=[{"ObjectKey": key, "ObjectType": "Collection", "ObjectId": collection_id,
                             "LifecycleStage": "UnderReview"}])
    monkeypatch.setattr(archive, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(archive, "CmReader", CollectionCm)
    assert archive.run_archive(SETTINGS, key, "Reviewer", rename=False) == (1 if expected else 0)
    if expected:
        assert not transitions
        assert summary(hk) == [("Archived", "Failed", 0, 1)]
        assert expected in hk.stage_runs[0]["Notes"]
    else:
        [(transitioned, snapshot)] = transitions
        assert transitioned == key
        associations = snapshot["configMgr"]
        assert associations["deployments"][0]["PackageID"] == "CAS00008"
        assert associations["members"] == [{"ResourceID": 42}]
        assert associations["collectionDependencies"][0]["DependentCollectionID"] == "CAS00124"


def test_collection_relationship_queries_use_site_view_columns_and_scope_both_directions():
    target = "CAS00123"
    sections = dict(archive_sections("Collection", target))
    with closing(sqlite3.connect(":memory:")) as db:
        db.executescript("""
            CREATE TABLE v_Collections (CollectionID INTEGER, SiteID TEXT, CollectionName TEXT, LimitToCollectionID TEXT);
            INSERT INTO v_Collections VALUES (124, 'CAS00124', 'Child', 'CAS00123'), (125, 'CAS00125', 'Other', 'CAS00001');
            CREATE TABLE vSMS_CollectionDependencies
                (SourceCollectionID TEXT, DependentCollectionID TEXT, RelationshipType INTEGER);
            INSERT INTO vSMS_CollectionDependencies VALUES
                ('CAS00123', 'CAS00124', 1), ('CAS00125', 'CAS00123', 2),
                ('CAS00123', 'CAS00126', 3), ('CAS00125', 'CAS00126', 2);
        """)
        assert db.execute(sections["limitedCollections"], [target]).fetchall() == [("CAS00124", "Child")]
        assert set(db.execute(sections["collectionDependencies"], [target])) == {
            (target, "CAS00124", 1), ("CAS00125", target, 2), (target, "CAS00126", 3),
        }


def test_discover_connection_failure_records_failed_discovery_run(monkeypatch):
    hk = FakeHk()

    def no_connection(_conn):
        raise ConnectionError("Login failed")

    monkeypatch.setattr(discover, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(discover, "CmReader", no_connection)
    assert discover.run_discover(SETTINGS) == 1
    assert summary(hk) == [("Discovered", "Failed", 0, 0)]
    assert hk.stage_runs[0]["CollectionRunId"] == 7
    assert "Login failed" in hk.stage_runs[0]["Notes"]


def test_discover_records_discovery_and_reconciliation_runs(monkeypatch):
    hk = FakeHk()
    monkeypatch.setattr(discover, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(discover, "CmReader", FakeCm)
    discover.run_discover(SETTINGS)
    assert [(r["Stage"], r["CollectionRunId"]) for r in hk.stage_runs] == [("Discovered", 7), ("Deleted", 7)]
    assert hk.stage_runs[1]["Status"] == "Succeeded"
    assert "0 Archived object(s) marked Deleted" in hk.stage_runs[1]["Notes"]


class SqliteHk:
    """Real SQL for the collection key migration: an in-memory database attached as schema `hk`."""

    def __init__(self):
        self.db = sqlite3.connect(":memory:")
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
            ATTACH ':memory:' AS hk;
            CREATE TABLE hk.ManagedObject (ObjectKey TEXT PRIMARY KEY, ObjectType TEXT, ObjectId TEXT, ObjectName TEXT,
                SiteCode TEXT, ContentSource TEXT, SizeBytes INTEGER, FirstDiscoveredUtc TEXT, LastSeenUtc TEXT,
                LifecycleStage TEXT, StageChangedUtc TEXT, IsProtected INTEGER, ProtectionNote TEXT,
                ProtectionCheckedUtc TEXT, FolderPath TEXT);
            CREATE TABLE hk.DiscoveryFinding (FindingId INTEGER PRIMARY KEY, ObjectKey TEXT);
            CREATE TABLE hk.LifecycleEvent (EventId INTEGER PRIMARY KEY, ObjectKey TEXT);
            CREATE TABLE hk.ArchiveRecord (ArchiveId INTEGER PRIMARY KEY, ObjectKey TEXT);
        """)

    def add(self, object_id, stage, name="Pilots", **children):
        key = f"Collection:{object_id}"
        self.db.execute("INSERT INTO hk.ManagedObject VALUES (?, 'Collection', ?, ?, 'CAS', NULL, NULL, "
                        "'2026-01-01', '2026-12-01', ?, '2026-12-02', 0, NULL, NULL, '/Staging')",
                        [key, object_id, name, stage])
        for table, count in children.items():
            self.db.executemany(f"INSERT INTO hk.{table} (ObjectKey) VALUES (?)", [[key]] * count)

    def query(self, sql, params=()):
        return [dict(r) for r in self.db.execute(self._sqlite(sql), list(params))]

    def execute(self, sql, params=()):
        self.db.execute(self._sqlite(sql), list(params))
        return []

    @staticmethod
    def _sqlite(sql):
        return re.sub(r"\bN'", "'", sql)

    def commit(self):
        self.db.commit()

    def rollback(self):
        self.db.rollback()

    def keys(self, table="ManagedObject"):
        return sorted(r["ObjectKey"] for r in self.query(f"SELECT ObjectKey FROM hk.{table}"))


class SiteIdCm(FakeCm):
    def query(self, sql, params=()):
        assert sql == discover.COLLECTION_SITE_IDS_SQL
        return [{"CollectionID": 45, "SiteID": "CAS00045"}, {"CollectionID": 46, "SiteID": "CAS00046"}]


def test_legacy_collection_keys_move_to_site_id_with_their_history():
    hk = SqliteHk()
    hk.add("45", "Archived", DiscoveryFinding=2, LifecycleEvent=3, ArchiveRecord=1)
    hk.add("99", "Archived")
    hk.add("CAS00050", "Discovered")
    notes = discover.migrate_legacy_collection_keys(hk, SiteIdCm(None))
    assert hk.keys() == ["Collection:99", "Collection:CAS00045", "Collection:CAS00050"]
    [moved] = hk.query("SELECT * FROM hk.ManagedObject WHERE ObjectKey = 'Collection:CAS00045'")
    assert (moved["ObjectId"], moved["LifecycleStage"], moved["ObjectName"]) == ("CAS00045", "Archived", "Pilots")
    assert hk.keys("DiscoveryFinding") == ["Collection:CAS00045"] * 2
    assert hk.keys("LifecycleEvent") == ["Collection:CAS00045"] * 3
    assert hk.keys("ArchiveRecord") == ["Collection:CAS00045"]
    assert "Collection key migration: Collection:45 -> Collection:CAS00045." in notes
    assert any("Collection:99 has no matching collection" in n for n in notes)


def test_legacy_collection_key_merges_into_a_newly_discovered_record():
    hk = SqliteHk()
    hk.add("46", "Archived", name="Old name", ArchiveRecord=1)
    hk.add("CAS00046", "Discovered", name="Current name", DiscoveryFinding=1)
    notes = discover.migrate_legacy_collection_keys(hk, SiteIdCm(None))
    [merged] = hk.query("SELECT * FROM hk.ManagedObject")
    assert (merged["ObjectKey"], merged["LifecycleStage"], merged["ObjectName"]) == (
        "Collection:CAS00046", "Archived", "Current name")
    assert hk.keys("ArchiveRecord") == ["Collection:CAS00046"]
    assert any("merged" in n for n in notes)


def test_retire_migrates_a_legacy_collection_key_before_renaming(monkeypatch):
    import collector.retire as retire

    class StageHk(SqliteHk):
        stage_runs = []

        def record_stage_run(self, stage, process, actor, started, status, processed=0, failed=0, notes=None, **_):
            self.stage_runs.append((stage, status, processed, failed, notes))

        def close(self):
            pass

    hk = StageHk()
    hk.add("45", "Archived", ArchiveRecord=1)
    calls = []

    def runner(cmd, **_kwargs):
        calls.append(cmd[cmd.index("-ObjectId") + 1])
        return SimpleNamespace(returncode=0, stderr="", stdout=json.dumps(
            {"Status": "Renamed", "OldName": "Pilots", "NewName": "RETIRED_Pilots", "FolderStatus": "Moved",
             "FolderPath": "CAS:\\DeviceCollection\\Retired"}))

    monkeypatch.setattr(retire, "HkDb", lambda _conn: hk)
    monkeypatch.setattr(discover, "CmReader", SiteIdCm)
    assert retire.run_retire(SETTINGS, "collector", "Collection:45", runner=runner) == 0
    assert calls == ["CAS00045"]
    assert hk.keys() == ["Collection:CAS00045"] and hk.keys("ArchiveRecord") == ["Collection:CAS00045"]
    [row] = hk.query("SELECT ObjectName, FolderPath FROM hk.ManagedObject")
    assert (row["ObjectName"], row["FolderPath"]) == ("RETIRED_Pilots", "/Retired")
    assert "Collection:45 -> Collection:CAS00045" in hk.stage_runs[0][4]


def test_reconcile_skips_legacy_collection_keys():
    class ArchivedHk(FakeHk):
        def query(self, sql, params=()):
            if "LifecycleStage = N'Archived'" in sql:
                return [{"ObjectKey": "Collection:46", "ObjectType": "Collection", "ObjectId": "46"}]
            return super().query(sql, params)

    class ExistingCm(FakeCm):
        def query(self, sql, params=()):
            return [{"ObjectId": "CAS00046"}]

    hk = ArchivedHk()
    deleted, notes = discover.reconcile(hk, ExistingCm(None), 7, SETTINGS)
    assert deleted == [] and not any("usp_TransitionStage" in s for s in hk.statements)
    assert "internal collection number" in notes[0]


@pytest.mark.parametrize("deleted, failures, notes, expected", [
    (0, 0, 0, "Succeeded"),
    (2, 0, 1, "PartiallySucceeded"),
    (1, 1, 1, "PartiallySucceeded"),
    (0, 2, 2, "Failed"),
])
def test_reconcile_status(deleted, failures, notes, expected):
    assert discover.reconcile_status(deleted, failures, notes) == expected


def test_stage_run_recording_failure_never_raises():
    class BrokenHk(FakeHk):
        def execute(self, sql, params=()):
            raise RuntimeError("missing procedure")

    assert BrokenHk().record_stage_run("Archived", "p", "a", None, "Succeeded") is None
