"""Read-only ConfigMgr lookups: enrichment, existence checks, archive metadata."""
from __future__ import annotations

from typing import Any, Callable

from .mapping import COMMENT_COLUMNS, PACKAGE_TYPES, MappedObject, kb_to_bytes, protection_note

# ---------------------------------------------------------------------------
# Enrichment (size / content source / owning site)
# ---------------------------------------------------------------------------
PACKAGE_ENRICH_SQL = """
SELECT s.PackageID AS ObjectId, p.PkgSourcePath AS ContentSource,
       COALESCE(p.SourceSite, s.SourceSite) AS SiteCode, s.SourceSize AS SizeKB
FROM v_PackageStatusRootSummarizer s
LEFT JOIN v_Package p ON p.PackageID = s.PackageID
UNION ALL
SELECT p.PackageID, p.PkgSourcePath, p.SourceSite, NULL
FROM v_Package p
WHERE NOT EXISTS (SELECT 1 FROM v_PackageStatusRootSummarizer s WHERE s.PackageID = p.PackageID)"""

# v_ContentInfo/v_CIToContent are empty at a CAS, so the deployment type XML
# (Content/Location) is used as a fallback source location.
APPLICATION_ENRICH_SQL = """
SELECT x.AppModelName AS ObjectId, MIN(x.ContentSource) AS ContentSource, SUM(x.SizeKB) AS SizeKB
FROM (
    SELECT dt.AppModelName, c.ContentSource, CAST(c.SourceSize AS bigint) AS SizeKB
    FROM fn_ListDeploymentTypeCIs(1033) dt
    JOIN v_CIToContent cc ON cc.CI_ID = dt.CI_ID
    JOIN v_ContentInfo c ON c.Content_ID = cc.ContentID
    WHERE dt.IsLatest = 1
    UNION ALL
    SELECT dt.AppModelName, loc.n.value('.', 'nvarchar(1000)'), NULL
    FROM fn_ListDeploymentTypeCIs(1033) dt
    JOIN v_ConfigurationItems ci ON ci.CI_ID = dt.CI_ID
    CROSS APPLY ci.SDMPackageDigest.nodes('//*:Content/*:Location') AS loc(n)
    WHERE dt.IsLatest = 1
) x
GROUP BY x.AppModelName"""

DEPLOYMENT_ENRICH_SQL = """
SELECT CAST(AssignmentID AS nvarchar(20)) AS ObjectId, SourceSite AS SiteCode FROM v_CIAssignment
UNION ALL
SELECT AdvertisementID, SourceSite FROM v_Advertisement"""

# ---------------------------------------------------------------------------
# Protection (SkipAutomationRemoval) – ConfigMgr comment / description per object
# ---------------------------------------------------------------------------
# v_Package covers every package type, including task sequences (Description).
PACKAGE_COMMENT_SQL = "SELECT PackageID AS ObjectId, Description AS Comment FROM v_Package"
# v_Collections.CollectionID is the internal integer key; the collection ID (e.g. CAS00046) is SiteID.
COLLECTION_COMMENT_SQL = "SELECT SiteID AS ObjectId, CollectionComment AS Comment FROM v_Collections"
# Application "Administrator comments" are the localized CI description (any locale).
APPLICATION_COMMENT_SQL = """
SELECT ci.ModelName AS ObjectId, p.Description AS Comment
FROM v_ConfigurationItems ci
JOIN v_LocalizedCIProperties p ON p.CI_ID = ci.CI_ID
WHERE ci.IsLatest = 1 AND ci.IsTombstoned = 0 AND p.Description IS NOT NULL"""

PROTECTION_SQL: dict[str, tuple[str, str]] = {
    "Collection": ("collectionComment", COLLECTION_COMMENT_SQL),
    "Application": ("applicationComment", APPLICATION_COMMENT_SQL),
    **{t: ("packageComment", PACKAGE_COMMENT_SQL) for t in PACKAGE_TYPES},
}

# ---------------------------------------------------------------------------
# Console folder. vFolderMembers.InstanceKey is the package ID, collection ID (SiteID) or
# CI ModelName, i.e. our ObjectId. Objects with no folder membership sit at the node root.
# ---------------------------------------------------------------------------
FOLDER_SQL = "SELECT InstanceKey AS ObjectId, ObjectPath FROM vFolderMembers"
ROOT_FOLDER = "/"
# Types whose ObjectId is known to match InstanceKey, so "no membership" means the root folder.
ROOT_FOLDER_TYPES = frozenset({
    "Application", "Package", "DriverPackage", "TaskSequence", "BootImage", "OSImage", "OSUpgradePackage",
    "Collection", "ConfigurationItem", "ConfigurationBaseline",
})
MAX_FOLDER = 1000


