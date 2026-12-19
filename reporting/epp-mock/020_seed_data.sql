-- Seeds mock EPP records aligned to the SCANTEST objects in CM_CAS.
-- RESETS all mock data on every run so ItemIds and statuses are deterministic.
USE EPP_Mock;
GO
SET NOCOUNT, XACT_ABORT ON;
BEGIN TRAN;

DELETE epp.CatalogItemLifecycle;
DELETE epp.CatalogItem;
DELETE epp.LifecycleStatusCode;

-- Raw EPP codes. The engine maps these to Active / Retired / Pending Retirement / Unknown via config;
-- LGLHOLD is intentionally left unmapped to exercise the "Unrecognized Status" outcome.
INSERT epp.LifecycleStatusCode (StatusCode, StatusName, Description) VALUES
 ('DEV',     N'In Development',      N'Being packaged or piloted'),
 ('PROD',    N'In Production',       N'Approved and supported'),
 ('RTP',     N'Retirement Pending',  N'Retirement approved; still in use until the retirement date'),
 ('EOL',     N'End of Life',         N'Retired; no longer supported'),
 ('DECOM',   N'Decommissioned',      N'Retired and removed from the service catalogue'),
 ('LGLHOLD', N'Legal Hold',          N'Must be preserved; not part of the standard lifecycle');

DECLARE @Seed TABLE (
    Seq int IDENTITY(1,1), ItemName nvarchar(400), ItemKind char(3) NULL,
    Vendor nvarchar(200), OwnerTeam nvarchar(200), StatusCode varchar(10),
    PriorStatus varchar(10) NULL, Scenario nvarchar(400));

INSERT @Seed (ItemName, ItemKind, Vendor, OwnerTeam, StatusCode, PriorStatus, Scenario) VALUES
-- Applications (CM_CAS fn_ListLatestApplicationCIs)
 (N'SCANTEST - 7-Zip 23.01',                             'APP', N'Igor Pavlov', N'Desktop Engineering', 'PROD', 'DEV',  N'Matched / Active'),
 (N'SCANTEST - 7-Zip 23.01 UAT',                         'APP', N'Igor Pavlov', N'Desktop Engineering', 'EOL',  NULL,   N'Environment suffix must NOT match the 7-Zip app'),
 (N'  scantest - adobe reader dc ',                      'APP', N'Adobe',       N'Desktop Engineering', 'PROD', NULL,   N'Matched only after trim + case-insensitive collation'),
 (N'SCANTEST - EPP - Defender Definition Update',        'APP', N'Microsoft',   N'Security Operations', 'EOL',  'PROD', N'Matched / Retired'),
 (N'SCANTEST - EPP - Endpoint Protection Client 4.10',   'APP', N'Microsoft',   N'Security Operations', 'PROD', NULL,   N'Matched / Active (version must not match 4.8)'),
 (N'SCANTEST - EPP - Endpoint Protection Client 4.8',    'APP', N'Microsoft',   N'Security Operations', 'EOL',  'RTP',  N'Matched / Retired'),
 (N'SCANTEST - Notepad++ 8.6',                           'APP', N'Notepad++',   N'Desktop Engineering', 'RTP',  'PROD', N'Matched / Pending Retirement'),
 (N'SCANTEST - Notepad++ 8.5',                           'APP', N'Notepad++',   N'Desktop Engineering', 'EOL',  NULL,   N'EPP-only record; version must not match 8.6'),
 (N'SCANTEST - Retired - Legacy Reporting Client',       'APP', N'Contoso',     N'Reporting',           'EOL',  'PROD', N'Status Conflict (record 1 of 2)'),
 (N'SCANTEST - Retired - Legacy Reporting Client',       'APP', N'Contoso',     N'Finance Apps',        'PROD', NULL,   N'Status Conflict (record 2 of 2)'),
 (N'SCANTEST - Staging - Active App',                    'APP', N'Contoso',     N'Platform',            'PROD', NULL,   N'Matched / Active'),
 (N'SCANTEST - Staging - Orphaned App A',                'APP', N'Contoso',     N'Platform',            'EOL',  NULL,   N'Ambiguous (record 1 of 2, same status)'),
 (N'SCANTEST - Staging - Orphaned App A',                'APP', N'Contoso',     N'Platform Legacy',     'EOL',  NULL,   N'Ambiguous (record 2 of 2, same status)'),
 (N'SCANTEST - Staging - Orphaned App B',                'APP', N'Contoso',     N'Legal',               'LGLHOLD', 'EOL', N'Unrecognized Status'),
