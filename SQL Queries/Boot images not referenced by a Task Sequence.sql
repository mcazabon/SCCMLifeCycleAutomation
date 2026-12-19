-- Boot images not referenced by a Task Sequence

Select Name, PackageID, PkgSourcePath 
from v_BootImagePackage bip
-- NOT EXISTS (not NOT IN) so a NULL reference ID can't hide every result.
-- A task sequence's assigned boot image (BootImageID) also counts as a reference.
where not exists (
	Select 1
	from dbo.v_TaskSequenceReferencesInfo tsr
	where tsr.ReferencePackageID = bip.PackageID
	and tsr.ReferencePackageType = 258
)
and not exists (
	Select 1
	from dbo.v_TaskSequencePackage tsp
	where tsp.BootImageID = bip.PackageID
)
Order by Name