class Enricher:
    """Lazily loads per-type lookup tables and fills ContentSource/SizeBytes/SiteCode."""

    def __init__(self, query: Callable[[str], list[dict[str, Any]]]):
        self._query = query
        self._cache: dict[str, dict[str, dict[str, Any]]] = {}
        self._comments: dict[str, dict[str, list[str]] | None] = {}
        self._folders: dict[str, str] | None = None
        self._folders_loaded = False
        self.errors: dict[str, str] = {}

    def folder_path(self, object_type: str, object_id: str) -> str | None:
        """Console folder of the object ('/' = node root), or None when it cannot be determined."""
        if not self._folders_loaded:
            self._folders_loaded = True
            try:
                self._folders = {str(r["ObjectId"]).upper(): str(r.get("ObjectPath") or "").strip()[:MAX_FOLDER]
                                 for r in self._query(FOLDER_SQL) if r.get("ObjectId") is not None}
            except Exception as exc:  # folder lookup is best-effort
                self.errors["folder"] = str(exc)
        if self._folders is None or object_type == "Deployment":
            return None
        path = self._folders.get(str(object_id).upper())
        if path:
            return path
        return ROOT_FOLDER if object_type in ROOT_FOLDER_TYPES else None

    def _comment_lookup(self, group: str, sql: str) -> dict[str, list[str]] | None:
        """ObjectId (upper case) -> comments, or None if the lookup failed."""
        if group not in self._comments:
            try:
                found: dict[str, list[str]] = {}
                for r in self._query(sql):
                    if r.get("ObjectId") is not None and isinstance(r.get("Comment"), str):
                        found.setdefault(str(r["ObjectId"]).upper(), []).append(r["Comment"])
                self._comments[group] = found
            except Exception as exc:  # protection lookup is best-effort
                self.errors[group] = str(exc)
                self._comments[group] = None
        return self._comments[group]

    def protection(self, object_type: str, object_id: str,
                   details: dict[str, Any] | None = None) -> tuple[bool | None, str | None]:
        """(is_protected, note). is_protected is None when it cannot be determined."""
        note = protection_note(*((details or {}).get(c) for c in COMMENT_COLUMNS))
        if note:
            return True, note
        entry = PROTECTION_SQL.get(object_type)
        if entry is None:
            return None, None
        comments = self._comment_lookup(*entry)
        if comments is None:
            return None, None
        note = protection_note(*comments.get(object_id.upper(), ()))
        return bool(note), note

    def protect(self, obj: MappedObject) -> None:
        obj.is_protected, obj.protection_note = self.protection(obj.object_type, obj.object_id, obj.details)

    def _lookup(self, group: str, sql: str) -> dict[str, dict[str, Any]]:
        if group not in self._cache:
            try:
                self._cache[group] = {str(r["ObjectId"]): r for r in self._query(sql) if r.get("ObjectId") is not None}
            except Exception as exc:  # enrichment is best-effort
                self.errors[group] = str(exc)
                self._cache[group] = {}
        return self._cache[group]

    def enrich(self, obj: MappedObject) -> None:
        obj.folder_path = self.folder_path(obj.object_type, obj.object_id) or obj.folder_path
        if obj.object_type in PACKAGE_TYPES:
            info = self._lookup("package", PACKAGE_ENRICH_SQL).get(obj.object_id)
        elif obj.object_type == "Application":
            info = self._lookup("application", APPLICATION_ENRICH_SQL).get(obj.object_id)
        elif obj.object_type == "Deployment":
            info = self._lookup("deployment", DEPLOYMENT_ENRICH_SQL).get(obj.object_id)
        else:
            info = None
        if not info:
            return
        if not obj.content_source and info.get("ContentSource"):
            obj.content_source = str(info["ContentSource"]).strip()[:1000] or None
        if obj.size_bytes is None and info.get("SizeKB") is not None:
            obj.size_bytes = kb_to_bytes(info["SizeKB"])
        if info.get("SiteCode") and (obj.object_type == "Deployment" or obj.object_type in PACKAGE_TYPES):
            obj.site_code = str(info["SiteCode"]).strip()[:3].upper() or obj.site_code


