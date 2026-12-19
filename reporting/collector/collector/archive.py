"""`python -m collector archive <ObjectKey> --actor <name>` – metadata archive.

Captures a JSON metadata snapshot of the object from the ConfigMgr database
(read-only) and calls hk.usp_TransitionStage to move it to Archived.
Content files are never moved, copied or deleted.
"""
from __future__ import annotations

import datetime as dt
import logging
from typing import Any

from .cmqueries import archive_sections
from .config import Settings
from .db import CmReader, HkDb, dumps, jsonable_row
from .lifecycle import InvalidTransitionError, validate_transition
from .mapping import parse_object_key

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


def run_archive(settings: Settings, object_key: str, actor: str, notes: str | None = None,
                review_first: bool = False, allow_missing: bool = False) -> int:
    parse_object_key(object_key)
    hk = HkDb(settings.hk_conn)
    try:
        rows = hk.query("SELECT * FROM hk.ManagedObject WHERE ObjectKey = ?", [object_key])
        hk.commit()
        if not rows:
            log.error("Object %s is not tracked in hk.ManagedObject.", object_key)
            return 1
        managed = rows[0]
        stage = managed["LifecycleStage"]
        if review_first and stage == "Discovered":
            hk.execute("EXEC hk.usp_TransitionStage @ObjectKey=?, @ToStage=N'UnderReview', @Actor=?, @Source=N'Review', @Notes=?",
                       [object_key, actor, "Moved to review by collector archive --review-first."])
            hk.commit()
            stage = "UnderReview"
        try:
            validate_transition(stage, "Archived")
        except InvalidTransitionError as exc:
            log.error("%s (object %s is %s; it must be UnderReview to archive%s).", exc, object_key, stage,
                      ", use --review-first" if stage == "Discovered" else "")
            return 1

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
                log.error("%s; refusing to archive (use --allow-missing to archive the hk record only).", msg)
                return 1
            snapshot["warning"] = msg

        res = hk.execute(
            "EXEC hk.usp_TransitionStage @ObjectKey=?, @ToStage=N'Archived', @Actor=?, @Source=N'Archive', "
            "@Notes=?, @MetadataJson=?",
            [object_key, actor, notes or "Metadata snapshot captured by collector.", dumps(snapshot)])
        hk.commit()
        r = res[0] if res else {}
        log.info("Archived %s (EventId=%s, ArchiveId=%s, sections=%s, errors=%d)", object_key, r.get("EventId"),
                 r.get("ArchiveId"), {k: len(v) for k, v in snapshot["configMgr"].items()}, len(snapshot["errors"]))
        return 0
    finally:
        hk.close()
