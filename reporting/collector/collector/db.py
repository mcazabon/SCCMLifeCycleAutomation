"""Database access: read-only ConfigMgr reader and hk reporting DB writer."""
from __future__ import annotations

import base64
import datetime as dt
import decimal
import json
import logging
import uuid
from typing import Any, Iterable

from .sqlguard import assert_read_only

log = logging.getLogger("collector.db")


def utc_now() -> dt.datetime:
    """Naive UTC timestamp for datetime2 parameters."""
    return dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)


def _connect(conn_str: str, autocommit: bool, timeout: int = 30):
    import pyodbc  # imported lazily so unit tests don't need a driver

    return pyodbc.connect(conn_str, autocommit=autocommit, timeout=timeout)


def to_jsonable(value: Any) -> Any:
    if value is None or isinstance(value, (str, int, float, bool)):
        return value
    if isinstance(value, (dt.datetime, dt.date, dt.time)):
        return value.isoformat()
    if isinstance(value, decimal.Decimal):
        return int(value) if value == value.to_integral_value() else float(value)
    if isinstance(value, (bytes, bytearray, memoryview)):
        b = bytes(value)
        return "0x" + b.hex() if len(b) <= 64 else base64.b64encode(b).decode("ascii")
    if isinstance(value, uuid.UUID):
        return str(value)
    return str(value)


def rows_to_dicts(cursor) -> list[dict[str, Any]]:
    if cursor.description is None:
        return []
    cols = [d[0] for d in cursor.description]
    return [dict(zip(cols, row)) for row in cursor.fetchall()]


def jsonable_row(row: dict[str, Any]) -> dict[str, Any]:
    return {k: to_jsonable(v) for k, v in row.items()}


def dumps(obj: Any) -> str:
    return json.dumps(obj, default=to_jsonable, ensure_ascii=False)


class CmReader:
    """Strictly read-only access to the ConfigMgr site database.

    * every query is validated by :func:`assert_read_only` (SELECT/WITH only)
    * the session uses ApplicationIntent=ReadOnly (from the default connection string),
      READ UNCOMMITTED isolation (no shared locks on ConfigMgr tables), and every
      implicit transaction is rolled back, never committed.
    """

    def __init__(self, conn_str: str, query_timeout: int = 300):
        self._conn = _connect(conn_str, autocommit=False)
        self._conn.timeout = query_timeout
        cur = self._conn.cursor()
        cur.execute("SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; SET LOCK_TIMEOUT 30000;")
        cur.execute(assert_read_only("SELECT @@SERVERNAME AS ServerName, DB_NAME() AS DatabaseName"))
        self.server_name, self.database_name = cur.fetchone()
        cur.close()
        self._conn.rollback()

    def query(self, sql: str, params: Iterable[Any] = ()) -> list[dict[str, Any]]:
        assert_read_only(sql)
        cur = self._conn.cursor()
        try:
            cur.execute(sql, *list(params))
            rows = rows_to_dicts(cur)
            # Some rule files return a leading empty result set; take the first with columns.
            while cur.description is None and cur.nextset():
                rows = rows_to_dicts(cur)
            return rows
        finally:
            cur.close()
            self._conn.rollback()

    def close(self) -> None:
        try:
            self._conn.rollback()
        finally:
            self._conn.close()


class HkDb:
    """Writer for the ConfigMgrHousekeeping reporting database (explicit transactions)."""

    def __init__(self, conn_str: str):
        self.conn = _connect(conn_str, autocommit=False)
        cur = self.conn.cursor()
        cur.execute("SELECT DB_NAME()")
        self.database_name = cur.fetchone()[0]
        cur.close()
        self.conn.rollback()
        if self.database_name != "ConfigMgrHousekeeping":
            raise RuntimeError(
                f"HK_DB_CONN points at database '{self.database_name}', expected 'ConfigMgrHousekeeping'."
            )

    def query(self, sql: str, params: Iterable[Any] = ()) -> list[dict[str, Any]]:
        cur = self.conn.cursor()
        try:
            cur.execute(sql, *list(params))
            return rows_to_dicts(cur)
        finally:
            cur.close()

    def execute(self, sql: str, params: Iterable[Any] = ()) -> list[dict[str, Any]]:
        """Execute a statement/proc and return the first result set (if any)."""
        cur = self.conn.cursor()
        try:
            cur.execute(sql, *list(params))
            rows: list[dict[str, Any]] = []
            while True:
                if cur.description is not None:
                    rows = rows_to_dicts(cur)
                    break
                if not cur.nextset():
                    break
            return rows
        finally:
            cur.close()

    def record_stage_run(self, stage: str, process_name: str, actor: str, started_utc: dt.datetime, status: str,
                         processed: int = 0, failed: int = 0, collection_run_id: int | None = None,
                         notes: str | None = None) -> int | None:
        """Record one lifecycle stage process run (hk.usp_RecordStageRun).

        Best effort: a failure here is logged and never fails the stage process. Callers
        must commit their own work first because a failure rolls back the transaction.
        """
        try:
            rows = self.execute(
                "EXEC hk.usp_RecordStageRun @Stage=?, @ProcessName=?, @Actor=?, @StartedUtc=?, @Status=?, "
                "@ObjectsProcessed=?, @ObjectsFailed=?, @CollectionRunId=?, @Notes=?",
                [stage, process_name, actor, started_utc, status, processed, failed, collection_run_id, notes])
            self.commit()
            return rows[0].get("StageRunId") if rows else None
        except Exception as exc:
            try:
                self.rollback()
            except Exception:  # pragma: no cover
                pass
            log.warning("Could not record %s stage run '%s': %s", stage, process_name, exc)
            return None

    def commit(self) -> None:
        self.conn.commit()

    def rollback(self) -> None:
        self.conn.rollback()

    def close(self) -> None:
        try:
            self.conn.rollback()
        finally:
            self.conn.close()