# ---------------------------------------------------------------------------
# Existence (reconciliation)
# ---------------------------------------------------------------------------
_CI_EXISTS = "SELECT DISTINCT ModelName AS ObjectId FROM v_ConfigurationItems WHERE IsTombstoned = 0"
EXISTENCE_SQL: dict[str, str] = {
    "Application": _CI_EXISTS,
    "ConfigurationItem": _CI_EXISTS,
    "ConfigurationBaseline": _CI_EXISTS,
    "SoftwareUpdateGroup": "SELECT CAST(CI_ID AS nvarchar(20)) AS ObjectId FROM v_AuthListInfo WHERE IsTombstoned = 0",
    "Collection": "SELECT SiteID AS ObjectId FROM v_Collections",
    "Deployment": ("SELECT CAST(AssignmentID AS nvarchar(20)) AS ObjectId FROM v_CIAssignment "
                   "UNION SELECT AdvertisementID FROM v_Advertisement"),
    **{t: ("SELECT PackageID AS ObjectId FROM v_Package "
           "UNION SELECT PackageID FROM v_PackageStatusRootSummarizer") for t in PACKAGE_TYPES},
}


# ---------------------------------------------------------------------------
# Archive metadata snapshot sections: (section name, SQL with one ? parameter)
# The first section is the primary record; if it returns no rows the object
# is considered absent from ConfigMgr.
# ---------------------------------------------------------------------------
def _package_sections(primary_sql: str) -> list[tuple[str, str]]:
    return [
        ("object", primary_sql),
        ("package", "SELECT * FROM v_Package WHERE PackageID = ?"),
        ("programs", "SELECT * FROM v_Program WHERE PackageID = ?"),
        ("contentStatus", "SELECT * FROM v_PackageStatusRootSummarizer WHERE PackageID = ?"),
        ("referencedByTaskSequences", "SELECT * FROM v_TaskSequenceReferencesInfo WHERE ReferencePackageID = ?"),
        ("deployments", "SELECT * FROM fn_DeploymentSummary(1033) WHERE PackageID = ?"),
    ]


_CI_SECTIONS = [
    ("object", "SELECT * FROM v_ConfigurationItems WHERE ModelName = ? AND IsLatest = 1"),
    ("localizedProperties",
     "SELECT p.* FROM v_LocalizedCIProperties p JOIN v_ConfigurationItems ci ON ci.CI_ID = p.CI_ID "
     "WHERE ci.ModelName = ? AND ci.IsLatest = 1"),
    ("deployments", "SELECT * FROM fn_DeploymentSummary(1033) WHERE ModelName = ?"),
]

