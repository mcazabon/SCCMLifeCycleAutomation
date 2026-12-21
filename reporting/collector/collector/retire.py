"""Retirement: prefix archived objects' ConfigMgr names with RETIRED_ and move
them into the Retired console folder.

The collector only reads ConfigMgr through SQL, so the rename and folder move are
delegated to ``PowerShell Scripts\\Rename-CMArchivedObject.ps1`` (ConfigMgr cmdlets)
and the new name is then written to hk.ManagedObject so archive exports match ConfigMgr.

`python -m collector retire [--object KEY]` re-checks every Archived object (the
script is idempotent), which covers objects archived from the reporting site and
objects renamed before the folder move existed.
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
from .discover import ensure_collection_keys
from .mapping import MAX_NAME, parse_object_key

log = logging.getLogger("collector.retire")

RETIRED_PREFIX = "RETIRED_"
RETIRED_FOLDER = "Retired"
RENAME_SCRIPT = REPO_ROOT / "PowerShell Scripts" / "Rename-CMArchivedObject.ps1"
RETIRE_PROCESS = "Retire rename (RETIRED_ prefix) and Retired folder move"
RENAME_TIMEOUT_SECONDS = 600
# Statuses after which the ConfigMgr name carries the prefix.
RETIRED_STATUSES = frozenset({"Renamed", "AlreadyRetired"})
# Statuses that need no action and are not failures.
SKIPPED_STATUSES = frozenset({"NotSupported"})
# Folder statuses that are not failures.
FOLDER_OK_STATUSES = frozenset({"Moved", "AlreadyInFolder", "NotSupported"})

Runner = Callable[..., Any]


@dataclass
class RenameResult:
    status: str
    old_name: str | None = None
    new_name: str | None = None
    message: str | None = None
    folder_status: str | None = None
    folder_path: str | None = None
    folder_message: str | None = None

    @property
    def retired(self) -> bool:
        return self.status in RETIRED_STATUSES

    @property
    def complete(self) -> bool:
        """Renamed and in the Retired folder (or no folder applies)."""
        return self.retired and self.folder_status in FOLDER_OK_STATUSES

    @property
    def ok(self) -> bool:
        return self.complete or self.status in SKIPPED_STATUSES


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
           "-File", str(script), "-ObjectType", object_type, "-ObjectId", object_id, "-Prefix", RETIRED_PREFIX,
           "-RetiredFolder", RETIRED_FOLDER]
    try:
        proc = runner(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace",
                      timeout=RENAME_TIMEOUT_SECONDS)
    except (OSError, subprocess.SubprocessError) as exc:
        return RenameResult("Failed", message=f"Could not run {script.name}: {type(exc).__name__}: {exc}")
    data = _parse_result(proc.stdout)
    if data is None:
        detail = " ".join((proc.stderr or proc.stdout or "").split())[-500:]
        return RenameResult("Failed", message=f"{script.name} returned no result (exit code {proc.returncode}). {detail}".strip())
    return RenameResult(str(data.get("Status")), data.get("OldName"), data.get("NewName"), data.get("Message"),
                        data.get("FolderStatus"), data.get("FolderPath"), data.get("FolderMessage"))


def console_folder(provider_path: str | None) -> str | None:
    r"""'CAS:\UserCollection\Retired' -> '/Retired' (the ObjectPath form ConfigMgr reports)."""
    parts = [p for p in str(provider_path or "").replace("/", "\\").split("\\") if p]
    if len(parts) < 2 or not parts[0].endswith(":"):
        return None
    return "/" + "/".join(parts[2:])


def retire_object(hk: HkDb, managed: dict[str, Any], runner: Runner | None = None) -> RenameResult:
    """Rename one tracked object in ConfigMgr, move it to the Retired folder and record the new name/folder."""
    result = rename_in_configmgr(managed["ObjectType"], managed["ObjectId"], runner)
    updates: dict[str, str] = {}
    if result.retired and result.new_name and result.new_name != managed.get("ObjectName"):
        updates["ObjectName"] = result.new_name[:MAX_NAME]
    folder = console_folder(result.folder_path) if result.folder_status in ("Moved", "AlreadyInFolder") else None
    if folder and folder != managed.get("FolderPath"):
        updates["FolderPath"] = folder
    if updates:
        try:
            hk.execute(f"UPDATE hk.ManagedObject SET {', '.join(f'{c} = ?' for c in updates)} WHERE ObjectKey = ?",
                       [*updates.values(), managed["ObjectKey"]])
            hk.commit()
        except Exception as exc:
            hk.rollback()
            result.message = (f"{result.message or ''} Updated in ConfigMgr, but updating hk.ManagedObject failed: "
                              f"{type(exc).__name__}: {exc}").strip()
    log_fn = log.info if result.ok else log.warning
    log_fn("Retire %s: %s %s | folder: %s %s", managed["ObjectKey"], result.status, result.message or "",
           result.folder_status, result.folder_message or "")
    return result


def _describe_folder(result: RenameResult) -> str:
    if result.folder_status == "Moved":
        return f" Moved to '{result.folder_path}'."
    if result.folder_status == "AlreadyInFolder":
        return f" Already in '{result.folder_path}'."
    if result.folder_status == "NotSupported":
        return f" No retired folder applies: {result.folder_message}"
    return f" NOT moved to the {RETIRED_FOLDER} folder ({result.folder_status}): {result.folder_message}"


def describe(object_key: str, result: RenameResult) -> str:
    retry = f"Retry with: python -m collector retire --object \"{object_key}\""
    if result.retired:
        text = (f"{object_key} renamed in ConfigMgr: '{result.old_name}' -> '{result.new_name}'."
                if result.status == "Renamed" else f"{object_key} already named '{result.new_name}' in ConfigMgr.")
        text += _describe_folder(result)
        return text if result.complete else f"{text} {retry}"
    if result.status in SKIPPED_STATUSES:
        return f"{object_key} not renamed ({result.status}): {result.message}"
    return f"{object_key} NOT renamed to {RETIRED_PREFIX}* ({result.status}): {result.message} {retry}"


def run_retire(settings: Settings, actor: str, object_key: str | None = None,
               runner: Runner | None = None) -> int:
    """Ensure Archived objects carry the RETIRED_ prefix and sit in the Retired folder."""
    if object_key:
        parse_object_key(object_key)
    hk = HkDb(settings.hk_conn)
    started = utc_now()
    renamed = failed = 0
    notes: list[str] = []
    status = "Failed"
    try:
        moved: dict[str, str] = {}
        notes.extend(ensure_collection_keys(settings, hk, moved))
        object_key = moved.get(object_key, object_key) if object_key else None
        sql = ("SELECT ObjectKey, ObjectType, ObjectId, ObjectName, LifecycleStage FROM hk.ManagedObject "
               "WHERE LifecycleStage = N'Archived'")
        rows = hk.query(sql + (" AND ObjectKey = ?" if object_key else ""), [object_key] if object_key else [])
        hk.commit()
        if object_key and not rows:
            notes.append(f"{object_key} is not tracked or is not Archived; only Archived objects are renamed.")
            log.error(notes[-1])
            failed = 1
        # Already-prefixed objects are re-checked too: the script is idempotent and moves them to the folder.
        pending = rows
        for row in pending:
            result = retire_object(hk, row, runner)
            if result.complete:
                renamed += 1
            elif not result.ok:
                failed += 1
            notes.append(describe(row["ObjectKey"], result))
        if not pending and not failed:
            notes.append("No Archived objects to retire.")
        status = "Succeeded" if not failed else ("PartiallySucceeded" if renamed else "Failed")
        log.info("Retire: %d renamed/moved or confirmed, %d failed, %d checked.", renamed, failed, len(pending))
        return 0 if not failed else 1
    except Exception as exc:
        hk.rollback()
        notes.append(f"{type(exc).__name__}: {exc}")
        raise
    finally:
        hk.record_stage_run("Archived", RETIRE_PROCESS, actor, started, status,
                            processed=renamed, failed=failed, notes="\n".join(notes)[:4000] or None)
        hk.close()
