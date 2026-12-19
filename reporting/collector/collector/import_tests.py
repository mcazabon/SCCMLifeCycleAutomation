"""`python -m collector import-tests <path>` – import Pester results JSON."""
from __future__ import annotations

import datetime as dt
import json
import logging
import re
from pathlib import Path
from typing import Any

from .config import REPO_ROOT, Settings
from .db import HkDb

log = logging.getLogger("collector.import_tests")

DEFAULT_RESULTS = REPO_ROOT / "tests" / "results" / "latest.json"

_OUTCOMES = {
    "passed": "Passed", "pass": "Passed", "success": "Passed", "succeeded": "Passed",
    "failed": "Failed", "fail": "Failed", "error": "Failed", "failure": "Failed",
    "skipped": "Skipped", "skip": "Skipped", "notrun": "Skipped", "inconclusive": "Skipped",
    "pending": "Skipped", "ignored": "Skipped",
}
_MS_DATE = re.compile(r"^/Date\((-?\d+)(?:[+-]\d{4})?\)/$")


def normalize_outcome(value: Any) -> str:
    s = str(value or "").strip()
    return _OUTCOMES.get(s.replace(" ", "").lower(), s[:10] or "Unknown")


def parse_utc(value: Any) -> dt.datetime | None:
    """ISO-8601 or PowerShell 5.1 '/Date(ms)/' -> naive UTC datetime."""
    if value in (None, ""):
        return None
    if isinstance(value, dict) and "value" in value:  # ConvertTo-Json of a DateTime with extra props
        value = value["value"]
    s = str(value).strip()
    m = _MS_DATE.match(s)
    if m:
        return dt.datetime(1970, 1, 1) + dt.timedelta(milliseconds=int(m.group(1)))
    s = re.sub(r"(\.\d{6})\d+", r"\1", s.replace("Z", "+00:00"))
    try:
        d = dt.datetime.fromisoformat(s)
    except ValueError:
        return None
    if d.tzinfo is not None:
        d = d.astimezone(dt.timezone.utc).replace(tzinfo=None)
    return d


def _int(value: Any) -> int | None:
    try:
        return None if value in (None, "") else int(round(float(value)))
    except (TypeError, ValueError):
        return None


def _str(value: Any, limit: int | None = None) -> str | None:
    if value is None:
        return None
    s = str(value)
    return s[:limit] if limit else s


def load_results(path: Path) -> list[dict[str, Any]]:
    data = json.loads(path.read_text(encoding="utf-8-sig"))
    if isinstance(data, dict):
        data = data.get("results") or data.get("Results") or [data]
    if not isinstance(data, list):
        raise ValueError("Expected a JSON array of test results.")
    return [normalize_record(r) for r in data if isinstance(r, dict)]


def normalize_record(r: dict[str, Any]) -> dict[str, Any]:
    return {
        "ScriptName": _str(r.get("ScriptName") or "(unknown)", 260),
        "TestName": _str(r.get("TestName") or "(unnamed)", 400),
        "Category": _str(r.get("Category"), 20),
        "Outcome": normalize_outcome(r.get("Outcome")),
        "DurationMs": _int(r.get("DurationMs")),
        "Message": _str(r.get("Message")),
        "RowCount": _int(r.get("RowCount")),
        "ExecutedUtc": parse_utc(r.get("ExecutedUtc")),
    }


def run_import_tests(settings: Settings, path: Path | None) -> int:
    path = Path(path) if path else DEFAULT_RESULTS
    if not path.is_file():
        log.warning("Test results file not found: %s - nothing imported (run the Pester tests first).", path)
        return 0
    records = load_results(path)
    if not records:
        log.warning("No test results in %s - nothing imported.", path)
        return 0
    batch = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)
    hk = HkDb(settings.hk_conn)
    try:
        cur = hk.conn.cursor()
        cur.executemany(
            "INSERT hk.ScriptTestResult (ImportBatchUtc, ScriptName, TestName, Category, Outcome, DurationMs, "
            "Message, [RowCount], ExecutedUtc) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [(batch, r["ScriptName"], r["TestName"], r["Category"], r["Outcome"], r["DurationMs"],
              r["Message"], r["RowCount"], r["ExecutedUtc"]) for r in records])
        cur.close()
        hk.commit()
    finally:
        hk.close()
    counts: dict[str, int] = {}
    for r in records:
        counts[r["Outcome"]] = counts.get(r["Outcome"], 0) + 1
    log.info("Imported %d test result(s) from %s as batch %s: %s", len(records), path, batch.isoformat(), counts)
    return 0
