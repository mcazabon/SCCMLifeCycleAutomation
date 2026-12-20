"""Configuration from environment variables."""
from __future__ import annotations

import os
import re
import secrets

from .resources import load_resource, resources_path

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
    """Only allow the ConfigMgrHousekeeping database, the one the deploy and reset scripts manage."""
    match = re.search(r"(?:^|;)\s*(?:Database|Initial Catalog)\s*=\s*\{?([^;}]*)", conn, re.I)
    database = (match.group(1).strip() if match else "")
    if database.upper().startswith("CM_"):
        raise UnsafeConnectionString(
            f"HK_DB_CONN points at the ConfigMgr site database '{database}'. "
            "The reporting site may only read the ConfigMgrHousekeeping database."
        )
    if database and database.lower() != "configmgrhousekeeping":
        raise UnsafeConnectionString(
            f"HK_DB_CONN points at database '{database}'. The reporting site only reads ConfigMgrHousekeeping, "
            "the database that Deploy-ReportingDatabase.ps1 and Reset-ToBaseline.sql manage."
        )
    return conn


ENVIRONMENTS = ("DEV", "UAT", "PROD")
DEFAULT_ENVIRONMENT = "UAT"
DEFAULT_SITE_CODES = {"UAT": "CAS"}


def load_environments(environ=None) -> tuple[str, dict, dict]:
    """Return (default environment, {env: connection string}, {env: site code}).

    Each environment is a separate ConfigMgr hierarchy with its own ConfigMgrHousekeeping database,
    because object keys (for example Collection:SMS00001) are only unique within one hierarchy.
    HK_DB_CONN_<ENV> configures an environment; HK_DB_CONN is used for the default environment.
    Otherwise each environment tagged in Library\\Resources.xml is used.
    """
    environ = os.environ if environ is None else environ
    default = (environ.get("HK_DEFAULT_ENV") or DEFAULT_ENVIRONMENT).strip().upper()
    if default not in ENVIRONMENTS:
        raise ValueError(f"HK_DEFAULT_ENV must be one of {', '.join(ENVIRONMENTS)}, not '{default}'.")
    path = resources_path(environ)
    resources = {env: load_resource(env, path) for env in ENVIRONMENTS}
    conns = {env: environ.get(f"HK_DB_CONN_{env}", "").strip() for env in ENVIRONMENTS}
    if not conns[default]:
        conns[default] = environ.get("HK_DB_CONN", "").strip()
    for env, resource in resources.items():
        if not conns[env] and resource:
            conns[env] = resource.hk_conn
    if not conns[default]:
        conns[default] = DEFAULT_CONNECTION_STRING
    conns = {env: check_connection_string(conn) for env, conn in conns.items() if conn}
    sites = {env: (environ.get(f"HK_SITE_{env}") or (resources[env].site_code if resources[env] else "")
                   or DEFAULT_SITE_CODES.get(env, "")).strip().upper()
             for env in ENVIRONMENTS}
    return default, conns, sites


def load_config() -> dict:
    default_env, env_conns, env_sites = load_environments()
    return {
        "HK_DEFAULT_ENV": default_env,
        "HK_ENV_CONNS": env_conns,
        "HK_ENV_SITES": env_sites,
        "HK_DB_CONN": env_conns[default_env],
        "HK_DB_TIMEOUT": int(os.environ.get("HK_DB_TIMEOUT", "5")),
        "HK_PAGE_SIZE": int(os.environ.get("HK_PAGE_SIZE", "50")),
        "SECRET_KEY": os.environ.get("HK_SECRET_KEY") or secrets.token_hex(32),
        "SESSION_COOKIE_HTTPONLY": True,
        "SESSION_COOKIE_SAMESITE": "Strict",
        "MAX_CONTENT_LENGTH": 64 * 1024,
        "DEBUG": False,
    }
