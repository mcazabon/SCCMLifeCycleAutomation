"""`python -m collector discover` – run rules, upsert objects/findings, reconcile."""
from __future__ import annotations

import datetime as dt
import logging
import time
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .cmqueries import EXISTENCE_SQL, Enricher
from .config import Settings
from .db import CmReader, HkDb, dumps, utc_now
from .epp import EppSource
from .lifecycle import should_reconcile_as_deleted
from .mapping import MappedObject, map_rows
from .rules import get_spec

log = logging.getLogger("collector.discover")

RECONCILE_ACTOR = "collector-reconciliation"
DISCOVERY_PROCESS = "Discovery scan (collector discover)"
RECONCILE_PROCESS = "Deletion reconciliation (collector discover)"
RECONCILE_MARK_FAILED = "Reconcile: failed to mark"

# Earlier versions keyed collections by v_Collections.CollectionID (an internal integer)
# instead of SiteID (the collection ID, e.g. CAS00046); migrate_legacy_collection_keys fixes them.
LEGACY_COLLECTION_SQL = ("SELECT ObjectKey, ObjectId, LifecycleStage, StageChangedUtc FROM hk.ManagedObject "
                         "WHERE ObjectType = N'Collection'")
COLLECTION_SITE_IDS_SQL = "SELECT CollectionID, SiteID FROM v_Collections"
MANAGED_OBJECT_COPY_COLUMNS = ("ObjectType, ObjectName, SiteCode, ContentSource, SizeBytes, FirstDiscoveredUtc, "
                               "LastSeenUtc, LifecycleStage, StageChangedUtc, IsProtected, ProtectionNote, "
                               "ProtectionCheckedUtc, FolderPath")
OBJECT_KEY_CHILD_TABLES = ("hk.DiscoveryFinding", "hk.LifecycleEvent", "hk.ArchiveRecord")


def is_legacy_collection(object_type: str, object_id: Any) -> bool:
    return object_type == "Collection" and str(object_id).strip().isdigit()


def ensure_collection_keys(settings: Settings, hk: HkDb, moved: dict[str, str] | None = None) -> list[str]:
    """Run the legacy collection key migration before a stage acts on ConfigMgr. Never raises.

    ConfigMgr is only contacted when legacy keys exist. ``moved`` receives old key -> new key.
    """
    try:
        legacy = any(is_legacy_collection("Collection", r["ObjectId"]) for r in hk.query(LEGACY_COLLECTION_SQL))
        hk.commit()
        if not legacy:
            return []
        cm = CmReader(settings.cm_conn)
    except Exception as exc:
        hk.rollback()
        return [f"Collection key migration skipped: {type(exc).__name__}: {exc}"]
    try:
        notes = migrate_legacy_collection_keys(hk, cm, moved)
    finally:
        cm.close()
    for note in notes:
        log.info(note)
    return notes


