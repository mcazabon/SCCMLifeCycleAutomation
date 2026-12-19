"""Read-only guard for SQL sent to the ConfigMgr site database.

Every statement executed against CM_CAS passes through :func:`assert_read_only`.
It rejects anything that is not a single SELECT/CTE query (no DML, DDL, EXEC,
SELECT INTO, linked-server/bulk access, USE, etc.).
"""
from __future__ import annotations

import re

_FORBIDDEN = re.compile(
    r"\b(INSERT|UPDATE|DELETE|MERGE|DROP|ALTER|CREATE|TRUNCATE|EXEC|EXECUTE|GRANT|REVOKE|DENY|"
    r"BACKUP|RESTORE|DBCC|SHUTDOWN|KILL|INTO|OPENROWSET|OPENQUERY|OPENDATASOURCE|OPENXML|BULK|"
    r"WRITETEXT|UPDATETEXT|USE|RECONFIGURE|WAITFOR|DECLARE|SET|BEGIN|COMMIT|ROLLBACK|SAVE|"
    r"SP_\w+|XP_\w+)\b",
    re.IGNORECASE,
)


class UnsafeSqlError(ValueError):
    """Raised when SQL destined for the ConfigMgr database is not read-only."""


def strip_comments_and_literals(sql: str) -> str:
    """Remove comments and string literals (keeps structure for keyword scanning)."""
    out: list[str] = []
    i, n = 0, len(sql)
    while i < n:
        c = sql[i]
        if sql.startswith("--", i):
            j = sql.find("\n", i)
            i = n if j < 0 else j
        elif sql.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if sql.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif sql.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            out.append(" ")
        elif c == "'" or (c in "Nn" and i + 1 < n and sql[i + 1] == "'" and (i == 0 or not (sql[i - 1].isalnum() or sql[i - 1] == "_"))):
            i += 2 if c != "'" else 1
            while i < n:
                if sql[i] == "'":
                    if i + 1 < n and sql[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            out.append("''")
        elif c == "[":
            j = sql.find("]", i)
            i = n if j < 0 else j + 1
            out.append("[x]")
        else:
            out.append(c)
            i += 1
    return "".join(out)


def assert_read_only(sql: str) -> str:
    """Return ``sql`` unchanged if it is a single read-only query, else raise."""
    body = strip_comments_and_literals(sql).strip()
    if not body:
        raise UnsafeSqlError("SQL is empty.")
    if not re.match(r"^\(*\s*(SELECT|WITH)\b", body, re.IGNORECASE):
        raise UnsafeSqlError("Only SELECT/WITH queries may be executed against the ConfigMgr database.")
    if ";" in body.rstrip().rstrip(";"):
        raise UnsafeSqlError("Multiple statements are not allowed against the ConfigMgr database.")
    m = _FORBIDDEN.search(body)
    if m:
        raise UnsafeSqlError(f"Forbidden keyword '{m.group(1)}' in SQL destined for the ConfigMgr database.")
    if re.search(r"^\s*GO\s*$", body, re.IGNORECASE | re.MULTILINE):
        raise UnsafeSqlError("Batch separators (GO) are not allowed.")
    return sql
