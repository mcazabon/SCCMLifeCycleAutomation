-- Driver Packages not referenced in a Task Sequence

Select Name, PackageID, PkgSourcePath 
from v_DriverPackage dp
-- NOT EXISTS (not NOT IN) so a NULL reference ID can't hide every result.
where not exists (
	Select 1
	from dbo.v_TaskSequenceReferencesInfo tsr
	where tsr.ReferencePackageID = dp.PackageID
	and tsr.ReferencePackageType = 3
)
Order by Name