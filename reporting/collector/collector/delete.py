"""`python -m collector delete [--dry-run]` – delete archived objects that are due.

An object is due when it is Archived, not Protected (SkipAutomationRemoval) and its
latest archive date is at least RETENTION_DAYS days ago – the same rule as the
reporting site's Deletion Plan. Each due object is deleted from ConfigMgr by
``PowerShell Scripts\\Remove-CMArchivedObject.ps1`` (ConfigMgr cmdlets), which re-reads
the object's comment/description and refuses to delete it if it is protected. Deleted
objects are then moved to the Deleted stage. Content source folders are not deleted.
"""
from __future__ import annotations

import datetime as dt
import logging
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .config import REPO_ROOT, Settings
from .db import HkDb, utc_now
from .retire import Runner, _parse_result

log = logging.getLogger("collector.delete")

# Keep in step with DELETION_PLAN_DAYS in reporting/app/views.py.
RETENTION_DAYS = 30
REMOVE_SCRIPT = REPO_ROOT / "PowerShell Scripts" / "Remove-CMArchivedObject.ps1"
DELETE_PROCESS = "Deletion of due archived objects (collector delete)"
DELETE_TIMEOUT_SECONDS = 900
# Statuses that need no action now and are not failures. NotFound objects are marked Deleted by the
# next discovery's reconciliation, which confirms their absence from the ConfigMgr database.
SKIPPED_STATUSES = frozenset({"NotFound", "Protected", "NotSupported"})

CANDIDATES_SQL = """
SELECT m.ObjectKey, m.ObjectType, m.ObjectId, m.ObjectName, m.IsProtected, a.LastArchivedUtc
FROM hk.ManagedObject m
OUTER APPLY (SELECT MAX(r.ArchivedUtc) AS LastArchivedUtc FROM hk.ArchiveRecord r WHERE r.ObjectKey = m.ObjectKey) a
WHERE m.LifecycleStage = N'Archived'
ORDER BY m.ObjectType, m.ObjectKey"""


@dataclass
class DeleteResult:
    status: str
    name: str | None = None
    message: str | None = None


@dataclass
class Candidates:
    due: list[dict[str, Any]]
    protected: list[dict[str, Any]]
    not_due: list[dict[str, Any]]
    undated: list[dict[str, Any]]


def due_date(archived: dt.datetime | None) -> dt.date | None:
    if archived is None:
        return None
    if archived.tzinfo:
        archived = archived.astimezone(dt.timezone.utc)
    return archived.date() + dt.timedelta(days=RETENTION_DAYS)


def classify(rows: list[dict[str, Any]], today: dt.date) -> Candidates:
    found = Candidates([], [], [], [])
    for row in rows:
        due = due_date(row.get("LastArchivedUtc"))
        if row.get("IsProtected"):
            found.protected.append(row)
        elif due is None:
            found.undated.append(row)
        elif due <= today:
            found.due.append(dict(row, DueDate=due))
        else:
            found.not_due.append(dict(row, DueDate=due))
    return found


def delete_in_configmgr(object_type: str, object_id: str, runner: Runner | None = None,
                        script: Path = REMOVE_SCRIPT) -> DeleteResult:
    """Run the deletion script for one object. Never raises."""
    runner = runner or subprocess.run
    cmd = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
           "-File", str(script), "-ObjectType", object_type, "-ObjectId", object_id]
    try:
        proc = runner(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace",
                      timeout=DELETE_TIMEOUT_SECONDS)
    except (OSError, subprocess.SubprocessError) as exc:
        return DeleteResult("Failed", message=f"Could not run {script.name}: {type(exc).__name__}: {exc}")
    data = _parse_result(proc.stdout)
    if data is None:
        detail = " ".join((proc.stderr or proc.stdout or "").split())[-500:]
        return DeleteResult("Failed", message=f"{script.name} returned no result (exit code {proc.returncode}). {detail}".strip())
    return DeleteResult(str(data.get("Status")), data.get("Name"), data.get("Message"))


def _label(row: dict[str, Any]) -> str:
    return f"{row['ObjectKey']} ({row.get('ObjectName')})"


def run_delete(settings: Settings, actor: str, dry_run: bool = False, runner: Runner | None = None,
               today: dt.date | None = None) -> int:
    """Delete every due Archived object from ConfigMgr and move it to Deleted."""
    today = today or dt.datetime.now(dt.timezone.utc).date()
    hk = HkDb(settings.hk_conn)
    started = utc_now()
    deleted = failed = 0
    notes: list[str] = []
    status = "Failed"
    try:
        found = classify(hk.query(CANDIDATES_SQL), today)
        hk.commit()
        for row in found.protected:
            log.warning("Skipping %s: Protected (SkipAutomationRemoval).", _label(row))
        for row in found.undated:
            log.warning("Skipping %s: no archive record, so no deletion date.", _label(row))
        summary = (f"{len(found.due)} due, {len(found.not_due)} not yet due, {len(found.protected)} Protected "
                   f"and {len(found.undated)} without an archive date skipped (retention {RETENTION_DAYS} days).")
        if dry_run:
            for row in found.due:
                log.info("Would delete %s (due %s)", _label(row), row["DueDate"].isoformat())
            log.info("Dry run: %s", summary)
            return 0
        notes.append(summary)
        for row in found.due:
            key = row["ObjectKey"]
            result = delete_in_configmgr(row["ObjectType"], row["ObjectId"], runner)
            if result.status == "Deleted":
                try:
                    hk.execute("EXEC hk.usp_TransitionStage @ObjectKey=?, @ToStage=N'Deleted', @Actor=?, "
                               "@Source=N'Deletion', @Notes=?",
                               [key, actor, f"Deleted from ConfigMgr by collector delete (due {row['DueDate']})."])
                    hk.commit()
                    deleted += 1
                    notes.append(f"{key} deleted from ConfigMgr: '{result.name or row.get('ObjectName')}'.")
                except Exception as exc:
                    hk.rollback()
                    failed += 1
                    notes.append(f"{key} deleted from ConfigMgr, but marking it Deleted failed: {type(exc).__name__}: "
                                 f"{exc} The next discovery reconciliation will mark it Deleted.")
            elif result.status in SKIPPED_STATUSES:
                notes.append(f"{key} not deleted ({result.status}): {result.message}")
            else:
                failed += 1
                notes.append(f"{key} NOT deleted ({result.status}): {result.message}")
            (log.info if result.status == "Deleted" else log.warning)("Delete %s: %s %s", key, result.status,
                                                                      result.message or "")
        status = "Succeeded" if not failed else ("PartiallySucceeded" if deleted else "Failed")
        log.info("Delete: %d deleted, %d failed. %s", deleted, failed, summary)
        return 0 if not failed else 1
    except Exception as exc:
        hk.rollback()
        notes.append(f"{type(exc).__name__}: {exc}")
        raise
    finally:
        if not dry_run:
            hk.record_stage_run("Deleted", DELETE_PROCESS, actor, started, status,
                                processed=deleted, failed=failed, notes="\n".join(notes)[:4000] or None)
        hk.close()
