-- Deployed Applications with no Last Enforcement Message in the last 180 days

-- Includes apps that have never reported, once their first deployment is more than 180 days old.

Select apps.DisplayName,apps.CI_ID,ci.LastEnforcementMessageTime,dep.FirstDeployedTime
from dbo.Fn_Listlatestapplicationcis(1033) apps
left join (
	Select CI_ID,Max(LastEnforcementMessageTime) as 'LastEnforcementMessageTime'
	from v_CICurrentComplianceStatus
	Group by CI_ID
) as ci on apps.CI_ID = ci.CI_ID
left join (
	Select atc.CI_ID,Min(a.CreationTime) as 'FirstDeployedTime'
	from v_CIAssignmentToCI atc
	join v_CIAssignment a on a.AssignmentID = atc.AssignmentID
	Group by atc.CI_ID
) as dep on apps.CI_ID = dep.CI_ID
Where apps.IsDeployed = 1
and (
	DateDiff(day,ci.LastEnforcementMessageTime,GetDate()) > 180
	or (ci.LastEnforcementMessageTime is null and DateDiff(day,dep.FirstDeployedTime,GetDate()) > 180)
)
Order By apps.DisplayName