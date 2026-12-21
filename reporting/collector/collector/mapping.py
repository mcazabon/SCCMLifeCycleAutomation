"""Pure row -> managed-object mapping (unit-testable, no database access)."""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Any

from .db import jsonable_row
from .rules import RuleSpec

OBJECT_TYPES = frozenset({
    "Application", "Package", "DriverPackage", "TaskSequence", "BootImage", "OSImage",
    "OSUpgradePackage", "Collection", "ConfigurationItem", "ConfigurationBaseline",
    "SoftwareUpdateGroup", "UpdatePackage", "Deployment",
})

PACKAGE_TYPES = frozenset({
    "Package", "DriverPackage", "TaskSequence", "BootImage", "OSImage", "OSUpgradePackage", "UpdatePackage",
})

_PKG_ID = re.compile(r"^([A-Z][A-Z0-9]{2})[0-9A-F]{5}$", re.IGNORECASE)

MAX_ID, MAX_NAME, MAX_SOURCE = 100, 400, 1000

# Administrators opt an object out of lifecycle automation by putting this marker in its
# ConfigMgr comment/description. Such objects are reported as Protected.
PROTECTION_MARKER = "SkipAutomationRemoval"
MAX_PROTECTION_NOTE = 400
# Rule result columns that carry the ConfigMgr comment/description (fallback source).
COMMENT_COLUMNS = ("CollectionComment", "Comment", "Comments", "Description", "LocalizedDescription",
                   "AdminComments", "AdministratorComments")


def protection_note(*texts: Any) -> str | None:
    """Return the first comment containing the marker (case-insensitive), trimmed; else None."""
    marker = PROTECTION_MARKER.casefold()
    for text in texts:
        if isinstance(text, str) and marker in text.casefold():
            return " ".join(text.split())[:MAX_PROTECTION_NOTE]
    return None


@dataclass
class MappedObject:
    object_type: str
    object_id: str
    object_name: str
    site_code: str
    content_source: str | None = None
    size_bytes: int | None = None
    details: dict[str, Any] = field(default_factory=dict)
    # None = protection could not be determined (flag left unchanged in the database).
    is_protected: bool | None = None
    protection_note: str | None = None
    # ConfigMgr console folder (ObjectPath, '/' = node root); None = unknown, left unchanged.
    folder_path: str | None = None

    @property
    def object_key(self) -> str:
        return object_key(self.object_type, self.object_id)


def object_key(object_type: str, object_id: str) -> str:
    return f"{object_type}:{object_id}"


def parse_object_key(key: str) -> tuple[str, str]:
    object_type, sep, object_id = key.partition(":")
    if not sep or object_type not in OBJECT_TYPES or not object_id:
        raise ValueError(f"Invalid ObjectKey '{key}'. Expected '<ObjectType>:<ObjectId>'.")
    return object_type, object_id


def derive_site_code(object_id: str, explicit: Any, default_site: str) -> str:
    """Owning site: explicit SourceSite column, else PackageID/CollectionID prefix, else default.

    'SMS' prefixes (built-in collections/packages) belong to the hierarchy root -> default site.
    """
    if isinstance(explicit, str) and explicit.strip():
        return explicit.strip()[:3].upper()
    m = _PKG_ID.match(object_id or "")
    if m and m.group(1).upper() != "SMS":
        return m.group(1).upper()
    return default_site


def _clean(value: Any) -> str | None:
    if value is None:
        return None
    s = str(value).strip()
    return s or None


def _name(spec: RuleSpec, row: dict[str, Any], object_id: str) -> str:
    if spec.name_template:
        safe = {k: ("" if v is None else v) for k, v in row.items()}
        try:
            name = spec.name_template.format(**safe).strip()
        except (KeyError, IndexError, ValueError):
            name = ""
    else:
        name = _clean(row.get(spec.name_col)) if spec.name_col else None
    return (name or object_id)[:MAX_NAME]


def map_rows(spec: RuleSpec, rows: list[dict[str, Any]], default_site: str) -> tuple[list[MappedObject], int]:
    """Map result rows to unique objects. Returns (objects, rows_skipped_without_id).

    Raises KeyError if the identifier column is absent from a non-empty result set
    (schema drift) so the rule is recorded as failed rather than silently empty.
    """
    if spec.object_type not in OBJECT_TYPES:
        raise ValueError(f"Unknown object type '{spec.object_type}'.")
    if rows and spec.id_col not in rows[0]:
        raise KeyError(f"Identifier column '{spec.id_col}' not present in result set "
                       f"(columns: {', '.join(rows[0].keys())}).")
    by_key: dict[str, MappedObject] = {}
    skipped = 0
    for row in rows:
        object_id = _clean(row.get(spec.id_col))
        if object_id is None:
            skipped += 1
            continue
        object_id = object_id[:MAX_ID]
        key = object_key(spec.object_type, object_id)
        if key in by_key:
            by_key[key].details["DuplicateRowCount"] = by_key[key].details.get("DuplicateRowCount", 1) + 1
            continue
        source = _clean(row.get(spec.source_col)) if spec.source_col else None
        by_key[key] = MappedObject(
            object_type=spec.object_type,
            object_id=object_id,
            object_name=_name(spec, row, object_id),
            site_code=derive_site_code(object_id, row.get(spec.site_col) if spec.site_col else None, default_site),
            content_source=source[:MAX_SOURCE] if source else None,
            details=jsonable_row(row),
        )
    return list(by_key.values()), skipped


def kb_to_bytes(kb: Any) -> int | None:
    try:
        v = int(kb)
    except (TypeError, ValueError):
        return None
    return v * 1024 if v >= 0 else None
