-- Applications Retired in EPP
-- Candidates only: the collector keeps the applications whose name matches an EPP record
-- (Staging dbo.spdw_vwSFSoftwarePackages, [Package Short Name] then [Package Name]) with
-- [EPP Status] = 'Retired'.

Select ModelName AS ObjectId, DisplayName AS ObjectName, SourceSite AS SiteCode, CI_ID,
       IsDeployed, IsEnabled, IsExpired, IsSuperseded
from dbo.fn_ListLatestApplicationCIs(1033)
Order by DisplayName
