"""EPP (Enterprise Product Portfolio) validation of applications and packages.

EPP records are read (read-only) from the staging view::

    SELECT [EPP Status], [Package Name], [Package Short Name]
    FROM [dbo].[spdw_vwSFSoftwarePackages]

An SCCM application or package matches an EPP record when its name, with any RETIRED_ archive
prefix removed, equals [Package Short Name] or, failing that, [Package Name] (trimmed,
case-insensitive; no partial matching). Only EPP Status 'Retired' allows deletion. When a name
has several EPP records, the least deletable status wins (any active status, then blank, then
Retired), so one Live record keeps the object.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Callable

from .db import CmReader

EPP_VIEW = "dbo.spdw_vwSFSoftwarePackages"
EPP_SQL = f"SELECT [EPP Status], [Package Name], [Package Short Name] FROM {EPP_VIEW}"
RETIRED_STATUS = "Retired"
RETIRED_PREFIX = "RETIRED_"
# Object types that EPP describes.
EPP_OBJECT_TYPES = frozenset({"Application", "Package"})


def is_retired(status: Any) -> bool:
    return isinstance(status, str) and status.strip().casefold() == RETIRED_STATUS.casefold()


def status_rank(status: Any) -> int:
    """Higher = less deletable: active statuses 3, blank 2, Retired 1."""
    if status is None or not str(status).strip():
        return 2
    return 1 if is_retired(status) else 3


def match_key(name: Any) -> str | None:
    if name is None:
        return None
    text = str(name).strip()
    if text[:len(RETIRED_PREFIX)].upper() == RETIRED_PREFIX:
        text = text[len(RETIRED_PREFIX):].strip()
    return text.casefold() or None


@dataclass(frozen=True)
class EppMatch:
    status: str | None
    package_name: str | None
    short_name: str | None
    match_type: str          # "ShortName" or "PackageName"
    records: int = 1         # EPP records sharing the matched name

    @property
    def retired(self) -> bool:
        return is_retired(self.status)

    def details(self) -> dict[str, Any]:
        return {"EppStatus": self.status, "EppPackageName": self.package_name,
                "EppShortName": self.short_name, "EppMatchType": self.match_type, "EppRecords": self.records}


@dataclass
class EppIndex:
    by_short: dict[str, list[dict[str, Any]]] = field(default_factory=dict)
    by_name: dict[str, list[dict[str, Any]]] = field(default_factory=dict)
    rows: int = 0

    @classmethod
    def from_rows(cls, rows: list[dict[str, Any]]) -> "EppIndex":
        index = cls(rows=len(rows))
        for row in rows:
            for key, target in ((match_key(row.get("Package Short Name")), index.by_short),
                                (match_key(row.get("Package Name")), index.by_name)):
                if key:
                    target.setdefault(key, []).append(row)
        return index

    def match(self, name: Any) -> EppMatch | None:
        key = match_key(name)
        if key is None:
            return None
        for match_type, table in (("ShortName", self.by_short), ("PackageName", self.by_name)):
            records = table.get(key)
            if records:
                row = max(records, key=lambda r: status_rank(r.get("EPP Status")))
                status = row.get("EPP Status")
                return EppMatch(status.strip() if isinstance(status, str) else status, row.get("Package Name"),
                                row.get("Package Short Name"), match_type, len(records))
        return None


def load_index(query: Callable[[str], list[dict[str, Any]]]) -> EppIndex:
    rows = query(EPP_SQL)
    if not rows:
        raise LookupError(f"{EPP_VIEW} returned no rows.")
    return EppIndex.from_rows(rows)


class EppSource:
    """Loads the EPP index once on first use. ``index()`` raises the load error on every call."""

    def __init__(self, conn: str | None, reader_factory: Callable[[str], Any] = CmReader):
        self.conn = conn
        self._factory = reader_factory
        self._index: EppIndex | None = None
        self._error: str | None = None

    @property
    def configured(self) -> bool:
        return bool(self.conn)

    @property
    def error(self) -> str | None:
        return self._error

    def index(self) -> EppIndex:
        if self._index is not None:
            return self._index
        if self._error is None:
            if not self.conn:
                self._error = ("EPP database not configured (set EPP_DB_CONN or add a <spdwsql> node "
                               "to Library\\Resources.xml).")
            else:
                reader = None
                try:
                    reader = self._factory(self.conn)
                    self._index = load_index(reader.query)
                    return self._index
                except Exception as exc:
                    self._error = f"EPP lookup failed: {type(exc).__name__}: {exc}"
                finally:
                    if reader is not None:
                        reader.close()
        raise RuntimeError(self._error)
