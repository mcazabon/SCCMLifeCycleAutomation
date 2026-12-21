/*
    050_seed_rules.sql
    Seeds hk.RuleDefinition from every discovery rule in "SQL Queries\".
    RuleName = file name without extension. Idempotent: ObjectType/Category/
    SqlFileName/Description are refreshed; IsEnabled is preserved on re-run.

    Categories:
      Unreferenced          not deployed and/or not referenced by a task sequence/baseline/ADR
      NotDeployed           enabled object with no deployment
      Disabled              object disabled in ConfigMgr
      Retired / Superseded  application lifecycle state in ConfigMgr, or EPP Status Retired
      Empty                 collection with zero members
      IneffectiveDeployment deployment with 0 results or 0 targeted resources
      StaleActivity         deployment/application with no activity in 180 days
*/
SET NOCOUNT ON;
USE [ConfigMgrHousekeeping];
GO

MERGE hk.RuleDefinition AS t
USING (VALUES
 (N'Active Applications not deployed or referenced in a Task Sequence', N'Application', N'Unreferenced',
  N'Active (not retired) applications that are not deployed and not referenced by any task sequence.'),
 (N'Application deployments with 0 deployment results or targeted at 0 resources', N'Deployment', N'IneffectiveDeployment',
  N'Application deployments (FeatureType 1) with no deployment results or targeting 0 resources.'),
 (N'Boot images not referenced by a Task Sequence', N'BootImage', N'Unreferenced',
  N'Boot image packages not referenced by any task sequence.'),
 (N'Collections with 0 members', N'Collection', N'Empty',
  N'Collections whose member count is 0.'),
 (N'Compliance Baseline deployments with 0 deployment results or targeted to 0 resources', N'Deployment', N'IneffectiveDeployment',
  N'Compliance baseline deployments (FeatureType 6) with no deployment results or targeting 0 resources.'),
 (N'Compliance Items not used in a Compliance Baseline', N'ConfigurationItem', N'Unreferenced',
  N'Latest-revision configuration items not used by any compliance baseline.'),
 (N'Deployed Applications with no Last Enforcement Message in the last 180 days', N'Application', N'StaleActivity',
  N'Deployed applications whose last enforcement message is older than 180 days.'),
 (N'Disabled Compliance Baselines', N'ConfigurationBaseline', N'Disabled',
  N'Compliance baselines that are disabled.'),
 (N'Disabled Task Sequences', N'TaskSequence', N'Disabled',
  N'Task sequences that are disabled.'),
 (N'Driver Packages not referenced in a Task Sequence', N'DriverPackage', N'Unreferenced',
  N'Driver packages not referenced by any task sequence.'),
 (N'Enabled Compliance Baselines not deployed', N'ConfigurationBaseline', N'NotDeployed',
  N'Enabled compliance baselines that are not deployed.'),
 (N'OS Image Packages not referenced in a Task Sequence', N'OSImage', N'Unreferenced',
  N'Operating system image packages not referenced by any task sequence.'),
 (N'OS Upgrade Packages not referenced in a Task Sequence', N'OSUpgradePackage', N'Unreferenced',
  N'Operating system upgrade packages not referenced by any task sequence.'),
 (N'Retired Applications', N'Application', N'Retired',
  N'Applications marked as retired (expired) in ConfigMgr.'),
 (N'Applications Retired in EPP', N'Application', N'Retired',
  N'Applications whose EPP record (dbo.spdw_vwSFSoftwarePackages) has EPP Status Retired. Re-checked against EPP before deletion.'),
 (N'Standard Packages Retired in EPP', N'Package', N'Retired',
  N'Standard packages (PackageType 0) whose EPP record (dbo.spdw_vwSFSoftwarePackages) has EPP Status Retired. Re-checked against EPP before deletion.'),
 (N'Software Update Deployment Packages not referenced by an Automatic Deployment Rule', N'UpdatePackage', N'Unreferenced',
  N'Software update deployment packages not referenced by an ADR. Not being referenced by an ADR does not mean they are unused by individual software update deployments.'),
 (N'Software Update Groups not deployed', N'SoftwareUpdateGroup', N'NotDeployed',
  N'Software update groups that are not deployed.'),
 (N'Standard Package deployments with 0 deployment results or targeted to 0 resources', N'Deployment', N'IneffectiveDeployment',
  N'Standard package deployments (FeatureType 2) with no deployment results or targeting 0 resources.'),
 (N'Standard Packages not deployed or referenced in a Task Sequence', N'Package', N'Unreferenced',
  N'Standard packages (PackageType 0) that are not deployed and not referenced by any task sequence.'),
 (N'Superseded Applications', N'Application', N'Superseded',
  N'Applications that are superseded by another application.'),
 (N'Task Sequence deployments with 0 deployment results or targeted to 0 resources', N'Deployment', N'IneffectiveDeployment',
  N'Task sequence deployments (FeatureType 7) with no deployment results or targeting 0 resources.'),
 (N'Task Sequence deployments with no execution history in the last 180 days', N'Deployment', N'StaleActivity',
  N'Task sequence deployments whose most recent execution is older than 180 days.'),
 (N'Task Sequences not deployed', N'TaskSequence', N'NotDeployed',
  N'Task sequences that have no deployment.')
) AS s (RuleName, ObjectType, Category, Description)
ON t.RuleName = s.RuleName
WHEN MATCHED THEN UPDATE SET
    t.ObjectType  = s.ObjectType,
    t.Category    = s.Category,
    t.SqlFileName = s.RuleName + N'.sql',
    t.Description = s.Description
WHEN NOT MATCHED BY TARGET THEN
    INSERT (RuleName, ObjectType, Category, SqlFileName, Description, IsEnabled)
    VALUES (s.RuleName, s.ObjectType, s.Category, s.RuleName + N'.sql', s.Description, 1);
GO

DECLARE @n int = (SELECT COUNT(*) FROM hk.RuleDefinition);
PRINT CONCAT('hk.RuleDefinition rows: ', @n);
GO