def migrate_legacy_collection_keys(hk: HkDb, cm: CmReader, moved: dict[str, str] | None = None) -> list[str]:
    """Re-key Collection:<internal int> objects to Collection:<SiteID>, keeping their history.

    Findings, lifecycle events and archive records move to the new key. If the new key is
    already tracked, the legacy row is merged into it, keeping the further lifecycle stage.
    Returns run notes; never raises.
    """
    notes: list[str] = []
    try:
        legacy = [r for r in hk.query(LEGACY_COLLECTION_SQL) if is_legacy_collection("Collection", r["ObjectId"])]
        hk.commit()
        if not legacy:
            return notes
        site_ids = {str(r["CollectionID"]).strip(): str(r["SiteID"]).strip()
                    for r in cm.query(COLLECTION_SITE_IDS_SQL) if r.get("CollectionID") is not None and r.get("SiteID")}
    except Exception as exc:
        hk.rollback()
        return [f"Collection key migration skipped: {type(exc).__name__}: {exc}"]

    migrated = 0
    for row in legacy:
        old_key = row["ObjectKey"]
        site_id = site_ids.get(str(row["ObjectId"]).strip())
        if not site_id:
            notes.append(f"Collection key migration: {old_key} has no matching collection in ConfigMgr; left unchanged.")
            continue
        new_key = f"Collection:{site_id}"
        try:
            target = hk.query("SELECT ObjectKey, LifecycleStage FROM hk.ManagedObject WHERE ObjectKey = ?", [new_key])
            if target:
                order = {"Discovered": 0, "UnderReview": 1, "Archived": 2, "Deleted": 3}
                if order.get(row["LifecycleStage"], -1) > order.get(target[0]["LifecycleStage"], 99):
                    hk.execute("UPDATE hk.ManagedObject SET LifecycleStage = ?, StageChangedUtc = ? WHERE ObjectKey = ?",
                               [row["LifecycleStage"], row["StageChangedUtc"], new_key])
            else:
                hk.execute(f"INSERT INTO hk.ManagedObject (ObjectKey, ObjectId, {MANAGED_OBJECT_COPY_COLUMNS}) "
                           f"SELECT ?, ?, {MANAGED_OBJECT_COPY_COLUMNS} FROM hk.ManagedObject WHERE ObjectKey = ?",
                           [new_key, site_id, old_key])
            for table in OBJECT_KEY_CHILD_TABLES:
                hk.execute(f"UPDATE {table} SET ObjectKey = ? WHERE ObjectKey = ?", [new_key, old_key])
            hk.execute("DELETE FROM hk.ManagedObject WHERE ObjectKey = ?", [old_key])
            hk.commit()
            migrated += 1
            if moved is not None:
                moved[old_key] = new_key
            notes.append(f"Collection key migration: {old_key} -> {new_key}"
                         f"{' (merged into the existing record)' if target else ''}.")
        except Exception as exc:
            hk.rollback()
            notes.append(f"Collection key migration failed for {old_key}: {type(exc).__name__}: {exc}")
    log.info("Collection key migration: %d of %d legacy collection key(s) migrated.", migrated, len(legacy))
    return notes


def reconcile_status(deleted: int, mark_failures: int, note_count: int) -> str:
    if note_count == 0:
        return "Succeeded"
    if mark_failures and not deleted:
        return "Failed"
    return "PartiallySucceeded"


@dataclass
class RuleOutcome:
    rule_id: int
    rule_name: str
    status: str = "Failed"
    raw_rows: int | None = None
    objects: int | None = None
    new_objects: int = 0
    duration_ms: int = 0
    error: str | None = None
    warnings: list[str] = field(default_factory=list)


def run_status(succeeded: int, failed: int) -> str:
    if failed == 0 and succeeded > 0:
        return "Succeeded"
    if succeeded == 0:
        return "Failed"
    return "PartiallySucceeded"


def read_rule_sql(path: Path) -> str:
    data = path.read_bytes()
    for enc in ("utf-8-sig", "utf-16", "cp1252"):
        try:
            text = data.decode(enc)
            if "\x00" not in text:
                return text
        except UnicodeDecodeError:
            continue
    raise ValueError(f"Cannot decode {path.name}")


def collect_rule(cm: CmReader, rule: dict[str, Any], settings: Settings,
                 enricher: Enricher, epp: EppSource | None = None) -> tuple[RuleOutcome, list[MappedObject]]:
    """Run one rule against ConfigMgr (read-only). Never raises.

    For EPP rules (``RuleSpec.epp_retired``) only objects whose EPP Status is Retired are kept;
    the rule fails when EPP is not configured or cannot be read.
    """
    out = RuleOutcome(rule["RuleId"], rule["RuleName"])
    t0 = time.perf_counter()
    objects: list[MappedObject] = []
    try:
        spec = get_spec(rule["RuleName"])
        if spec is None:
            raise LookupError("No collector mapping registered for this rule (collector/rules.py).")
        if spec.object_type != rule["ObjectType"]:
            raise ValueError(f"ObjectType mismatch: RuleDefinition={rule['ObjectType']} collector={spec.object_type}.")
        path = settings.rules_dir / rule["SqlFileName"]
        if not path.is_file():
            raise FileNotFoundError(f"Rule file not found: {path}")
        raw_rows = cm.query(read_rule_sql(path))
        out.raw_rows = len(raw_rows)
        rows = raw_rows
        if spec.wrapper_sql:
            rows = cm.query(spec.wrapper_sql)
            if len(rows) != len(raw_rows):
                out.warnings.append(f"wrapper returned {len(rows)} rows vs raw {len(raw_rows)}")
        objects, skipped = map_rows(spec, rows, settings.site_code)
        if skipped:
            out.warnings.append(f"{skipped} row(s) without an identifier skipped")
        if spec.epp_retired:
            objects = filter_epp_retired(objects, (epp or EppSource(settings.epp_conn)).index())
        for o in objects:
            enricher.enrich(o)
            enricher.protect(o)
        out.objects = len(objects)
        out.status = "Succeeded"
    except Exception as exc:  # rule failures are recorded, never fatal
        out.error = f"{type(exc).__name__}: {exc}"
        objects = []
    out.duration_ms = int((time.perf_counter() - t0) * 1000)
    return out, objects