-- Packages (CM_CAS v_Package, PackageType 0)
 (N'SCANTEST - EPP - Endpoint Protection Active',        'PKG', N'Microsoft',   N'Security Operations', 'PROD', NULL,   N'Matched / Active; Win11 TS child + workstation deployment'),
 (N'SCANTEST - EPP - Legacy Package (Cancelled)',        'PKG', N'Microsoft',   N'Security Operations', 'DECOM','EOL',  N'Matched / Retired; shared by two task sequences'),
 (N'SCANTEST - Legacy Tool',                             'PKG', N'Contoso',     N'Desktop Engineering', 'EOL',  'PROD', N'Matched / Retired package'),
 (N'SCANTEST - Legacy Tool',                             'APP', N'Contoso',     N'Desktop Engineering', 'PROD', NULL,   N'Same name, different type: must not be used for the package'),
 (N'SCANTEST - Retired - Old Utility',                   'PKG', N'Contoso',     N'Desktop Engineering', 'EOL',  'RTP',  N'Matched / Retired; deployed to a collection'),
 (N'SCANTEST - Staging - Orphaned Package',              NULL,  N'Contoso',     N'Platform',            'EOL',  NULL,   N'No ItemKind recorded; unique name so type-less match allowed'),
 (N'Configuration Manager Client Package',               'PKG', N'Microsoft',   N'ConfigMgr Platform',  'PROD', NULL,   N'Infrastructure package / Active'),
-- EPP-only noise (no SCCM object)
 (N'SCANTEST - Visio 2016',                              'APP', N'Microsoft',   N'Desktop Engineering', 'EOL',  'PROD', N'EPP-only; never matched'),
 (N'SCANTEST - New Tool (Pilot)',                        'PKG', N'Contoso',     N'Desktop Engineering', 'DEV',  NULL,   N'EPP-only; maps to Unknown');
-- Intentionally absent from EPP (expect Not Found): Configuration Manager Client Piloting Package,
-- ...Piloting Upgrade Package, ...Client Upgrade Package, ...Easy Setup Package,
-- User State Migration Tool for Windows. Task sequences and boot images are SCCM parents, not EPP items.

SET IDENTITY_INSERT epp.CatalogItem ON;
INSERT epp.CatalogItem (ItemId, ItemName, ItemKind, Vendor, OwnerTeam, CreatedOn)
SELECT 999 + Seq, ItemName, ItemKind, Vendor, OwnerTeam, DATEADD(DAY, -400 + Seq, '2026-12-01')
FROM @Seed;
SET IDENTITY_INSERT epp.CatalogItem OFF;

-- Prior (closed) history rows, then the current status rows.
INSERT epp.CatalogItemLifecycle (ItemId, StatusCode, EffectiveFrom, EffectiveTo, ChangedBy, ChangeReason)
SELECT 999 + s.Seq, s.PriorStatus, DATEADD(DAY, -300 + s.Seq, '2026-12-01'), DATEADD(DAY, -90 + s.Seq, '2026-12-01'),
       N'EXAMPLE\epp-admin', N'Seeded history'
FROM @Seed s WHERE s.PriorStatus IS NOT NULL;

INSERT epp.CatalogItemLifecycle (ItemId, StatusCode, EffectiveFrom, EffectiveTo, ChangedBy, ChangeReason)
SELECT 999 + s.Seq, s.StatusCode,
       CASE WHEN s.PriorStatus IS NULL THEN DATEADD(DAY, -300 + s.Seq, '2026-12-01') ELSE DATEADD(DAY, -90 + s.Seq, '2026-12-01') END,
       NULL, N'EXAMPLE\epp-admin', s.Scenario
FROM @Seed s;

COMMIT;
GO
