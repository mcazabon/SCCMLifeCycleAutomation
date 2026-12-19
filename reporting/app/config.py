"""Configuration from environment variables."""
from __future__ import annotations

import os
import re
import secrets

DEFAULT_CONNECTION_STRING = (
    "Driver={ODBC Driver 18 for SQL Server};"
    "Server=reporting-sql.example\\INSTANCE;"
    "Database=ConfigMgrHousekeeping;"
    "Trusted_Connection=yes;"
    "TrustServerCertificate=yes;"
)


class UnsafeConnectionString(ValueError):
    pass


def check_connection_string(conn: str) -> str:
    """Refuse to point the site at a ConfigMgr site database (CM_xxx)."""
    match = re.search(r"(?:^|;)\s*(?:Database|Initial Catalog)\s*=\s*\{?([^;}]*)", conn, re.I)
    database = (match.group(1).strip() if match else "")
    if database.upper().startswith("CM_"):
        raise UnsafeConnectionString(
            f"HK_DB_CONN points at the ConfigMgr site database '{database}'. "
            "The reporting site may only read the ConfigMgrHousekeeping database."
        )
    return conn


def load_config() -> dict:
    return {
        "HK_DB_CONN": check_connection_string(os.environ.get("HK_DB_CONN") or DEFAULT_CONNECTION_STRING),
        "HK_DB_TIMEOUT": int(os.environ.get("HK_DB_TIMEOUT", "5")),
        "HK_PAGE_SIZE": int(os.environ.get("HK_PAGE_SIZE", "50")),
        "SECRET_KEY": os.environ.get("HK_SECRET_KEY") or secrets.token_hex(32),
        "SESSION_COOKIE_HTTPONLY": True,
        "SESSION_COOKIE_SAMESITE": "Strict",
        "MAX_CONTENT_LENGTH": 64 * 1024,
        "DEBUG": False,
    }
