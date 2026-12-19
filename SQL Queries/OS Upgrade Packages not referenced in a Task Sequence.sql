-- OS Upgrade Packages not referenced in a Task Sequence

Select Name, PkgID, Source 
from vSMS_OSInstallPackage osip
-- NOT EXISTS (not NOT IN) so a NULL reference ID can't hide every result.
where not exists (
	Select 1
	from dbo.v_TaskSequenceReferencesInfo tsr
	where tsr.ReferencePackageID = osip.PkgID
	and tsr.ReferencePackageType = 259
)
Order by Name