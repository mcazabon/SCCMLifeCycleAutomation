"""`python -m collector archive <ObjectKey> --actor <name>` – metadata archive.

Captures a JSON metadata snapshot of the object from the ConfigMgr database
(read-only) and calls hk.usp_TransitionStage to move it to Archived. After a
successful archive the object is renamed in ConfigMgr with the RETIRED_ prefix
(see retire.py; skip with --no-rename). Content files are never moved, copied or deleted.
"""
from __future__ import annotations

import datetime as dt
import logging
from typing import Any

from .cmqueries import archive_sections
from .config import Settings
from .db import CmReader, HkDb, dumps, jsonable_row, utc_now
from .lifecycle import InvalidTransitionError, validate_transition
from .mapping import parse_object_key
from .retire import RETIRED_PREFIX, SKIPPED_STATUSES, Runner, describe, retire_object

log = logging.getLogger("collector.archive")


class ObjectNotInSourceError(LookupError):
    pass


def build_snapshot(cm: CmReader, settings: Settings, managed: dict[str, Any]) -> dict[str, Any]:
    object_type, object_id = managed["ObjectType"], managed["ObjectId"]
    sections: dict[str, Any] = {}
    errors: dict[str, str] = {}
    for name, sql in archive_sections(object_type, object_id):
        try:
            sections[name] = [jsonable_row(r) for r in cm.query(sql, [object_id])]
        except Exception as exc:
            errors[name] = f"{type(exc).__name__}: {exc}"
    return {
        "snapshotVersion": 1,
        "capturedUtc": dt.datetime.now(dt.timezone.utc).isoformat(),
        "archiveType": "metadata",
        "contentHandling": "Content source files were not moved, copied or deleted.",
        "source": {"server": cm.server_name, "database": cm.database_name, "siteCode": settings.site_code},
        "objectKey": managed["ObjectKey"],
        "managedObject": jsonable_row(managed),
        "configMgr": sections,
        "errors": errors,
    }


ARCHIVE_PROCESS = "Metadata archive (collector archive)"
REVIEW_PROCESS = "Review (collector archive --review-first)"


def run_archive(settings: Settings, object_key: str, actor: str, notes: str | None = None,
                review_first: bool = False, allow_missing: bool = False, rename: bool = True,
                runner: Runner | None = None) -> int:
    parse_object_key(object_key)
    hk = HkDb(settings.hk_conn)
    started = utc_now()
    outcome = {"status": "Failed", "notes": None}

    def fail(message: str) -> int:
        log.error(message)
        outcome["notes"] = f"{object_key}: {message}"
        return 1

    try:
        rows = hk.query("SELECT * FROM hk.ManagedObject WHERE ObjectKey = ?", [object_key])
        hk.commit()
        if not rows:
            return fail(f"Object {object_key} is not tracked in hk.ManagedObject.")
        managed = rows[0]
        stage = managed["LifecycleStage"]
        if review_first and stage == "Discovered":
            review_started = utc_now()
            try:
                hk.execute("EXEC hk.usp_TransitionStage @ObjectKey=?, @ToStage=N'UnderReview', @Actor=?, @Source=N'Review', @Notes=?",
                           [object_key, actor, "Moved to review by collector archive --review-first."])
                hk.commit()
            except Exception as exc:
                hk.rollback()
                hk.record_stage_run("UnderReview", REVIEW_PROCESS, actor, review_started, "Failed", failed=1,
                                    notes=f"{object_key}: {type(exc).__name__}: {exc}")
                raise
            hk.record_stage_run("UnderReview", REVIEW_PROCESS, actor, review_started, "Succeeded", processed=1,
                                notes=f"{object_key} moved to review before archiving.")
            stage = "UnderReview"
        try:
            validate_transition(stage, "Archived")
        except InvalidTransitionError as exc:
            return fail(f"{exc} (object {object_key} is {stage}; it must be UnderReview to archive"
                        f"{', use --review-first' if stage == 'Discovered' else ''}).")

        cm = CmReader(settings.cm_conn)
        try:
            snapshot = build_snapshot(cm, settings, managed)
        finally:
            cm.close()
        primary = snapshot["configMgr"].get("object")
        if not primary:
            msg = (f"{object_key} was not found in {settings.cm_database}"
                   + (f" ({snapshot['errors'].get('object')})" if snapshot["errors"].get("object") else ""))
            if not allow_missing:
                return fail(f"{msg}; refusing to archive (use --allow-missing to archive the hk record only).")
            snapshot["warning"] = msg

        res = hk.execute(
            "EXEC hk.usp_TransitionStage @ObjectKey=?, @ToStage=N'Archived', @Actor=?, @Source=N'Archive', "
            "@Notes=?, @MetadataJson=?",
            [object_key, actor, notes or "Metadata snapshot captured by collector.", dumps(snapshot)])
        hk.commit()
        r = res[0] if res else {}
        log.info("Archived %s (EventId=%s, ArchiveId=%s, sections=%s, errors=%d)", object_key, r.get("EventId"),
                 r.get("ArchiveId"), {k: len(v) for k, v in snapshot["configMgr"].items()}, len(snapshot["errors"]))
        issues = ([snapshot["warning"]] if snapshot.get("warning") else []) + [
            f"{section}: {message}" for section, message in sorted(snapshot["errors"].items())]
        done = [f"{object_key} archived (ArchiveId={r.get('ArchiveId')})."]
        if not rename:
            done.append(f"{RETIRED_PREFIX} rename skipped (--no-rename).")
        elif not primary:
            issues.append(f"{object_key} not renamed to {RETIRED_PREFIX}*: it was not found in ConfigMgr.")
        else:
            result = retire_object(hk, managed, runner)
            (done if result.retired or result.status in SKIPPED_STATUSES else issues).append(describe(object_key, result))
        outcome["status"] = "PartiallySucceeded" if issues else "Succeeded"
        outcome["notes"] = "\n".join(done + issues)
        return 0
    except Exception as exc:
        hk.rollback()
        outcome["notes"] = f"{object_key}: {type(exc).__name__}: {exc}"
        raise
    finally:
        succeeded = outcome["status"] != "Failed"
        hk.record_stage_run("Archived", ARCHIVE_PROCESS, actor, started, outcome["status"],
                            processed=1 if succeeded else 0, failed=0 if succeeded else 1, notes=outcome["notes"])
        hk.close()
