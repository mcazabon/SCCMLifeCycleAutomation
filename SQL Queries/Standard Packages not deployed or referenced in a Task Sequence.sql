-- Standard Packages not deployed or referenced in a Task Sequence

Select Name,PackageID,PkgSourcePath
from dbo.v_Package p
-- NOT EXISTS (not NOT IN) so a NULL ID in either subquery can't hide every result.
where not exists (
	Select 1
	from fn_DeploymentSummary(1033) ds
	where ds.PackageID = p.PackageID
	and ds.ObjectTypeID = '201'
	and ds.ProgramName != '*'
)
and not exists (
	Select 1
	from dbo.v_TaskSequenceReferencesInfo tsr
	where tsr.ReferencePackageID = p.PackageID
	and tsr.ReferencePackageType = 0
)
and p.PackageType = 0
Order By Name