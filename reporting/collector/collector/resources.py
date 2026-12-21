"""Read SCCM and reporting database details from Library\\Resources.xml.

Each node under <sites> is tagged with an empty environment attribute (uat="", dev="", prod="").
The ConfigMgr site node has site, sccmserver, sqlserver and sccmsqldbname; the <reportingsql> node
has sqlserver and optionally sqldbname, which must be ConfigMgrHousekeeping (the only database the deploy and reset scripts manage). Without a <reportingsql> node, the reporting database is
ConfigMgrHousekeeping on the site's SQL server. The optional <spdwsql> node (sqlserver, sqldbname)
is the EPP staging database holding dbo.spdw_vwSFSoftwarePackages; a node tagged for the environment
wins, otherwise the first <spdwsql> node is used. Keep in step with app/resources.py
and Library/Resources.ps1.
"""
from __future__ import annotations

import os
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path

REPORTING_DATABASE = "ConfigMgrHousekeeping"
DEFAULT_RESOURCES_PATH = Path(__file__).resolve().parents[3] / "Library" / "Resources.xml"


@dataclass(frozen=True)
class Resource:
    environment: str
    site_code: str
    site_server: str
    cm_sql_server: str
    cm_database: str
    reporting_sql_server: str
    reporting_database: str
    epp_sql_server: str | None = None
    epp_database: str | None = None

    @property
    def epp_conn(self) -> str | None:
        if not (self.epp_sql_server and self.epp_database):
            return None
        return odbc_connection_string(self.epp_sql_server, self.epp_database, read_only=True)

    @property
    def hk_conn(self) -> str:
        return odbc_connection_string(self.reporting_sql_server, self.reporting_database)

    @property
    def cm_conn(self) -> str:
        return odbc_connection_string(self.cm_sql_server, self.cm_database, read_only=True)


def odbc_connection_string(server: str, database: str, read_only: bool = False) -> str:
    conn = (f"Driver={{ODBC Driver 18 for SQL Server}};Server={server};Database={database};"
            "Trusted_Connection=yes;TrustServerCertificate=yes;")
    return conn + ("ApplicationIntent=ReadOnly;" if read_only else "")


def resources_path(environ=None) -> Path:
    environ = os.environ if environ is None else environ
    return Path(environ.get("HK_RESOURCES_XML") or DEFAULT_RESOURCES_PATH)


def load_resource(environment: str, path: Path | None = None) -> Resource | None:
    """Return the resources tagged for ``environment``, or None if the file or site node is missing."""
    path = path or resources_path()
    if not path.is_file():
        return None
    attr = environment.lower()
    root = ET.parse(path).getroot()
    nodes = [n for n in root if attr in n.attrib]
    site = next((n for n in nodes if "site" in n.attrib and "sccmserver" in n.attrib), None)
    if site is None:
        return None
    missing = [a for a in ("site", "sccmserver", "sqlserver", "sccmsqldbname") if not site.get(a, "").strip()]
    if missing:
        raise ValueError(f"The {environment.upper()} site node in '{path}' has no {', '.join(missing)} value.")
    reporting = next((n for n in nodes if n.tag == "reportingsql"), None)
    reporting_database = (reporting.get("sqldbname", "").strip() if reporting is not None else "") or REPORTING_DATABASE
    if reporting_database.lower() != REPORTING_DATABASE.lower():
        # The deployment and Reset-ToBaseline.sql scripts only ever touch ConfigMgrHousekeeping.
        raise ValueError(f"The {environment.upper()} reportingsql node in '{path}' names database "
                         f"'{reporting_database}'; only {REPORTING_DATABASE} is supported.")
    cm_server = site.get("sqlserver").strip()
    epp = next((n for n in nodes if n.tag == "spdwsql"), None)
    if epp is None:
        epp = next((n for n in root if n.tag == "spdwsql"), None)
    return Resource(
        environment=environment.upper(),
        site_code=site.get("site").strip().upper(),
        site_server=site.get("sccmserver").strip(),
        cm_sql_server=cm_server,
        cm_database=site.get("sccmsqldbname").strip(),
        reporting_sql_server=(reporting.get("sqlserver", "").strip() if reporting is not None else "") or cm_server,
        reporting_database=REPORTING_DATABASE,
        epp_sql_server=(epp.get("sqlserver", "").strip() or None) if epp is not None else None,
        epp_database=(epp.get("sqldbname", "").strip() or None) if epp is not None else None,
    )
