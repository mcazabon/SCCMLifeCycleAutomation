"""Definitions of the sortable, filterable report tables (see tables.py and the grid macro)."""
from __future__ import annotations

import re

from . import lifecycle as lc
from .tables import Column, TableSpec

STAGE = dict(kind="choice", fmt="stage", labels=lc.STAGE_LABELS, order=lc.STAGES)
STATUS = dict(kind="choice", fmt="status")


def _date(key, label):
    return Column(key, label, "date", "dt")


def _number(key, label, fmt="num"):
    return Column(key, label, "number", fmt)


STAGE_SUMMARY = TableSpec(
    name="stage-summary", prefix="ss", title="Lifecycle stage processing", default_sort="LifecycleStage",
    default_direction="asc", empty="No objects recorded.", columns=(
        Column("LifecycleStage", "Stage", **STAGE),
        Column("ObjectType", "Object type", "choice"),
        _number("ObjectCount", "Objects", "stagecount"),
        _number("TotalSizeBytes", "Size", "bytes"),
        _number("ProtectedCount", "Protected"),
    ))

_STAGE_RUN_COLUMNS = (
    _number("StageRunId", "Stage run", "mono"),
    Column("Stage", "Stage", **STAGE),
    Column("ProcessName", "Process"),
    _number("CollectionRunId", "Collection run", "runref"),
    Column("Actor", "Actor"),
    _date("StartedUtc", "Started (UTC)"),
    _number("DurationSeconds", "Duration", "duration"),
    Column("Status", "Status", **STATUS),
    _number("ObjectsProcessed", "Objects OK"),
    _number("ObjectsFailed", "Objects failed", "failcount"),
    Column("Notes", "Notes", fmt="notes"),
)
STAGE_RUNS = TableSpec(
    name="stage-runs", prefix="sr", title="Stage process runs", default_sort="StartedUtc",
    empty="No stage process runs recorded.", columns=_STAGE_RUN_COLUMNS)
ARCHIVE_RUN_ISSUES = TableSpec(
    name="archive-run-issues", prefix="ai", title="Archive runs with issues", default_sort="StartedUtc",
    empty="No failed or partial archive runs recorded.", columns=_STAGE_RUN_COLUMNS)

COLLECTION_RUNS = TableSpec(
    name="collection-runs", prefix="cr", title="Collection runs", default_sort="StartedUtc",
    empty="No collection runs recorded.", row_id="run-{RunId}", columns=(
        _number("RunId", "Run", "mono"),
        Column("SiteCode", "Site", "choice"),
        Column("SourceServer", "Source server"),
        _date("StartedUtc", "Started (UTC)"),
        _number("DurationSeconds", "Duration", "duration"),
        Column("Status", "Status", **STATUS),
        _number("RulesSucceeded", "Rules OK"),
        _number("RulesFailed", "Rules failed", "failcount"),
        _number("FindingCount", "Findings"),
        Column("Notes", "Collector notes", fmt="notes"),
    ))

_EVENT_COLUMNS = (
    _date("EventUtc", "Changed (UTC)"),
    Column("ObjectKey", "Object", fmt="objectkey"),
    Column("FolderPath", "Folder", "choice", fmt="path"),
    Column("FromStage", "Previous stage", **STAGE),
    Column("Actor", "Actor"),
    Column("Source", "Source", "choice"),
    Column("Notes", "Notes", fmt="longtext"),
)
STAGE_TRANSITIONS = TableSpec(
    name="stage-transitions", prefix="st", title="Recent transitions by stage", default_sort="EventUtc",
    empty="No transitions recorded.", columns=(
        Column("ToStage", "Stage", kind="choice", fmt="stage", labels=lc.STAGE_LABELS,
               order=tuple(s for s in lc.STAGES if s != lc.DELETED)),
    ) + _EVENT_COLUMNS)
DELETION_AUDITS = TableSpec(
    name="deletion-audits", prefix="da", title="Deletion audits", default_sort="EventUtc",
    empty="No deletion audits recorded.", columns=_EVENT_COLUMNS)

SCAN_WARNINGS = TableSpec(
    name="scan-warnings", prefix="sw", title="Scan warnings and failures", default_sort="CompletedUtc",
    empty="No scan warnings or failures recorded.", columns=(
        _number("RunId", "Run", "runref"),
        Column("RuleName", "Rule", fmt="rule"),
        _date("CompletedUtc", "Completed (UTC)"),
        Column("Status", "Rule status", **STATUS),
        Column("ErrorMessage", "Diagnostic", fmt="longtext"),
    ))

