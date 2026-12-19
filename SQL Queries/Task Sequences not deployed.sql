-- Task Sequences not deployed

-- Matched on PackageID, not name, so renamed or same-named task sequences are judged correctly.
Select tsp.Name,tsp.PackageID,tsp.Description
from dbo.v_TaskSequencePackage tsp
where not exists (
        SELECT 1
        FROM vDeploymentSummary ds
        WHERE ds.FeatureType=7
        and ds.PackageID = tsp.PackageID
)
Order by Name