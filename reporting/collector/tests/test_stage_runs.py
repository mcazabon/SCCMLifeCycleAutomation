import json
import sqlite3
from contextlib import closing
from pathlib import Path

import pytest

import collector.archive as archive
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
            if "v_Collections WHERE CollectionID" in sql:
                return [{"CollectionID": collection_id, "CollectionComment": comment, "IsBuiltIn": built_in}]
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
            CREATE TABLE v_Collections (CollectionID TEXT, CollectionName TEXT, LimitToCollectionID TEXT);
            INSERT INTO v_Collections VALUES ('CAS00124', 'Child', 'CAS00123'), ('CAS00125', 'Other', 'CAS00001');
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
