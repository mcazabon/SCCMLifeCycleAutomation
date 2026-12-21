import pytest

from collector.cmqueries import FOLDER_SQL, PROTECTION_SQL, Enricher
from collector.discover import refresh_protection
from collector.mapping import MappedObject, protection_note
from collector.sqlguard import assert_read_only

COMMENTS = {
    "collectionComment": [{"ObjectId": "CAS00100", "Comment": "Pilot - SkipAutomationRemoval (owner: EUC)"}],
    "packageComment": [{"ObjectId": "CAS00200", "Comment": "skipautomationremoval"},
                       {"ObjectId": "CAS00201", "Comment": "Win11 deployment task sequence"},
                       {"ObjectId": "CAS00202", "Comment": None}],
    "applicationComment": [{"ObjectId": "ScopeId_1/Application_1", "Comment": "Retired"},
                           {"ObjectId": "ScopeId_1/Application_1", "Comment": "Keep: SkipAutomationRemoval"}],
}


def fake_query(sql):
    group = next(g for g, s in PROTECTION_SQL.values() if s == sql)
    return COMMENTS[group]


def test_protection_note_matches_marker_case_insensitively():
    assert protection_note(None, "Keep\n  SKIPAUTOMATIONREMOVAL  ") == "Keep SKIPAUTOMATIONREMOVAL"
    assert protection_note("Skip automation removal", "") is None


def test_protection_queries_are_read_only():
    for _, sql in PROTECTION_SQL.values():
        assert_read_only(sql)


@pytest.mark.parametrize("object_type,object_id,expected", [
    ("Collection", "CAS00100", True),
    ("TaskSequence", "cas00200", True),
    ("TaskSequence", "CAS00201", False),
    ("Package", "CAS00202", False),
    ("Application", "ScopeId_1/Application_1", True),
    ("Deployment", "16777220", None),
])
def test_enricher_protection_by_type(object_type, object_id, expected):
    flag, note = Enricher(fake_query).protection(object_type, object_id)
    assert flag is expected
    assert (note is not None) == bool(expected)


def test_rule_row_description_is_used_and_failed_lookup_is_unknown():
    def broken(_sql):
        raise RuntimeError("view missing")

    enricher = Enricher(broken)
    obj = MappedObject("Collection", "CAS00300", "x", "CAS", details={"CollectionComment": "SkipAutomationRemoval"})
    enricher.protect(obj)
    assert obj.is_protected is True
    assert enricher.protection("Collection", "CAS00301") == (None, None)
    assert "collectionComment" in enricher.errors


class SweepHk:
    def __init__(self, rows):
        self.rows, self.updates = rows, []

    def query(self, sql, params=()):
        return self.rows

    def execute(self, sql, params=()):
        self.updates.append(params)

    def commit(self):
        pass

    def rollback(self):
        pass


def test_refresh_protection_updates_tracked_objects_not_found_this_run():
    hk = SweepHk([
        {"ObjectKey": "TaskSequence:CAS00200", "ObjectType": "TaskSequence", "ObjectId": "CAS00200", "IsProtected": False},
        {"ObjectKey": "Package:CAS00201", "ObjectType": "Package", "ObjectId": "CAS00201", "IsProtected": True},
        {"ObjectKey": "Collection:CAS00100", "ObjectType": "Collection", "ObjectId": "CAS00100", "IsProtected": False},
        {"ObjectKey": "Deployment:1", "ObjectType": "Deployment", "ObjectId": "1", "IsProtected": False},
    ])
    checked, protected, notes = refresh_protection(hk, Enricher(fake_query), skip_keys={"Collection:CAS00100"})
    assert (checked, protected, notes) == (2, 1, [])
    assert [(p[0], p[2]) for p in hk.updates] == [(True, "TaskSequence:CAS00200"), (False, "Package:CAS00201")]


def folder_query(sql):
    if sql == FOLDER_SQL:
        return [{"ObjectId": "CAS00200", "ObjectPath": "/SCANTEST/Production"},
                {"ObjectId": "ScopeId_1/Application_1", "ObjectPath": "/Retired"}]
    return fake_query(sql)


@pytest.mark.parametrize("object_type,object_id,expected", [
    ("TaskSequence", "cas00200", "/SCANTEST/Production"),
    ("Application", "ScopeId_1/Application_1", "/Retired"),
    ("Collection", "CAS00100", "/"),
    ("Deployment", "16777220", None),
    ("SoftwareUpdateGroup", "1234", None),
])
def test_enricher_folder_path(object_type, object_id, expected):
    assert Enricher(folder_query).folder_path(object_type, object_id) == expected


def test_failed_folder_lookup_is_unknown_not_root():
    enricher = Enricher(fake_query)
    assert enricher.folder_path("Package", "CAS00201") is None
    assert "folder" in enricher.errors


def test_refresh_protection_also_updates_changed_folder():
    hk = SweepHk([
        {"ObjectKey": "TaskSequence:CAS00200", "ObjectType": "TaskSequence", "ObjectId": "CAS00200",
         "IsProtected": True, "FolderPath": "/"},
        {"ObjectKey": "Package:CAS00201", "ObjectType": "Package", "ObjectId": "CAS00201",
         "IsProtected": False, "FolderPath": "/"},
    ])
    refresh_protection(hk, Enricher(folder_query), skip_keys=set())
    assert ["/SCANTEST/Production", "TaskSequence:CAS00200"] in hk.updates
    assert not any(p[0] == "/" for p in hk.updates)
