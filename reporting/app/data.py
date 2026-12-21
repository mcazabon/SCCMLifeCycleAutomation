"""Read-only data access for the hk reporting views.

Only the views and the single stored procedure documented in
reporting/database/CONTRACT.md are touched. All values are passed as
parameters; ORDER BY columns come from a fixed whitelist.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from typing import Any, Iterable

from .lifecycle import ARCHIVED, DELETED

VIEW_NAMES = (
    "vw_LifecycleSummary",
    "vw_ObjectCurrentState",
    "vw_RunHistory",
    "vw_LifecycleTimeline",
    "vw_RuleFindings",
    "vw_ObjectHistory",
    "vw_ScriptTestSummary",
    "vw_RuleRunResult",
    "vw_ArchiveRecord",
    "vw_StageProcessRun",
)

OBJECT_COLUMNS = (
    "ObjectKey", "ObjectType", "ObjectId", "ObjectName", "SiteCode", "ContentSource",
    "SizeBytes", "FirstDiscoveredUtc", "LastSeenUtc", "LifecycleStage", "StageChangedUtc",
    "OpenFindingCount", "RuleNames", "LastArchivedUtc", "IsProtected", "ProtectionNote", "FolderPath",
)
RUN_COLUMNS = (
    "RunId", "SiteCode", "SourceServer", "StartedUtc", "CompletedUtc", "DurationSeconds",
    "Status", "RulesSucceeded", "RulesFailed", "FindingCount", "Notes",
)
RULE_COLUMNS = (
    "RuleId", "RuleName", "ObjectType", "Category", "IsEnabled", "OpenFindingCount",
    "LastRunUtc", "LastRunStatus",
)
HISTORY_COLUMNS = ("ObjectKey", "EventId", "EventUtc", "FromStage", "ToStage", "Actor", "Source", "Notes",
                   "FolderPath")
STAGE_RUN_COLUMNS = (
    "StageRunId", "Stage", "ProcessName", "CollectionRunId", "StartedUtc", "CompletedUtc", "DurationSeconds",
    "Status", "Actor", "ObjectsProcessed", "ObjectsFailed", "Notes",
)
TEST_COLUMNS = ("ScriptName", "Category", "Passed", "Failed", "Skipped", "LastExecutedUtc")

# Public sort key -> SQL column. Anything else falls back to the default.
OBJECT_SORTS = {
    "name": "ObjectName",
    "type": "ObjectType",
    "id": "ObjectId",
    "site": "SiteCode",
    "folder": "FolderPath",
    "stage": "LifecycleStage",
    "size": "SizeBytes",
    "findings": "OpenFindingCount",
    "discovered": "FirstDiscoveredUtc",
    "lastseen": "LastSeenUtc",
    "changed": "StageChangedUtc",
    "archived": "LastArchivedUtc",
    "rules": "RuleNames",
}
# Per-column filters on the object tables (?f_<key>=...): key -> (SQL column, kind). See column_conditions().
OBJECT_FILTERS = {
    "name": ("ObjectName", "text"),
    "id": ("ObjectId", "text"),
    "site": ("SiteCode", "text"),
    "folder": ("FolderPath", "text"),
    "rules": ("RuleNames", "text"),
    "size": ("SizeBytes", "bytes"),
    "findings": ("OpenFindingCount", "number"),
    "changed": ("StageChangedUtc", "date"),
}
OBJECT_FILTER_LABELS = {"name": "Name", "id": "Object ID", "site": "Site", "folder": "Folder", "rules": "Rules",
                        "size": "Size", "findings": "Findings", "changed": "Stage changed"}
_COMPARISON = re.compile(r"^\s*(>=|<=|>|<|=)?\s*(.+?)\s*$")
_DATE = re.compile(r"^(\d{4})(?:-(\d{1,2})(?:-(\d{1,2}))?)?$")
DEFAULT_SORT = "changed"
DEFAULT_DIRECTION = "desc"
MAX_PAGE_SIZE = 500

# THROW numbers raised by hk.usp_TransitionStage (CONTRACT.md).
TRANSITION_ERRORS = {
    50001: "Transition not allowed",
    50002: "Object not found",
    50003: "Invalid request",
}


class DataUnavailable(Exception):
    """The database or a reporting view cannot be read."""

    def __init__(self, message: str, kind: str = "connection"):
        super().__init__(message)
        self.kind = kind  # "connection" or "schema"


class TransitionError(Exception):
    """The lifecycle transition was rejected (e.g. THROW 50001 from the proc)."""


@dataclass
class ObjectQuery:
    stage: str | None = None
    object_type: str | None = None
    rule: str | None = None
    search: str | None = None
    protected: bool = False
    sort: str = DEFAULT_SORT
    direction: str = DEFAULT_DIRECTION
    page: int = 1
    page_size: int = 50
    columns: dict = field(default_factory=dict)  # per-column filters, OBJECT_FILTERS key -> text

    def __post_init__(self) -> None:
        self.stage = (self.stage or "").strip() or None
        self.object_type = (self.object_type or "").strip() or None
        self.rule = (self.rule or "").strip() or None
        self.search = (self.search or "").strip()[:200] or None
        self.protected = str(self.protected).strip().lower() in ("1", "true", "yes", "on")
        if self.sort not in OBJECT_SORTS:
            self.sort = DEFAULT_SORT
        self.direction = "asc" if str(self.direction).lower() == "asc" else "desc"
        self.page = max(1, _to_int(self.page, 1))
        self.page_size = min(MAX_PAGE_SIZE, max(1, _to_int(self.page_size, 50)))
        self.columns = {k: str(v).strip()[:200] for k, v in (self.columns or {}).items()
                        if k in OBJECT_FILTERS and v is not None and str(v).strip()}

    @property
    def offset(self) -> int:
        return (self.page - 1) * self.page_size

    def column_conditions(self) -> tuple[list[tuple[str, str, Any]], list[str]]:
        """Return ``([(sql_column, op, value)], [invalid filter labels])`` for the column filters.

        ``op`` is ``like`` (contains, case-insensitive) or a comparison (=, >, <, >=, <=). Number filters
        take ``>10``, ``<=5`` or ``3`` (sizes also ``>1GB``); date filters take ``2026``, ``2026-12`` or
        ``2026-12-20`` with an optional comparison, matched against the whole period.
        """
        conditions, invalid = [], []
        for key, raw in self.columns.items():
            column, kind = OBJECT_FILTERS[key]
            if kind == "text":
                conditions.append((column, "like", raw))
                continue
            op, operand = _COMPARISON.match(raw).groups()
            op = op or "="
            if kind == "date":
                period = _date_period(operand)
                if period is None:
                    invalid.append(OBJECT_FILTER_LABELS[key])
                    continue
                start, end = period
                conditions.extend({"=": [(column, ">=", start), (column, "<", end)], ">": [(column, ">=", end)],
                                   ">=": [(column, ">=", start)], "<": [(column, "<", start)],
                                   "<=": [(column, "<", end)]}[op])
                continue
            number = _parse_number(operand, sizes=kind == "bytes")
            if number is None:
                invalid.append(OBJECT_FILTER_LABELS[key])
            else:
                conditions.append((column, op, number))
        return conditions, invalid


_NUMBER = re.compile(r"^(-?\d+(?:\.\d+)?)\s*([kmgt]?b)?$", re.I)
_UNITS = {"": 1, "b": 1, "kb": 1024, "mb": 1024 ** 2, "gb": 1024 ** 3, "tb": 1024 ** 4}


def _parse_number(raw: str, sizes: bool = False):
    match = _NUMBER.match(raw.strip())
    if not match or (match.group(2) and not sizes):
        return None
    value = float(match.group(1)) * _UNITS[(match.group(2) or "").lower()]
    return int(value) if value.is_integer() else value


def _date_period(raw: str) -> tuple[datetime, datetime] | None:
    """``2026`` / ``2026-12`` / ``2026-12-20`` -> [start, end) as naive UTC datetimes."""
    match = _DATE.match(raw.strip())
    if not match:
        return None
    year, month, day = (int(x) if x else None for x in match.groups())
    try:
        if day:
            start = datetime(year, month, day)
            return start, start + timedelta(days=1)
        if month:
            start = datetime(year, month, 1)
            return start, datetime(year + (month == 12), month % 12 + 1, 1)
        return datetime(year, 1, 1), datetime(year + 1, 1, 1)
    except ValueError:
        return None


@dataclass
class ObjectPage:
    rows: list[dict]
    total: int
    query: ObjectQuery = field(default_factory=ObjectQuery)

    @property
    def pages(self) -> int:
        return max(1, -(-self.total // self.query.page_size))


def _to_int(value: Any, default: int) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def escape_like(value: str) -> str:
    """Escape SQL Server LIKE wildcards so user text is matched literally."""
    return value.replace("[", "[[]").replace("%", "[%]").replace("_", "[_]")


def build_object_filter(q: ObjectQuery, fixed_stage: str | None = None) -> tuple[str, list]:
    """Return a parameterised WHERE clause for vw_ObjectCurrentState."""
    clauses: list[str] = []
    params: list[Any] = []
    stage = fixed_stage or q.stage
    if stage:
        clauses.append("LifecycleStage = ?")
        params.append(stage)
    if q.object_type:
        clauses.append("ObjectType = ?")
        params.append(q.object_type)
    if q.rule:
        # RuleNames is a ", "-separated list; match whole names only.
        clauses.append("(N', ' + RuleNames + N', ') LIKE ?")
        params.append(f"%, {escape_like(q.rule)}, %")
    if q.search:
        like = f"%{escape_like(q.search)}%"
        clauses.append("(ObjectName LIKE ? OR ObjectId LIKE ? OR ContentSource LIKE ?)")
        params.extend([like, like, like])
    if q.protected:
        clauses.append("IsProtected = 1")
    conditions, _ = q.column_conditions()
    for column, op, value in conditions:
        # column and op come from fixed whitelists (OBJECT_FILTERS and column_conditions); value is a parameter.
        if op == "like":
            clauses.append(f"{column} LIKE ?")
            params.append(f"%{escape_like(value)}%")
        else:
            clauses.append(f"{column} {op} ?")
            params.append(value)
    where = (" WHERE " + " AND ".join(clauses)) if clauses else ""
    return where, params


def build_order_by(q: ObjectQuery) -> str:
    column = OBJECT_SORTS.get(q.sort, OBJECT_SORTS[DEFAULT_SORT])
    direction = "ASC" if q.direction == "asc" else "DESC"
    return f" ORDER BY {column} {direction}, ObjectKey ASC"


_THROW_RE = re.compile(r"\[SQL Server\](.*?)\s*\((\d+)\)\s*(?:\(SQLExecDirectW\))?\s*$", re.S)


def friendly_sql_error(exc: Exception) -> tuple[int | None, str]:
    """Extract (error number, message) from a pyodbc error message."""
    text = " ".join(str(a) for a in getattr(exc, "args", ()) if isinstance(a, str)) or str(exc)
    match = _THROW_RE.search(text)
    if match:
        return int(match.group(2)), match.group(1).strip()
    number = re.search(r"\((5\d{4})\)", text)
    return (int(number.group(1)) if number else None), text


_NO_FOLDER = "(SELECT CAST(NULL AS nvarchar(1000)))"


def without_folder(sql: str) -> str:
    """Rewrite a query for a database without the FolderPath column (select-list items keep the name)."""
    sql = re.sub(r"(?:\ba\.)?\bFolderPath\b(?=\s*(?:,|FROM\b))", f"{_NO_FOLDER} AS FolderPath", sql)
    return re.sub(r"(?<!AS )(?:\ba\.)?\bFolderPath\b", _NO_FOLDER, sql)


class SqlRepository:
    """pyodbc-backed repository. A new connection is opened per call."""

    def __init__(self, connection_string: str, timeout: int = 5):
        self.connection_string = connection_string
        self.timeout = timeout

    # -- plumbing ---------------------------------------------------------
    def _connect(self):
        import pyodbc

        try:
            return pyodbc.connect(self.connection_string, timeout=self.timeout, autocommit=False)
        except pyodbc.Error as exc:
            raise DataUnavailable(f"Cannot connect to the housekeeping database: {exc}", "connection") from exc

    def _query(self, sql: str, params: Iterable[Any] = ()) -> list[dict]:
        try:
            return self._run(sql, params)
        except DataUnavailable as exc:
            # Database not yet redeployed with the additive FolderPath column: show folders as blank.
            if exc.kind != "schema" or "'FolderPath'" not in str(exc) or "FolderPath" not in sql:
                raise
            return self._run(without_folder(sql), params)

    def _run(self, sql: str, params: Iterable[Any] = ()) -> list[dict]:
        import pyodbc

        conn = self._connect()
        try:
            cur = conn.cursor()
            cur.execute(sql, *list(params))
            names = [c[0] for c in cur.description]
            return [dict(zip(names, row)) for row in cur.fetchall()]
        except pyodbc.Error as exc:
            state = exc.args[0] if exc.args else ""
            kind = "schema" if state in ("42S02", "42S22", "42000") else "connection"
            raise DataUnavailable(f"Query failed: {exc}", kind) from exc
        finally:
            conn.close()

    # -- health -----------------------------------------------------------
    def health(self) -> dict:
        rows = self._query(
            "SELECT v.name FROM sys.views AS v JOIN sys.schemas AS s ON s.schema_id = v.schema_id "
            "WHERE s.name = 'hk'"
        )
        present = {r["name"] for r in rows}
        db = self._query("SELECT DB_NAME() AS db")[0]["db"]
        return {
            "database": db,
            "views": {name: name in present for name in VIEW_NAMES},
        }

    # -- dashboard --------------------------------------------------------
    def lifecycle_summary(self) -> list[dict]:
        return self._query(
            "SELECT LifecycleStage, ObjectType, ObjectCount, TotalSizeBytes, ProtectedCount FROM hk.vw_LifecycleSummary"
        )

    def run_history(self, limit: int = 50) -> list[dict]:
        cols = ", ".join(RUN_COLUMNS)
        return self._query(
            f"SELECT TOP (?) {cols} FROM hk.vw_RunHistory ORDER BY StartedUtc DESC, RunId DESC",
            [int(limit)],
        )

    def timeline(self, days: int = 90) -> list[dict]:
        since = (datetime.now(timezone.utc) - timedelta(days=days)).date()
        return self._query(
            "SELECT EventDate, ToStage, EventCount FROM hk.vw_LifecycleTimeline "
            "WHERE EventDate >= ? ORDER BY EventDate",
            [since],
        )

    def script_tests(self) -> list[dict]:
        cols = ", ".join(TEST_COLUMNS)
        return self._query(f"SELECT {cols} FROM hk.vw_ScriptTestSummary ORDER BY Category, ScriptName")

    # -- work queue -------------------------------------------------------
    def stage_activity(self, limit_per_stage: int) -> list[dict]:
        cols = ", ".join(HISTORY_COLUMNS)
        return self._query(
            f"WITH recent AS (SELECT {cols}, ROW_NUMBER() OVER (PARTITION BY ToStage "
            "ORDER BY EventUtc DESC, EventId DESC) AS rn FROM hk.vw_ObjectHistory) "
            f"SELECT {cols} FROM recent WHERE rn <= ? ORDER BY EventUtc DESC, EventId DESC",
            [limit_per_stage],
        )

    def stage_runs(self, limit_per_stage: int) -> list[dict]:
        cols = ", ".join(STAGE_RUN_COLUMNS)
        return self._query(
            f"WITH recent AS (SELECT {cols}, ROW_NUMBER() OVER (PARTITION BY Stage "
            "ORDER BY StartedUtc DESC, StageRunId DESC) AS rn FROM hk.vw_StageProcessRun) "
            f"SELECT {cols} FROM recent WHERE rn <= ? ORDER BY StartedUtc DESC, StageRunId DESC",
            [limit_per_stage],
        )

    def scan_diagnostics(self, limit: int) -> list[dict]:
        return self._query(
            "SELECT TOP (?) RunId, RuleId, RuleName, CompletedUtc, Status, ErrorMessage "
            "FROM hk.vw_RuleRunResult WHERE ErrorMessage <> N'' OR Status = N'Failed' "
            "ORDER BY RunId DESC, CompletedUtc DESC, RuleId",
            [limit],
        )

    def archive_exceptions(self, limit: int) -> list[dict]:
        snapshots = self._query(
            "SELECT TOP (?) a.ArchiveId, a.ObjectKey, a.FolderPath, a.ArchivedUtc, a.ArchivedBy, "
            "snapshot.WarningMessage, snapshot.SectionErrors FROM hk.vw_ArchiveRecord AS a "
            "CROSS APPLY OPENJSON(a.MetadataJson) WITH (WarningMessage nvarchar(max) '$.warning', "
            "SectionErrors nvarchar(max) '$.errors' AS JSON) AS snapshot "
            "WHERE snapshot.WarningMessage <> N'' OR (LEFT(snapshot.SectionErrors, 1) = N'{' AND "
            "EXISTS (SELECT 1 FROM OPENJSON(snapshot.SectionErrors) AS e WHERE e.type = 1)) "
            "ORDER BY a.ArchivedUtc DESC, a.ArchiveId DESC",
            [limit],
        )
        issues = []
        for snapshot in snapshots:
            warning = snapshot.pop("WarningMessage")
            errors = json.loads(snapshot.pop("SectionErrors") or "{}")
            if warning:
                issues.append(dict(snapshot, Section="Snapshot warning", Message=warning))
            if isinstance(errors, dict):
                issues.extend(dict(snapshot, Section=section, Message=message)
                              for section, message in sorted(errors.items()) if isinstance(message, str))
            if len(issues) >= limit:
                break
        return issues[:limit]

    # -- discovery --------------------------------------------------------
    def rules(self) -> list[dict]:
        cols = ", ".join(RULE_COLUMNS)
        return self._query(f"SELECT {cols} FROM hk.vw_RuleFindings ORDER BY Category, RuleName")

    def rule(self, rule_id: Any) -> dict | None:
        cols = ", ".join(RULE_COLUMNS)
        try:
            # Description / LastErrorMessage / SqlFileName are additive columns (CONTRACT.md).
            rows = self._query(
                f"SELECT {cols}, Description, LastErrorMessage, SqlFileName "
                "FROM hk.vw_RuleFindings WHERE RuleId = ?", [rule_id])
        except DataUnavailable as exc:
            if exc.kind != "schema":
                raise
            rows = self._query(f"SELECT {cols} FROM hk.vw_RuleFindings WHERE RuleId = ?", [rule_id])
        return rows[0] if rows else None

    # -- objects ----------------------------------------------------------
    def objects(self, q: ObjectQuery, fixed_stage: str | None = None) -> ObjectPage:
        where, params = build_object_filter(q, fixed_stage)
        total = self._query(f"SELECT COUNT(*) AS n FROM hk.vw_ObjectCurrentState{where}", params)[0]["n"]
        cols = ", ".join(OBJECT_COLUMNS)
        sql = (
            f"SELECT {cols} FROM hk.vw_ObjectCurrentState{where}{build_order_by(q)}"
            " OFFSET ? ROWS FETCH NEXT ? ROWS ONLY"
        )
        rows = self._query(sql, params + [q.offset, q.page_size])
        return ObjectPage(rows=rows, total=int(total or 0), query=q)

    def object_types(self) -> list[str]:
        rows = self._query("SELECT DISTINCT ObjectType FROM hk.vw_LifecycleSummary ORDER BY ObjectType")
        return [r["ObjectType"] for r in rows if r["ObjectType"]]

    def get_object(self, key: Any) -> dict | None:
        cols = ", ".join(OBJECT_COLUMNS)
        rows = self._query(f"SELECT {cols} FROM hk.vw_ObjectCurrentState WHERE ObjectKey = ?", [key])
        return rows[0] if rows else None

    def object_history(self, key: Any) -> list[dict]:
        cols = ", ".join(HISTORY_COLUMNS)
        return self._query(
            f"SELECT {cols} FROM hk.vw_ObjectHistory WHERE ObjectKey = ? ORDER BY EventUtc DESC, EventId DESC",
            [key],
        )

    def objects_in_stage(self, stage: str) -> list[dict]:
        cols = ", ".join(OBJECT_COLUMNS)
        order = "LastArchivedUtc" if stage == ARCHIVED else "StageChangedUtc"
        return self._query(
            f"SELECT {cols} FROM hk.vw_ObjectCurrentState WHERE LifecycleStage = ? "
            f"ORDER BY ObjectType, {order} DESC, ObjectName",
            [stage],
        )

    def archived_objects(self) -> list[dict]:
        return self.objects_in_stage(ARCHIVED)

    def deletion_runs_since(self, since: datetime) -> list[dict]:
        return self._query(
            "SELECT StartedUtc, CompletedUtc, Notes FROM hk.vw_StageProcessRun "
            "WHERE Stage = N'Deleted' AND ProcessName = N'Deletion of due archived objects (collector delete)' "
            "AND StartedUtc >= ? AND Notes IS NOT NULL ORDER BY StartedUtc DESC, StageRunId DESC",
            [since],
        )

    def archive_snapshot(self, key: Any) -> dict:
        rows = self._query(
            "SELECT TOP (1) ArchivedUtc, MetadataJson FROM hk.vw_ArchiveRecord "
            "WHERE ObjectKey = ? ORDER BY ArchivedUtc DESC, ArchiveId DESC", [key],
        )
        return rows[0] if rows else {}

    def deleted_objects(self) -> list[dict]:
        return self.objects_in_stage(DELETED)

    # -- the only write ---------------------------------------------------
    def transition(self, key: Any, to_stage: str, actor: str, source: str,
                   notes: str | None = None, metadata_json: str | None = None) -> None:
        import pyodbc

        conn = self._connect()
        try:
            cur = conn.cursor()
            cur.execute(
                "EXEC hk.usp_TransitionStage @ObjectKey = ?, @ToStage = ?, @Actor = ?, "
                "@Source = ?, @Notes = ?, @MetadataJson = ?",
                key, to_stage, actor, source, notes, metadata_json,
            )
            # Drain any result sets so errors raised after the first one surface here.
            while cur.nextset():
                pass
            conn.commit()
        except pyodbc.Error as exc:
            conn.rollback()
            number, message = friendly_sql_error(exc)
            if number in TRANSITION_ERRORS:
                raise TransitionError(f"{TRANSITION_ERRORS[number]}: {message}") from exc
            state = exc.args[0] if exc.args else ""
            if state in ("08001", "08S01", "HYT00"):
                raise DataUnavailable(f"Cannot reach the housekeeping database: {exc}", "connection") from exc
            raise TransitionError(f"The database rejected the change: {message}") from exc
        finally:
            conn.close()


class ReadOnlyRepository:
    """Reads from ``inner``; refuses lifecycle changes. Used for non-default environments."""

    def __init__(self, inner, environment: str):
        self._inner = inner
        self.environment = environment

    def __getattr__(self, name):
        return getattr(self._inner, name)

    def transition(self, *args, **kwargs) -> None:
        raise TransitionError(f"{self.environment} is read-only on this site; lifecycle changes are only made "
                              "in the default environment.")


def today_utc() -> date:
    return datetime.now(timezone.utc).date()
