"""Rule registry: how each "SQL Queries\\*.sql" rule maps to hk.ManagedObject.

Rules whose raw SQL already exposes an object identifier are mapped directly from
the raw result set. Rules whose raw SQL does not expose an identifier get a
*wrapper* query: the same FROM/WHERE logic as the raw file, with identifier
columns added. The raw file is always executed first (it is the authority for
whether the rule succeeded and for the raw row count); the wrapper only supplies
identifiers. The files in "SQL Queries\\" are never modified.
"""
from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class RuleSpec:
    object_type: str
    id_col: str
    name_col: str | None = None
    name_template: str | None = None   # str.format(**row) – used instead of name_col
    source_col: str | None = None
    site_col: str | None = None
    wrapper_sql: str | None = None
    # Keep only objects whose name matches an EPP record with EPP Status 'Retired' (collector/epp.py).
    epp_retired: bool = False


_APP_COLS = "ModelName AS ObjectId, DisplayName AS ObjectName, SourceSite AS SiteCode, CI_ID"
_DEPLOY_NAME = "{SoftwareName} -> {CollectionName}"

RULES: dict[str, RuleSpec] = {
    "Active Applications not deployed or referenced in a Task Sequence": RuleSpec(
        "Application", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql=f"""
SELECT {_APP_COLS}, SoftwareVersion, IsEnabled, NumberOfDeploymentTypes, NumberOfDependedDTs,
       NumberOfDevicesWithApp, NumberOfUsersWithApp, DateCreated, DateLastModified, LastModifiedBy, CreatedBy
FROM dbo.fn_ListLatestApplicationCIs(1033)
WHERE IsDeployed = 0 AND IsExpired = 0 AND NumberOfDependentTS = 0"""),

    "Application deployments with 0 deployment results or targeted at 0 resources": RuleSpec(
        "Deployment", "AssignmentID", name_template=_DEPLOY_NAME),

    "Applications Retired in EPP": RuleSpec(
        "Application", "ObjectId", "ObjectName", site_col="SiteCode", epp_retired=True),

    "Boot images not referenced by a Task Sequence": RuleSpec(
        "BootImage", "PackageID", "Name", source_col="PkgSourcePath"),

    "Collections with 0 members": RuleSpec(
        "Collection", "ObjectId", "ObjectName",
        wrapper_sql="""
SELECT SiteID AS ObjectId, CollectionName AS ObjectName, CollectionComment, LastChangeTime,
       LastRefreshRequest, LastRefreshTime, LastIncrementalRefreshTime, LastMemberChangeTime,
       LimitToCollectionName, CollectionVariablesCount, RefreshType, IncludeExcludeCollectionsCount, ObjectPath
FROM dbo.v_Collections
WHERE MemberCount = 0"""),

    "Compliance Baseline deployments with 0 deployment results or targeted to 0 resources": RuleSpec(
        "Deployment", "AssignmentID", name_template=_DEPLOY_NAME),

    "Compliance Items not used in a Compliance Baseline": RuleSpec(
        "ConfigurationItem", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql="""
SELECT ModelName AS ObjectId, DisplayName AS ObjectName, SourceSite AS SiteCode, CI_ID, CIType_ID,
       Description, IsChild, IsSuperseded, CreatedBy, LastModifiedBy
FROM fn_ListDCMCIsLatest_List(1033)
WHERE (((CIType_ID = 3 OR (CIType_ID = 4 AND IsUserDefined = 1)) OR CIType_ID = 5) OR CIType_ID = 7)
  AND IsLatest = 1
  AND InUse = 0"""),

    "Deployed Applications with no Last Enforcement Message in the last 180 days": RuleSpec(
        "Application", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql="""
SELECT apps.ModelName AS ObjectId, apps.DisplayName AS ObjectName, apps.SourceSite AS SiteCode,
       apps.CI_ID, ci.LastEnforcementMessageTime, dep.FirstDeployedTime
FROM dbo.fn_ListLatestApplicationCIs(1033) apps
LEFT JOIN (
    SELECT CI_ID, MAX(LastEnforcementMessageTime) AS LastEnforcementMessageTime
    FROM v_CICurrentComplianceStatus
    GROUP BY CI_ID
) AS ci ON apps.CI_ID = ci.CI_ID
LEFT JOIN (
    SELECT atc.CI_ID, MIN(a.CreationTime) AS FirstDeployedTime
    FROM v_CIAssignmentToCI atc
    JOIN v_CIAssignment a ON a.AssignmentID = atc.AssignmentID
    GROUP BY atc.CI_ID
) AS dep ON apps.CI_ID = dep.CI_ID
WHERE apps.IsDeployed = 1
  AND (DATEDIFF(day, ci.LastEnforcementMessageTime, GETDATE()) > 180
       OR (ci.LastEnforcementMessageTime IS NULL AND DATEDIFF(day, dep.FirstDeployedTime, GETDATE()) > 180))"""),

    "Disabled Compliance Baselines": RuleSpec(
        "ConfigurationBaseline", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql="""
SELECT ci.ModelName AS ObjectId, cip.DisplayName AS ObjectName, ci.SourceSite AS SiteCode, ci.CI_ID
FROM dbo.v_ConfigurationItems ci
LEFT JOIN v_LocalizedCIProperties cip ON ci.CI_ID = cip.CI_ID AND cip.LocaleID = 1033
WHERE CIType_ID = 2
  AND IsLatest = 1
  AND ci.IsEnabled = 0"""),

    "Disabled Task Sequences": RuleSpec(
        "TaskSequence", "ObjectId", "ObjectName", source_col="ContentSource", site_col="SiteCode",
        wrapper_sql="""
SELECT PkgID AS ObjectId, Name AS ObjectName, Source AS ContentSource, SourceSite AS SiteCode,
       Description, ObjectPath
FROM vSMS_TaskSequencePackageEx
WHERE TsEnabled = 0"""),

    "Driver Packages not referenced in a Task Sequence": RuleSpec(
        "DriverPackage", "PackageID", "Name", source_col="PkgSourcePath"),

    "Enabled Compliance Baselines not deployed": RuleSpec(
        "ConfigurationBaseline", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql="""
SELECT ci.ModelName AS ObjectId, cip.DisplayName AS ObjectName, ci.SourceSite AS SiteCode, ci.CI_ID, ci.IsEnabled
FROM dbo.v_ConfigurationItems ci
LEFT JOIN v_LocalizedCIProperties cip ON ci.CI_ID = cip.CI_ID AND cip.LocaleID = 1033
WHERE CIType_ID = 2
  AND IsLatest = 1
  AND IsDeployed = 0
  AND ci.IsEnabled = 1"""),

    "OS Image Packages not referenced in a Task Sequence": RuleSpec(
        "OSImage", "PackageID", "Name", source_col="PkgSourcePath"),

    "OS Upgrade Packages not referenced in a Task Sequence": RuleSpec(
        "OSUpgradePackage", "PkgID", "Name", source_col="Source"),

    "Retired Applications": RuleSpec(
        "Application", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql=f"""
SELECT {_APP_COLS}, SoftwareVersion, DateLastModified, LastModifiedBy
FROM dbo.fn_ListLatestApplicationCIs(1033)
WHERE IsExpired = 1"""),

    "Software Update Deployment Packages not referenced by an Automatic Deployment Rule": RuleSpec(
        "UpdatePackage", "PkgID", "Name", source_col="Source"),

    "Software Update Groups not deployed": RuleSpec(
        "SoftwareUpdateGroup", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql="""
SELECT CI_ID AS ObjectId, Title AS ObjectName, SourceSite AS SiteCode, CI_UniqueID, DateLastModified
FROM dbo.v_AuthListInfo
WHERE IsDeployed = 0"""),

    "Standard Package deployments with 0 deployment results or targeted to 0 resources": RuleSpec(
        "Deployment", "DeploymentID", name_template=_DEPLOY_NAME),

    "Standard Packages not deployed or referenced in a Task Sequence": RuleSpec(
        "Package", "PackageID", "Name", source_col="PkgSourcePath"),

    "Standard Packages Retired in EPP": RuleSpec(
        "Package", "PackageID", "Name", source_col="PkgSourcePath", site_col="SourceSite", epp_retired=True),

    "Superseded Applications": RuleSpec(
        "Application", "ObjectId", "ObjectName", site_col="SiteCode",
        wrapper_sql=f"""
SELECT {_APP_COLS}, SoftwareVersion, DateLastModified, LastModifiedBy
FROM dbo.fn_ListLatestApplicationCIs(1033)
WHERE IsSuperseded = 1"""),

    "Task Sequence deployments with 0 deployment results or targeted to 0 resources": RuleSpec(
        "Deployment", "DeploymentID", name_template=_DEPLOY_NAME),

    "Task Sequence deployments with no execution history in the last 180 days": RuleSpec(
        "Deployment", "ObjectId", name_template=_DEPLOY_NAME,
        wrapper_sql="""
SELECT summ.OfferID AS ObjectId, summ.SoftwareName, summ.CollectionName,
       ts.MaxExecutionTime AS LastExecutionTime,
       DATEDIFF(day, ts.MaxExecutionTime, GETDATE()) AS DaysSinceLastExecution
FROM vDeploymentSummary summ
INNER JOIN (
    SELECT MAX(ExecutionTime) AS MaxExecutionTime, AdvertisementID
    FROM v_TaskExecutionStatus tes
    WHERE AdvertisementID IN (
        SELECT OfferID
        FROM vDeploymentSummary summ
        WHERE summ.FeatureType = 7
          AND (NumberSuccess > 0 OR NumberInProgress > 0 OR NumberUnknown > 0 OR NumberErrors > 0 OR NumberOther > 0)
    )
    GROUP BY tes.AdvertisementID
) AS ts ON ts.AdvertisementID = summ.OfferID
WHERE summ.FeatureType = 7
  AND ts.MaxExecutionTime IS NOT NULL
  AND DATEDIFF(day, ts.MaxExecutionTime, GETDATE()) > 180"""),

    "Task Sequences not deployed": RuleSpec(
        "TaskSequence", "ObjectId", "ObjectName", source_col="ContentSource", site_col="SiteCode",
        wrapper_sql="""
SELECT tsp.PackageID AS ObjectId, tsp.Name AS ObjectName, tsp.PkgSourcePath AS ContentSource,
       tsp.SourceSite AS SiteCode, tsp.Description
FROM dbo.v_TaskSequencePackage tsp
WHERE NOT EXISTS (
    SELECT 1
    FROM vDeploymentSummary ds
    WHERE ds.FeatureType = 7
      AND ds.PackageID = tsp.PackageID
)"""),
}


def get_spec(rule_name: str) -> RuleSpec | None:
    return RULES.get(rule_name)
