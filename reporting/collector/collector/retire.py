"""Retirement rename: prefix archived objects' ConfigMgr names with RETIRED_.

The collector only reads ConfigMgr through SQL, so the rename is delegated to
``PowerShell Scripts\\Rename-CMArchivedObject.ps1`` (ConfigMgr cmdlets) and the
new name is then written to hk.ManagedObject so archive exports match ConfigMgr.

`python -m collector retire [--object KEY]` renames every Archived object that
is not yet prefixed, which covers objects archived from the reporting site.
"""
from __future__ import annotations

import json
import logging
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

from .config import REPO_ROOT, Settings
from .db import HkDb, utc_now
from .mapping import MAX_NAME, parse_object_key

log = logging.getLogger("collector.retire")

RETIRED_PREFIX = "RETIRED_"
RENAME_SCRIPT = REPO_ROOT / "PowerShell Scripts" / "Rename-CMArchivedObject.ps1"
RETIRE_PROCESS = "Retire rename (RETIRED_ prefix)"
RENAME_TIMEOUT_SECONDS = 600
# Statuses after which the ConfigMgr name carries the prefix.
RETIRED_STATUSES = frozenset({"Renamed", "AlreadyRetired"})
# Statuses that need no action and are not failures.
SKIPPED_STATUSES = frozenset({"NotSupported"})

Runner = Callable[..., Any]


@dataclass
class RenameResult:
    status: str
    old_name: str | None = None
    new_name: str | None = None
    message: str | None = None

    @property
    def retired(self) -> bool:
        return self.status in RETIRED_STATUSES


def is_retired(name: str | None) -> bool:
    return bool(name) and name.upper().startswith(RETIRED_PREFIX)


def _parse_result(stdout: str) -> dict[str, Any] | None:
    for line in reversed((stdout or "").splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                data = json.loads(line)
            except ValueError:
                continue
            if isinstance(data, dict) and "Status" in data:
                return data
    return None


def rename_in_configmgr(object_type: str, object_id: str, runner: Runner | None = None,
                        script: Path = RENAME_SCRIPT) -> RenameResult:
    """Run the rename script for one object. Never raises."""
    runner = runner or subprocess.run
    cmd = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
           "-File", str(script), "-ObjectType", object_type, "-ObjectId", object_id, "-Prefix", RETIRED_PREFIX]
    try:
        proc = runner(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace",
                      timeout=RENAME_TIMEOUT_SECONDS)
    except (OSError, subprocess.SubprocessError) as exc:
        return RenameResult("Failed", message=f"Could not run {script.name}: {type(exc).__name__}: {exc}")
    data = _parse_result(proc.stdout)
    if data is None:
        detail = " ".join((proc.stderr or proc.stdout or "").split())[-500:]
        return RenameResult("Failed", message=f"{script.name} returned no result (exit code {proc.returncode}). {detail}".strip())
    return RenameResult(str(data.get("Status")), data.get("OldName"), data.get("NewName"), data.get("Message"))


def retire_object(hk: HkDb, managed: dict[str, Any], runner: Runner | None = None) -> RenameResult:
    """Rename one tracked object in ConfigMgr and record the new name in hk.ManagedObject."""
    result = rename_in_configmgr(managed["ObjectType"], managed["ObjectId"], runner)
    if result.retired and result.new_name and result.new_name != managed.get("ObjectName"):
        try:
            hk.execute("UPDATE hk.ManagedObject SET ObjectName = ? WHERE ObjectKey = ?",
                       [result.new_name[:MAX_NAME], managed["ObjectKey"]])
            hk.commit()
        except Exception as exc:
            hk.rollback()
            result.message = (f"{result.message or ''} Renamed in ConfigMgr, but updating hk.ManagedObject failed: "
                              f"{type(exc).__name__}: {exc}").strip()
    log_fn = log.info if result.retired or result.status in SKIPPED_STATUSES else log.warning
    log_fn("Retire %s: %s %s", managed["ObjectKey"], result.status, result.message or "")
    return result


def describe(object_key: str, result: RenameResult) -> str:
    if result.status == "Renamed":
        return f"{object_key} renamed in ConfigMgr: '{result.old_name}' -> '{result.new_name}'."
    if result.status == "AlreadyRetired":
        return f"{object_key} already named '{result.new_name}' in ConfigMgr."
    if result.status in SKIPPED_STATUSES:
        return f"{object_key} not renamed ({result.status}): {result.message}"
    return (f"{object_key} NOT renamed to {RETIRED_PREFIX}* ({result.status}): {result.message} "
            f"Retry with: python -m collector retire --object \"{object_key}\"")


def run_retire(settings: Settings, actor: str, object_key: str | None = None,
               runner: Runner | None = None) -> int:
    """Rename Archived objects that do not yet carry the RETIRED_ prefix."""
    if object_key:
        parse_object_key(object_key)
    hk = HkDb(settings.hk_conn)
    started = utc_now()
    renamed = failed = 0
    notes: list[str] = []
    status = "Failed"
    try:
        sql = ("SELECT ObjectKey, ObjectType, ObjectId, ObjectName, LifecycleStage FROM hk.ManagedObject "
               "WHERE LifecycleStage = N'Archived'")
        rows = hk.query(sql + (" AND ObjectKey = ?" if object_key else ""), [object_key] if object_key else [])
        hk.commit()
        if object_key and not rows:
            notes.append(f"{object_key} is not tracked or is not Archived; only Archived objects are renamed.")
            log.error(notes[-1])
            failed = 1
        pending = [r for r in rows if object_key or not is_retired(r.get("ObjectName"))]
        for row in pending:
            result = retire_object(hk, row, runner)
            if result.retired:
                renamed += 1
            elif result.status not in SKIPPED_STATUSES:
                failed += 1
            notes.append(describe(row["ObjectKey"], result))
        if not pending and not failed:
            notes.append("No Archived objects are waiting for the RETIRED_ prefix.")
        status = "Succeeded" if not failed else ("PartiallySucceeded" if renamed else "Failed")
        log.info("Retire: %d renamed/confirmed, %d failed, %d checked.", renamed, failed, len(pending))
        return 0 if not failed else 1
    except Exception as exc:
        hk.rollback()
        notes.append(f"{type(exc).__name__}: {exc}")
        raise
    finally:
        hk.record_stage_run("Archived", RETIRE_PROCESS, actor, started, status,
                            processed=renamed, failed=failed, notes="\n".join(notes)[:4000] or None)
        hk.close()