ARCHIVE_SECTIONS: dict[str, list[tuple[str, str]]] = {
    "Application": [
        ("object", "SELECT * FROM fn_ListLatestApplicationCIs(1033) WHERE ModelName = ?"),
        ("deploymentTypes", "SELECT * FROM fn_ListDeploymentTypeCIs(1033) WHERE AppModelName = ? AND IsLatest = 1"),
        ("content",
         "SELECT c.*, dt.CI_ID AS DeploymentTypeCI_ID FROM fn_ListDeploymentTypeCIs(1033) dt "
         "JOIN v_CIToContent cc ON cc.CI_ID = dt.CI_ID JOIN v_ContentInfo c ON c.Content_ID = cc.ContentID "
         "WHERE dt.AppModelName = ? AND dt.IsLatest = 1"),
        ("contentLocations",
         "SELECT dt.CI_ID AS DeploymentTypeCI_ID, dt.DisplayName AS DeploymentTypeName, loc.n.value('.', 'nvarchar(1000)') AS Location "
         "FROM fn_ListDeploymentTypeCIs(1033) dt JOIN v_ConfigurationItems ci ON ci.CI_ID = dt.CI_ID "
         "CROSS APPLY ci.SDMPackageDigest.nodes('//*:Content/*:Location') AS loc(n) "
         "WHERE dt.AppModelName = ? AND dt.IsLatest = 1"),
        ("deployments", "SELECT * FROM fn_DeploymentSummary(1033) WHERE ModelName = ?"),
    ],
    "Package": _package_sections("SELECT * FROM v_Package WHERE PackageID = ?"),
    "DriverPackage": _package_sections("SELECT * FROM v_DriverPackage WHERE PackageID = ?"),
    "BootImage": _package_sections("SELECT * FROM v_BootImagePackage WHERE PackageID = ?"),
    "OSImage": _package_sections("SELECT * FROM v_ImagePackage WHERE PackageID = ?"),
    "OSUpgradePackage": _package_sections("SELECT * FROM vSMS_OSInstallPackage WHERE PkgID = ?"),
    "UpdatePackage": _package_sections("SELECT * FROM vSMS_SoftwareUpdatesPackage_List WHERE PkgID = ?"),
    "TaskSequence": _package_sections("SELECT * FROM vSMS_TaskSequencePackageEx WHERE PkgID = ?") + [
        ("references", "SELECT * FROM v_TaskSequenceReferencesInfo WHERE PackageID = ?"),
        ("referencedPackages",
         "SELECT DISTINCT p.PackageID, p.Name, p.PkgSourcePath "
         "FROM v_TaskSequenceReferencesInfo r JOIN v_Package p ON p.PackageID = r.ReferencePackageID "
         "WHERE r.PackageID = ?"),
        ("applicationReferences", "SELECT * FROM v_TaskSequenceAppReferencesInfo WHERE PackageID = ?"),
        ("bootImage",
         "SELECT b.PackageID, b.Name, b.PkgSourcePath FROM v_TaskSequencePackage ts "
         "JOIN v_BootImagePackage b ON b.PackageID = ts.BootImageID WHERE ts.PackageID = ?"),
        ("deploymentTargets",
         "SELECT a.AdvertisementID, a.AdvertisementName, a.CollectionID, c.CollectionName "
         "FROM v_Advertisement a LEFT JOIN v_Collections c ON c.SiteID = a.CollectionID "
         "WHERE a.PackageID = ?"),
    ],
    # In v_Collections, CollectionID is an internal integer; SiteID is the collection ID (e.g. CAS00046)
    # that every other view, and the ConfigMgr cmdlets, use as CollectionID.
    "Collection": [
        ("object", "SELECT * FROM v_Collections WHERE SiteID = ?"),
        ("queryRules", "SELECT * FROM v_CollectionRuleQuery WHERE CollectionID = ?"),
        ("directRules", "SELECT * FROM v_CollectionRuleDirect WHERE CollectionID = ?"),
        ("members", "SELECT ResourceID FROM v_FullCollectionMembership WHERE CollectionID = ?"),
        ("limitedCollections", "SELECT SiteID AS CollectionID, CollectionName FROM v_Collections WHERE LimitToCollectionID = ?"),
        ("collectionDependencies",
         "SELECT d.SourceCollectionID, d.DependentCollectionID, d.RelationshipType "
         "FROM vSMS_CollectionDependencies d CROSS JOIN (SELECT CAST(? AS nvarchar(8)) AS CollectionID) target "
         "WHERE target.CollectionID IN (d.SourceCollectionID, d.DependentCollectionID)"),
        ("deployments", "SELECT * FROM fn_DeploymentSummary(1033) WHERE CollectionID = ?"),
        ("settings", "SELECT * FROM v_CollectionSettings WHERE CollectionID = ?"),
        ("maintenanceWindows", "SELECT * FROM v_ServiceWindow WHERE CollectionID = ?"),
    ],
    "ConfigurationItem": _CI_SECTIONS,
    "ConfigurationBaseline": _CI_SECTIONS,
    "SoftwareUpdateGroup": [
        ("object", "SELECT * FROM v_AuthListInfo WHERE CI_ID = TRY_CAST(? AS int)"),
        ("updates",
         "SELECT u.CI_ID, u.ArticleID, u.BulletinID, u.Title, u.IsExpired, u.IsSuperseded, u.DatePosted "
         "FROM v_CIRelation r JOIN v_UpdateInfo u ON u.CI_ID = r.ToCIID "
         "WHERE r.FromCIID = TRY_CAST(? AS int) AND r.RelationType = 1"),
        ("deployments", "SELECT * FROM fn_DeploymentSummary(1033) WHERE CI_ID = TRY_CAST(? AS int)"),
    ],
}

DEPLOYMENT_SECTIONS_CI = [
    ("object", "SELECT * FROM v_CIAssignment WHERE AssignmentID = TRY_CAST(? AS int)"),
    ("summary", "SELECT * FROM fn_DeploymentSummary(1033) WHERE AssignmentID = TRY_CAST(? AS int)"),
]
DEPLOYMENT_SECTIONS_ADVERT = [
    ("object", "SELECT * FROM v_Advertisement WHERE AdvertisementID = ?"),
    ("summary", "SELECT * FROM fn_DeploymentSummary(1033) WHERE DeploymentID = ?"),
]


def archive_sections(object_type: str, object_id: str) -> list[tuple[str, str]]:
    if object_type == "Deployment":
        return DEPLOYMENT_SECTIONS_CI if object_id.isdigit() else DEPLOYMENT_SECTIONS_ADVERT
    return ARCHIVE_SECTIONS[object_type]
