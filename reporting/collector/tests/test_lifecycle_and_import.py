import json

import pytest

from collector.discover import run_status
from collector.import_tests import load_results, normalize_outcome, parse_utc
from collector.lifecycle import (InvalidTransitionError, is_allowed, should_reconcile_as_deleted,
                                 validate_transition)

ALLOWED = [
    ("Discovered", "UnderReview"), ("UnderReview", "Archived"), ("Archived", "Deleted"),
    ("Discovered", "Excluded"), ("UnderReview", "Excluded"), ("Archived", "Excluded"),
    ("Excluded", "Discovered"),
]
REJECTED = [
    ("Discovered", "Archived"), ("Discovered", "Deleted"), ("UnderReview", "Discovered"),
    ("Archived", "UnderReview"), ("Deleted", "Discovered"), ("Deleted", "Excluded"),
    ("Excluded", "Archived"), ("Discovered", "Discovered"), ("Archived", "Archived"),
]


@pytest.mark.parametrize("src, dst", ALLOWED)
def test_allowed_transitions(src, dst):
    validate_transition(src, dst)


@pytest.mark.parametrize("src, dst", REJECTED)
def test_rejected_transitions(src, dst):
    assert not is_allowed(src, dst)
    with pytest.raises(InvalidTransitionError):
        validate_transition(src, dst)


def test_unknown_stage_rejected():
    with pytest.raises(InvalidTransitionError):
        validate_transition("Discovered", "Purged")


@pytest.mark.parametrize("stage, exists, expected", [
    ("Archived", False, True),
    ("Archived", True, False),
    ("Discovered", False, False),
    ("UnderReview", False, False),
    ("Excluded", False, False),
])
def test_reconciliation_only_deletes_missing_archived(stage, exists, expected):
    assert should_reconcile_as_deleted(stage, exists) is expected


@pytest.mark.parametrize("ok, failed, status", [
    (22, 0, "Succeeded"), (20, 2, "PartiallySucceeded"), (0, 22, "Failed"), (0, 0, "Failed"),
])
def test_run_status(ok, failed, status):
    assert run_status(ok, failed) == status


def test_import_tests_normalisation(tmp_path):
    f = tmp_path / "latest.json"
    f.write_text(json.dumps([
        {"ScriptName": "Delete-CMPackages.ps1", "TestName": "t1", "Category": "Unit", "Outcome": "Passed",
         "DurationMs": 12.6, "Message": None, "RowCount": None, "ExecutedUtc": "2026-12-19T10:00:00.1234567Z"},
        {"ScriptName": "x.ps1", "TestName": "t2", "Category": "Integration", "Outcome": "NotRun",
         "DurationMs": "", "Message": "skipped", "RowCount": "3", "ExecutedUtc": "/Date(1766138400000)/"},
    ]), encoding="utf-8-sig")
    recs = load_results(f)
    assert [r["Outcome"] for r in recs] == ["Passed", "Skipped"]
    assert recs[0]["DurationMs"] == 13 and recs[1]["DurationMs"] is None
    assert recs[1]["RowCount"] == 3
    assert recs[0]["ExecutedUtc"].isoformat() == "2026-12-19T10:00:00.123456"
    assert recs[1]["ExecutedUtc"].year == 2025


def test_parse_utc_converts_offsets_and_bad_values():
    assert parse_utc("2026-12-19T10:00:00-05:00").hour == 15
    assert parse_utc("not a date") is None
    assert parse_utc(None) is None
    assert normalize_outcome("FAILED") == "Failed"


def test_load_settings_prefers_env_then_resources_xml(tmp_path):
    from collector.config import load_settings

    xml = tmp_path / "Resources.xml"
    xml.write_text('<sites><site1 uat="" sccmsqldbname="SCCM" sqlserver="NEO\\SQL" site="cas" '
                   'sccmserver="neo.example"/></sites>', encoding="utf-8")
    s = load_settings({"HK_RESOURCES_XML": str(xml)})
    assert s.site_code == "CAS" and s.cm_server == "NEO\\SQL" and s.cm_database == "SCCM"
    assert "Database=ConfigMgrHousekeeping;" in s.hk_conn and "ApplicationIntent=ReadOnly" in s.cm_conn
    s = load_settings({"HK_RESOURCES_XML": str(xml), "CM_DB_CONN": "Server=other;Database=CM_X",
                       "HK_SITE_CODE": "x01"})
    assert s.cm_server == "other" and s.site_code == "X01"
    with pytest.raises(ValueError):
        xml.write_text('<sites><site1 uat="" sccmsqldbname="" sqlserver="S" site="CAS" sccmserver="x"/></sites>',
                       encoding="utf-8")
        load_settings({"HK_RESOURCES_XML": str(xml)})
    xml.write_text('<sites><site1 uat="" sccmsqldbname="SCCM" sqlserver="S" site="CAS" sccmserver="x"/>'
                   '<reportingsql uat="" sqlserver="R" sqldbname="HousekeepingProd"/></sites>', encoding="utf-8")
    with pytest.raises(ValueError, match="only ConfigMgrHousekeeping is supported"):
        load_settings({"HK_RESOURCES_XML": str(xml)})


def test_reset_to_baseline_covers_every_table_and_requires_confirmation():
    import re
    from collector.config import REPO_ROOT

    db = REPO_ROOT / "reporting" / "database"
    tables = set(re.findall(r"CREATE TABLE hk\.(\w+)", (db / "010_tables.sql").read_text(encoding="utf-8")))
    reset = (db / "Reset-ToBaseline.sql").read_text(encoding="utf-8")
    deleted = set(re.findall(r"DELETE FROM hk\.(\w+);", reset))
    assert deleted == tables - {"StageTransition"}
    assert "MERGE hk.StageTransition" in reset
    guard = reset.index("SESSION_CONTEXT(N'hk.ConfirmReset')")
    assert guard < reset.index("BEGIN TRANSACTION") < reset.index("DELETE FROM")