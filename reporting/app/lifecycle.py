"""Lifecycle model: stages, allowed site actions and deletion-script guidance.

The site may only move objects through the review/archive/exclude steps.
``Deleted`` is set only by the collector: by ``collector delete`` after it removes a
due archived object from ConfigMgr, or by reconciliation after the PowerShell
deletion scripts have removed an object.
"""
from __future__ import annotations

from dataclasses import dataclass

DISCOVERED = "Discovered"
UNDER_REVIEW = "UnderReview"
ARCHIVED = "Archived"
DELETED = "Deleted"
EXCLUDED = "Excluded"

PIPELINE = (DISCOVERED, UNDER_REVIEW, ARCHIVED, DELETED)
STAGES = PIPELINE + (EXCLUDED,)

STAGE_LABELS = {
    DISCOVERED: "Discovered",
    UNDER_REVIEW: "Under review",
    ARCHIVED: "Archived",
    DELETED: "Deleted",
    EXCLUDED: "Excluded",
}

# Not a lifecycle stage: a status reported for objects whose ConfigMgr comment/description
# contains SkipAutomationRemoval (captured by the collector).
PROTECTED = "Protected"
PROTECTION_MARKER = "SkipAutomationRemoval"


@dataclass(frozen=True)
class Action:
    name: str
    label: str
    to_stage: str
    source: str
    style: str
    description: str


REVIEW = Action("review", "Start review", UNDER_REVIEW, "Review", "primary",
                "Flag this object for owner review.")
ARCHIVE = Action("archive", "Archive", ARCHIVED, "Archive", "warning",
                 "Snapshot the object row and queue it for deletion by an administrator.")
EXCLUDE = Action("exclude", "Exclude", EXCLUDED, "Manual", "secondary",
                 "Keep this object; it will no longer be proposed for cleanup.")
RESTORE = Action("restore", "Return to Discovered", DISCOVERED, "Manual", "secondary",
                 "Remove the exclusion so discovery rules can propose it again.")

ACTIONS = {a.name: a for a in (REVIEW, ARCHIVE, EXCLUDE, RESTORE)}
BLOCKED_WHEN_PROTECTED = frozenset((REVIEW.name, ARCHIVE.name))

# Transitions the site is allowed to request, keyed by current stage.
# There is intentionally no path to DELETED.
ALLOWED_ACTIONS: dict[str, tuple[Action, ...]] = {
    DISCOVERED: (REVIEW, EXCLUDE),
    UNDER_REVIEW: (ARCHIVE, EXCLUDE),
    ARCHIVED: (EXCLUDE,),
    EXCLUDED: (RESTORE,),
    DELETED: (),
}


def allowed_actions(stage: str | None, protected: bool = False) -> tuple[Action, ...]:
    actions = ALLOWED_ACTIONS.get(stage or "", ())
    if protected:
        return tuple(action for action in actions if action.name not in BLOCKED_WHEN_PROTECTED)
    return actions


def resolve_action(stage: str | None, action_name: str | None, protected: bool = False) -> Action | None:
    """Return the action if it is permitted from ``stage``; otherwise None."""
    for action in allowed_actions(stage, protected):
        if action.name == action_name:
            return action
    return None


SCRIPT_FOLDER = "PowerShell Scripts"

# ObjectType (normalised: lower case, no spaces/underscores) -> deletion script.
_DELETION_SCRIPTS = {
    "application": "Delete-CMApplicationsAndContentSource.ps1",
    "package": "Delete-CMPackagesAndContentSource.ps1",
    "standardpackage": "Delete-CMPackagesAndContentSource.ps1",
    "driverpackage": "Delete-CMDriverPackagesAndContentSource.ps1",
    "tasksequence": "Delete-CMTaskSequences.ps1",
    "configurationitem": "Delete-CMComplianceItems.ps1",
    "complianceitem": "Delete-CMComplianceItems.ps1",
    "configurationbaseline": "Delete-CMComplianceBaselines.ps1",
    "compliancebaseline": "Delete-CMComplianceBaselines.ps1",
    "applicationdeployment": "Delete-CMApplicationDeployments.ps1",
    "packagedeployment": "Delete-CMPackageDeployments.ps1",
    "standardpackagedeployment": "Delete-CMPackageDeployments.ps1",
    "tasksequencedeployment": "Delete-CMTaskSequenceDeployments.ps1",
    "configurationbaselinedeployment": "Delete-CMComplianceBaselineDeployments.ps1",
    "compliancebaselinedeployment": "Delete-CMComplianceBaselineDeployments.ps1",
    "baselinedeployment": "Delete-CMComplianceBaselineDeployments.ps1",
}

