-- Standard Packages Retired in EPP
-- Candidates only: the collector keeps the packages whose name matches an EPP record
-- (Staging dbo.spdw_vwSFSoftwarePackages, [Package Short Name] then [Package Name]) with
-- [EPP Status] = 'Retired'.

Select Name, PackageID, PkgSourcePath, SourceSite
from dbo.v_Package p
where p.PackageType = 0
Order By Name
