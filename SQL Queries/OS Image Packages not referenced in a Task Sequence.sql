-- OS Image Packages not referenced in a Task Sequence

Select Name, PackageID, PkgSourcePath 
from v_ImagePackage ip
-- NOT EXISTS (not NOT IN) so a NULL reference ID can't hide every result.
where not exists (
	Select 1
	from dbo.v_TaskSequenceReferencesInfo tsr
	where tsr.ReferencePackageID = ip.PackageID
	and tsr.ReferencePackageType = 257
)
Order by Name