# Extra CSV columns (alias -> source field) that match what each script reads
# via Import-Csv or its hard-coded name list.
_SCRIPT_CSV_ALIASES = {
    "Delete-CMApplicationsAndContentSource.ps1": (("Name", "ObjectName"),),
    "Delete-CMPackagesAndContentSource.ps1": (("Name", "ObjectName"), ("PackageID", "ObjectId")),
    "Delete-CMDriverPackagesAndContentSource.ps1": (("Name", "ObjectName"), ("PackageID", "ObjectId")),
    "Delete-CMTaskSequences.ps1": (("Name", "ObjectName"), ("PackageID", "ObjectId")),
    "Delete-CMComplianceItems.ps1": (("Name", "ObjectName"),),
    "Delete-CMComplianceBaselines.ps1": (("Name", "ObjectName"),),
    "Delete-CMApplicationDeployments.ps1": (("SoftwareName", "ObjectName"), ("AssignmentID", "ObjectId")),
    "Delete-CMPackageDeployments.ps1": (("SoftwareName", "ObjectName"), ("DeploymentID", "ObjectId")),
    "Delete-CMTaskSequenceDeployments.ps1": (("TaskSequence", "ObjectName"), ("DeploymentID", "ObjectId")),
    "Delete-CMComplianceBaselineDeployments.ps1": (("Baseline", "ObjectName"), ("AssignmentID", "ObjectId")),
}


# The contract uses a single ObjectType 'Deployment'; the kind of deployment is
# inferred from the discovery rule names that found it.
_DEPLOYMENT_KINDS = (
    ("application deployments", "Application", "Delete-CMApplicationDeployments.ps1"),
    ("compliance baseline deployments", "Compliance baseline", "Delete-CMComplianceBaselineDeployments.ps1"),
    ("package deployments", "Package", "Delete-CMPackageDeployments.ps1"),
    ("task sequence deployments", "Task sequence", "Delete-CMTaskSequenceDeployments.ps1"),
)


def _normalise(object_type: str | None) -> str:
    return "".join(ch for ch in (object_type or "").lower() if ch.isalnum())


def _deployment_kind(rule_names: str | None) -> tuple[str, str] | None:
    names = (rule_names or "").lower()
    for needle, kind, script in _DEPLOYMENT_KINDS:
        if needle in names:
            return kind, script
    return None


def deletion_script(object_type: str | None, rule_names: str | None = None) -> str | None:
    """File name of the repo deletion script for an object, if any."""
    script = _DELETION_SCRIPTS.get(_normalise(object_type))
    if script is None and _normalise(object_type) == "deployment":
        kind = _deployment_kind(rule_names)
        script = kind[1] if kind else None
    return script


def deletion_script_path(object_type: str | None, rule_names: str | None = None) -> str | None:
    script = deletion_script(object_type, rule_names)
    return f"{SCRIPT_FOLDER}\\{script}" if script else None


def deletion_group(object_type: str | None, rule_names: str | None = None) -> str:
    """Label used to group archived objects that share one deletion script."""
    label = object_type or "Unknown"
    if _normalise(object_type) == "deployment":
        kind = _deployment_kind(rule_names)
        label = f"Deployment ({kind[0]})" if kind else "Deployment (unknown kind)"
    return label


def script_csv_aliases(script: str | None) -> tuple[tuple[str, str], ...]:
    return _SCRIPT_CSV_ALIASES.get(script, ()) if script else ()
