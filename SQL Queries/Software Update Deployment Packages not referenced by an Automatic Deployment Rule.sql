-- Software Update Deployment Packages not referenced by an Automatic Deployment Rule
-- Note: not being referenced by an ADR does not mean they are not used for individual Software Update deployments

select sup.Name,sup.PkgID,sup.Source
from vSMS_SoftwareUpdatesPackage_List sup
where not exists (
	Select 1
	from vSMS_AutoDeployments adr
	Where adr.ContentTemplate.value('(/ContentActionXML/PackageID)[1]','nvarchar(MAX)') = sup.PkgID
)