def filter_epp_retired(objects: list[MappedObject], index) -> list[MappedObject]:
    """Keep the objects whose EPP Status is Retired, recording the EPP match in their details."""
    kept = []
    for o in objects:
        match = index.match(o.object_name)
        if match is not None and match.retired:
            o.details.update(match.details())
            kept.append(o)
    return kept


def write_rule(hk: HkDb, run_id: int, out: RuleOutcome, objects: list[MappedObject], actor: str) -> None:
    """Persist one rule's result in a single hk transaction."""
    try:
        if out.status == "Succeeded":
            for o in objects:
                res = hk.execute(
                    "EXEC hk.usp_UpsertDiscoveredObject @ObjectType=?, @ObjectId=?, @ObjectName=?, @SiteCode=?, "
                    "@ContentSource=?, @SizeBytes=?, @Actor=?, @RuleName=?, @IsProtected=?, @ProtectionNote=?, "
                    "@FolderPath=?",
                    [o.object_type, o.object_id, o.object_name, o.site_code, o.content_source,
                     o.size_bytes, actor, out.rule_name, o.is_protected, o.protection_note, o.folder_path])
                if res and res[0].get("IsNew"):
                    out.new_objects += 1
                hk.execute(
                    "INSERT hk.DiscoveryFinding (RunId, RuleId, ObjectKey, FoundUtc, DetailsJson) "
                    "VALUES (?, ?, ?, SYSUTCDATETIME(), ?)",
                    [run_id, out.rule_id, o.object_key, dumps(o.details)])
        _insert_rule_result(hk, run_id, out)
        hk.commit()
    except Exception as exc:
        hk.rollback()
        out.status, out.error = "Failed", f"Writing results failed: {type(exc).__name__}: {exc}"
        out.new_objects = 0
        _insert_rule_result(hk, run_id, out)
        hk.commit()


def _insert_rule_result(hk: HkDb, run_id: int, out: RuleOutcome) -> None:
    err = out.error
    if out.warnings:
        err = "; ".join(filter(None, [err, "Warnings: " + "; ".join(out.warnings)]))
    hk.execute(
        "INSERT hk.RuleRunResult (RunId, RuleId, Status, RawRowCount, ObjectCount, DurationMs, ErrorMessage) "
        "VALUES (?, ?, ?, ?, ?, ?, ?)",
        [run_id, out.rule_id, out.status, out.raw_rows, out.objects, out.duration_ms, err])


def refresh_protection(hk: HkDb, enricher: Enricher, skip_keys: set[str]) -> tuple[int, int, list[str]]:
    """Re-read SkipAutomationRemoval and the console folder for tracked objects that no rule returned this run.

    Keeps the Protected flag and folder current for objects already under review/archived.
    Returns (checked, protected, notes). Never raises.
    """
    notes: list[str] = []
    checked = protected = 0
    try:
        rows = hk.query("SELECT ObjectKey, ObjectType, ObjectId, IsProtected, ProtectionNote, FolderPath "
                        "FROM hk.ManagedObject WHERE LifecycleStage <> N'Deleted'")
        hk.commit()
        for row in rows:
            if row["ObjectKey"] in skip_keys:
                continue
            folder = enricher.folder_path(row["ObjectType"], row["ObjectId"])
            if folder is not None and folder != row.get("FolderPath"):
                hk.execute("UPDATE hk.ManagedObject SET FolderPath = ? WHERE ObjectKey = ?", [folder, row["ObjectKey"]])
            flag, note = enricher.protection(row["ObjectType"], row["ObjectId"])
            if flag is None:
                continue
            checked += 1
            protected += flag
            hk.execute(
                "UPDATE hk.ManagedObject SET IsProtected = ?, ProtectionNote = ?, "
                "ProtectionCheckedUtc = SYSUTCDATETIME() WHERE ObjectKey = ?",
                [flag, note, row["ObjectKey"]])
            if flag != bool(row.get("IsProtected")):
                log.info("Protection %s: %s", "set" if flag else "cleared", row["ObjectKey"])
        hk.commit()
    except Exception as exc:
        hk.rollback()
        notes.append(f"Protection refresh failed: {type(exc).__name__}: {exc}")
    return checked, protected, notes


