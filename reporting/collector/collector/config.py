"""Configuration (environment variables with example defaults)."""
from __future__ import annotations

import os
import re
from dataclasses import dataclass
from pathlib import Path

from .resources import load_resource, resources_path

DEFAULT_HK_DB_CONN = (
    "Driver={ODBC Driver 18 for SQL Server};Server=reporting-sql.example\\INSTANCE;"
    "Database=ConfigMgrHousekeeping;Trusted_Connection=yes;TrustServerCertificate=yes"
)
DEFAULT_CM_DB_CONN = (
    "Driver={ODBC Driver 18 for SQL Server};Server=configmgr-sql.example;"
    "Database=CM_CAS;Trusted_Connection=yes;TrustServerCertificate=yes;ApplicationIntent=ReadOnly"
)

# collector/collector/config.py -> repo root is three levels up from this package dir.
PACKAGE_DIR = Path(__file__).resolve().parent
REPO_ROOT = PACKAGE_DIR.parents[2]


@dataclass(frozen=True)
class Settings:
    hk_conn: str
    cm_conn: str
    site_code: str
    rules_dir: Path
    actor: str
    epp_conn: str | None = None   # EPP staging database (dbo.spdw_vwSFSoftwarePackages); None = not configured

    @property
    def cm_server(self) -> str:
        return conn_value(self.cm_conn, "Server") or "unknown"

    @property
    def cm_database(self) -> str:
        return conn_value(self.cm_conn, "Database") or "unknown"


def conn_value(conn: str, key: str) -> str | None:
    m = re.search(r"(?:^|;)\s*" + re.escape(key) + r"\s*=\s*([^;]*)", conn, re.IGNORECASE)
    return m.group(1).strip().strip("{}") if m else None


def load_settings(environ=None) -> Settings:
    """Environment variables first, then Library\\Resources.xml for HK_ENVIRONMENT (default UAT)."""
    environ = os.environ if environ is None else environ
    resource = load_resource(environ.get("HK_ENVIRONMENT") or "UAT", resources_path(environ))
    return Settings(
        hk_conn=environ.get("HK_DB_CONN") or (resource.hk_conn if resource else DEFAULT_HK_DB_CONN),
        cm_conn=environ.get("CM_DB_CONN") or (resource.cm_conn if resource else DEFAULT_CM_DB_CONN),
        site_code=(environ.get("HK_SITE_CODE") or (resource.site_code if resource else "CAS"))[:3].upper(),
        rules_dir=Path(environ.get("HK_RULES_DIR") or (REPO_ROOT / "SQL Queries")),
        actor=environ.get("HK_ACTOR") or "collector",
        epp_conn=environ.get("EPP_DB_CONN") or (resource.epp_conn if resource else None),
    )
