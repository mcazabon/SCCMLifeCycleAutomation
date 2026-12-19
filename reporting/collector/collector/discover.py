"""`python -m collector discover` – run rules, upsert objects/findings, reconcile."""
from __future__ import annotations

import logging
import time
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .cmqueries import EXISTENCE_SQL, Enricher
from .config import Settings
from .db import CmReader, HkDb, dumps
from .lifecycle import should_reconcile_as_deleted
from .mapping import MappedObject, map_rows
from .rules import get_spec

log = logging.getLogger("collector.discover")

RECONCILE_ACTOR = "collector-reconciliation"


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
                 enricher: Enricher) -> tuple[RuleOutcome, list[MappedObject]]:
    """Run one rule against ConfigMgr (read-only). Never raises."""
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
        for o in objects:
            enricher.enrich(o)
        out.objects = len(objects)
        out.status = "Succeeded"
    except Exception as exc:  # rule failures are recorded, never fatal
        out.error = f"{type(exc).__name__}: {exc}"
        objects = []
    out.duration_ms = int((time.perf_counter() - t0) * 1000)
    return out, objects


def write_rule(hk: HkDb, run_id: int, out: RuleOutcome, objects: list[MappedObject], actor: str) -> None:
    """Persist one rule's result in a single hk transaction."""
    try:
        if out.status == "Succeeded":
            for o in objects:
                res = hk.execute(
                    "EXEC hk.usp_UpsertDiscoveredObject @ObjectType=?, @ObjectId=?, @ObjectName=?, @SiteCode=?, "
                    "@ContentSource=?, @SizeBytes=?, @Actor=?, @RuleName=?",
                    [o.object_type, o.object_id, o.object_name, o.site_code, o.content_source,
                     o.size_bytes, actor, out.rule_name])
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
                notes.append(f"Reconcile: failed to mark {row['ObjectKey']} Deleted: {exc}")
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
        try:
            try:
                cm = CmReader(settings.cm_conn)
            except Exception as exc:
                notes.append(f"Cannot connect to ConfigMgr database: {exc}")
                failed = len(rules)
                log.error(notes[-1])
                return 1

            enricher = Enricher(cm.query)
            for rule in rules:
                out, objects = collect_rule(cm, rule, settings, enricher)
                write_rule(hk, run_id, out, objects, settings.actor)
                if out.status == "Succeeded":
                    succeeded += 1
                    log.info("  OK   %-90s raw=%-4s objects=%-4s new=%-4s %dms%s", out.rule_name, out.raw_rows,
                             out.objects, out.new_objects, out.duration_ms,
                             f"  ({'; '.join(out.warnings)})" if out.warnings else "")
                    if out.warnings:
                        notes.append(f"{out.rule_name}: {'; '.join(out.warnings)}")
                else:
                    failed += 1
                    log.warning("  FAIL %-90s %s", out.rule_name, out.error)
                    notes.append(f"FAILED {out.rule_name}: {out.error}")
            for group, err in enricher.errors.items():
                notes.append(f"Enrichment '{group}' unavailable: {err}")

            deleted, rnotes = reconcile(hk, cm, run_id, settings)
            notes.extend(rnotes)
            notes.append(f"Reconciliation: {len(deleted)} Archived object(s) marked Deleted.")
            log.info("Reconciliation: %d object(s) marked Deleted %s", len(deleted), deleted or "")
            status = run_status(succeeded, failed)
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
            log.info("Run %s completed: %s (rules ok=%d failed=%d)", run_id, status, succeeded, failed)
    finally:
        hk.close()