def reconcile(hk: HkDb, cm: CmReader, run_id: int, settings: Settings) -> tuple[list[str], list[str]]:
    """Archived objects that no longer exist in ConfigMgr -> Deleted. Returns (deleted keys, notes)."""
    archived = hk.query("SELECT ObjectKey, ObjectType, ObjectId FROM hk.ManagedObject WHERE LifecycleStage = N'Archived'")
    hk.commit()
    deleted, notes = [], []
    by_type: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for row in archived:
        by_type[row["ObjectType"]].append(row)
    cache: dict[str, set[str] | None] = {}
    for object_type, rows in by_type.items():
        sql = EXISTENCE_SQL.get(object_type)
        if sql is None:
            notes.append(f"Reconcile: no existence check for {object_type}; skipped {len(rows)} object(s).")
            continue
        if sql not in cache:
            try:
                cache[sql] = {str(r["ObjectId"]).upper() for r in cm.query(sql) if r.get("ObjectId") is not None}
            except Exception as exc:
                cache[sql] = None
                notes.append(f"Reconcile: existence check for {object_type} failed ({exc}); skipped.")
        existing = cache[sql]
        if existing is None:
            continue
        if not existing:
            notes.append(f"Reconcile: existence check for {object_type} returned no rows; skipped for safety.")
            continue
        for row in rows:
            if is_legacy_collection(object_type, row["ObjectId"]):
                notes.append(f"Reconcile: {row['ObjectKey']} still uses the internal collection number; skipped.")
                continue
            if not should_reconcile_as_deleted("Archived", row["ObjectId"].upper() in existing):
                continue
            try:
                hk.execute(
                    "EXEC hk.usp_TransitionStage @ObjectKey=?, @ToStage=N'Deleted', @Actor=?, @Source=N'Deletion', @Notes=?",
                    [row["ObjectKey"], RECONCILE_ACTOR,
                     f"No longer present in {settings.cm_database} on {settings.cm_server} (collector run {run_id}); "
                     "deletion performed outside the collector (housekeeping scripts)."])
                hk.commit()
                deleted.append(row["ObjectKey"])
            except Exception as exc:
                hk.rollback()
                notes.append(f"{RECONCILE_MARK_FAILED} {row['ObjectKey']} Deleted: {exc}")
    return deleted, notes


