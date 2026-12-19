-- Enabled Compliance Baselines not deployed
-- Change your LocaleID if needed

Select cip.DisplayName,ci.IsEnabled
from dbo.v_ConfigurationItems ci
-- LocaleID is in the join (not the WHERE) so baselines without a 1033 name are still returned.
left join v_LocalizedCIProperties cip on ci.CI_ID = cip.CI_ID and cip.LocaleID = 1033
where CIType_ID = 2
and IsLatest = 1
and IsDeployed = 0
and ci.IsEnabled = 1
Order By cip.DisplayName