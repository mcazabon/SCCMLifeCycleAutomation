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