def run_discover(settings: Settings) -> int:
    hk = HkDb(settings.hk_conn)
    try:
        rules = hk.query(
            "SELECT RuleId, RuleName, ObjectType, SqlFileName FROM hk.RuleDefinition WHERE IsEnabled = 1 ORDER BY RuleName")
        run_id = hk.execute("EXEC hk.usp_StartRun @SiteCode=?, @SourceServer=?",
                            [settings.site_code, settings.cm_server])[0]["RunId"]
        hk.commit()
        log.info("Run %s started: %d enabled rule(s), source %s/%s", run_id, len(rules),
                 settings.cm_server, settings.cm_database)

        notes: list[str] = []
        succeeded = failed = 0
        status = "Failed"
        cm: CmReader | None = None
        discovery_started = utc_now()
        discovery_recorded = False
        reconcile_started: dt.datetime | None = None
        found_keys: set[str] = set()
        protected_found: dict[str, bool] = {}
        new_objects = 0
        try:
            try:
                cm = CmReader(settings.cm_conn)
            except Exception as exc:
                notes.append(f"Cannot connect to ConfigMgr database: {exc}")
                failed = len(rules)
                log.error(notes[-1])
                return 1

            enricher = Enricher(cm.query)
            epp = EppSource(settings.epp_conn)
            notes.extend(migrate_legacy_collection_keys(hk, cm))
            for rule in rules:
                out, objects = collect_rule(cm, rule, settings, enricher, epp)
                write_rule(hk, run_id, out, objects, settings.actor)
                if out.status == "Succeeded":
                    succeeded += 1
                    found_keys.update(o.object_key for o in objects)
                    protected_found.update((o.object_key, bool(o.is_protected)) for o in objects)
                    new_objects += out.new_objects
                    log.info("  OK   %-90s raw=%-4s objects=%-4s new=%-4s %dms%s", out.rule_name, out.raw_rows,
                             out.objects, out.new_objects, out.duration_ms,
                             f"  ({'; '.join(out.warnings)})" if out.warnings else "")
                    if out.warnings:
                        notes.append(f"{out.rule_name}: {'; '.join(out.warnings)}")
                else:
                    failed += 1
                    log.warning("  FAIL %-90s %s", out.rule_name, out.error)
                    notes.append(f"FAILED {out.rule_name}: {out.error}")
            _, sweep_protected, pnotes = refresh_protection(hk, enricher, found_keys)
            notes.extend(pnotes)
            found_protected = sum(protected_found.values())
            notes.append(f"Protected (SkipAutomationRemoval): {found_protected + sweep_protected} object(s).")
            for group, err in enricher.errors.items():
                notes.append(f"Enrichment '{group}' unavailable: {err}")
            status = run_status(succeeded, failed)
            hk.record_stage_run(
                "Discovered", DISCOVERY_PROCESS, settings.actor, discovery_started, status,
                processed=len(found_keys), collection_run_id=run_id,
                notes=f"Rules ok={succeeded} failed={failed}; {len(found_keys)} object(s) found, "
                      f"{new_objects} newly discovered.")
            discovery_recorded = True

            reconcile_started = utc_now()
            deleted, rnotes = reconcile(hk, cm, run_id, settings)
            notes.extend(rnotes)
            notes.append(f"Reconciliation: {len(deleted)} Archived object(s) marked Deleted.")
            log.info("Reconciliation: %d object(s) marked Deleted %s", len(deleted), deleted or "")
            mark_failures = sum(1 for n in rnotes if n.startswith(RECONCILE_MARK_FAILED))
            hk.record_stage_run(
                "Deleted", RECONCILE_PROCESS, RECONCILE_ACTOR, reconcile_started,
                reconcile_status(len(deleted), mark_failures, len(rnotes)),
                processed=len(deleted), failed=mark_failures, collection_run_id=run_id,
                notes="\n".join(rnotes + [notes[-1]]))
            reconcile_started = None
            if not rules:
                notes.append("No enabled rules.")
            return {"Succeeded": 0, "PartiallySucceeded": 2}.get(status, 1)
        except BaseException as exc:
            notes.append(f"Run aborted: {type(exc).__name__}: {exc}")
            status = "Failed"
            raise
        finally:
            if cm is not None:
                cm.close()
            try:
                hk.rollback()
                hk.execute("EXEC hk.usp_CompleteRun @RunId=?, @Status=?, @RulesSucceeded=?, @RulesFailed=?, @Notes=?",
                           [run_id, status, succeeded, failed, "\n".join(notes) or None])
                hk.commit()
            except Exception as exc:  # pragma: no cover
                log.error("Could not complete run %s: %s", run_id, exc)
            if not discovery_recorded:
                hk.record_stage_run("Discovered", DISCOVERY_PROCESS, settings.actor, discovery_started, "Failed",
                                    processed=len(found_keys), collection_run_id=run_id,
                                    notes="\n".join(notes) or None)
            if reconcile_started is not None:
                hk.record_stage_run("Deleted", RECONCILE_PROCESS, RECONCILE_ACTOR, reconcile_started, "Failed",
                                    collection_run_id=run_id, notes=notes[-1] if notes else None)
            log.info("Run %s completed: %s (rules ok=%d failed=%d)", run_id, status, succeeded, failed)
    finally:
        hk.close()
