"""Lifecycle stage model (mirrors hk.StageTransition; the database is authoritative)."""
from __future__ import annotations

STAGES = ("Discovered", "UnderReview", "Archived", "Deleted", "Excluded")
SOURCES = ("Discovery", "Review", "Archive", "Deletion", "Manual")

ALLOWED_TRANSITIONS: frozenset[tuple[str, str]] = frozenset({
    ("Discovered", "UnderReview"),
    ("UnderReview", "Archived"),
    ("Archived", "Deleted"),
    ("Discovered", "Excluded"),
    ("UnderReview", "Excluded"),
    ("Archived", "Excluded"),
    ("Excluded", "Discovered"),
})

INVALID_TRANSITION_ERROR = 50001


class InvalidTransitionError(ValueError):
    pass


def is_allowed(from_stage: str | None, to_stage: str) -> bool:
    return (from_stage, to_stage) in ALLOWED_TRANSITIONS


def validate_transition(from_stage: str | None, to_stage: str) -> None:
    if to_stage not in STAGES:
        raise InvalidTransitionError(f"Unknown stage '{to_stage}'.")
    if not is_allowed(from_stage, to_stage):
        raise InvalidTransitionError(f"Invalid transition {from_stage} -> {to_stage}.")


def should_reconcile_as_deleted(stage: str, exists_in_source: bool) -> bool:
    """Only Archived objects that vanished from ConfigMgr become Deleted.

    Discovered/UnderReview objects that disappear are left untouched (stale LastSeenUtc).
    """
    return stage == "Archived" and not exists_in_source