ARCHIVE_EXCEPTIONS = TableSpec(
    name="archive-exceptions", prefix="ae", title="Archive exceptions", default_sort="ArchivedUtc",
    empty="No archive exceptions recorded.", columns=(
        _number("ArchiveId", "Archive", "mono"),
        Column("ObjectKey", "Object", fmt="objectkey"),
        Column("FolderPath", "Folder", "choice", fmt="path"),
        _date("ArchivedUtc", "Archived (UTC)"),
        Column("ArchivedBy", "Actor"),
        Column("Section", "Section", "choice"),
        Column("Message", "Diagnostic", fmt="longtext"),
    ))

PROTECTED_OBJECTS = TableSpec(
    name="protected-objects", prefix="po", title="Protected objects", default_sort="LifecycleStage",
    default_direction="asc", empty="No protected objects captured.", columns=(
        Column("ObjectName", "Object", fmt="object"),
        Column("ObjectType", "Type", "choice"),
        Column("FolderPath", "Folder", "choice", fmt="path"),
        Column("LifecycleStage", "Stage", **STAGE),
        Column("Attention", "Status", kind="choice", fmt="status"),
        Column("ProtectionNote", "ConfigMgr comment / description", fmt="longtext"),
    ))

RULES = TableSpec(
    name="rules", prefix="ru", title="Discovery rules", default_sort="RuleName", default_direction="asc",
    empty="No discovery rules registered.",
    row_class=lambda row: "" if row.get("IsEnabled") else "disabled-row", columns=(
        Column("RuleName", "Rule", fmt="rule"),
        Column("Category", "Category", "choice"),
        Column("ObjectType", "Object type", "choice"),
        Column("Enabled", "Enabled", "choice", order=("Yes", "No")),
        _number("OpenFindingCount", "Open findings"),
        _date("LastRunUtc", "Last run (UTC)"),
        Column("LastRunStatus", "Last status", **STATUS),
    ))

_ARCHIVE_COLUMNS = (
    Column("ObjectName", "Name", fmt="object"),
    Column("ObjectId", "Object ID", fmt="mono"),
    Column("SiteCode", "Site", "choice"),
    Column("FolderPath", "Folder", "choice", fmt="path"),
    Column("ContentSource", "Content source", fmt="path"),
    _number("SizeBytes", "Size", "bytes"),
    _date("ArchivedUtc", "Archived (UTC)"),
)


def archive_group(type_name: str) -> TableSpec:
    """One table per deletion group on the Archive page, with its own query-parameter prefix."""
    slug = re.sub(r"[^a-z0-9]+", "", type_name.lower()) or "other"
    return TableSpec(name=f"archive-{slug}", prefix=f"a{slug}", title=f"Archived {type_name}",
                     default_sort="ArchivedUtc", empty="Nothing archived.", columns=_ARCHIVE_COLUMNS)


DUE_ORDER = ("Overdue", "Due today", "Upcoming")
DELETION_PLAN = TableSpec(
    name="deletion-plan", prefix="dp", title="Deletion plan", default_sort="DueDate", default_direction="asc",
    empty="No overdue or upcoming deletions are in the plan.",
    review=lambda row: row.get("DueStatus") != "Upcoming", columns=(
        Column("ObjectName", "Object", fmt="object"),
        Column("ObjectType", "Type", "choice"),
        Column("ObjectId", "Object ID", fmt="mono"),
        Column("SiteCode", "Site", "choice"),
        Column("FolderPath", "Folder", "choice", fmt="path"),
        _date("LastArchivedUtc", "Archived (UTC)"),
        _date("DueDate", "Proposed deletion (UTC)"),
        Column("DueStatus", "Status", "choice", order=DUE_ORDER),
        Column("DeletionOutcome", "Last deletion outcome", "choice"),
        _number("SizeBytes", "Size", "bytes"),
    ))

DELETION_LOG = TableSpec(
    name="deletion-log", prefix="dl", title="Deletion log", default_sort="StageChangedUtc",
    empty="No objects have been reconciled as deleted yet.", columns=(
        Column("ObjectName", "Name", fmt="object"),
        Column("ObjectType", "Type", "choice"),
        Column("ObjectId", "Object ID", fmt="mono"),
        Column("SiteCode", "Site", "choice"),
        Column("FolderPath", "Last folder", "choice", fmt="path"),
        _date("LastArchivedUtc", "Archived (UTC)"),
        _date("StageChangedUtc", "Deleted (UTC)"),
        _number("SizeBytes", "Reclaimed", "bytes"),
    ))

SCRIPT_TESTS = TableSpec(
    name="script-tests", prefix="te", title="PowerShell script tests", default_sort="ScriptName",
    default_direction="asc", empty="No test results recorded.", columns=(
        Column("ScriptName", "Script", fmt="mono"),
        Column("Category", "Category", "choice"),
        _number("Passed", "Passed"),
        _number("Failed", "Failed", "failcount"),
        _number("Skipped", "Skipped"),
        _number("PassRate", "Result", "testbar"),
        _date("LastExecutedUtc", "Last executed (UTC)"),
    ))
