"""In-memory repository with sample data.

Used by the unit tests and by ``HK_DEMO=1`` to preview the site without SQL Server.
It mimics the contract views and the validation done by hk.usp_TransitionStage.
"""
from __future__ import annotations

import copy
from datetime import datetime, timedelta, timezone

from . import lifecycle as lc
from .data import OBJECT_SORTS, VIEW_NAMES, ObjectPage, ObjectQuery, TransitionError

# Transitions accepted by the stored procedure (Deleted only via reconciliation).
PROC_TRANSITIONS = {
    lc.DISCOVERED: {lc.UNDER_REVIEW, lc.EXCLUDED},
    lc.UNDER_REVIEW: {lc.ARCHIVED, lc.EXCLUDED},
    lc.ARCHIVED: {lc.DELETED, lc.EXCLUDED},
    lc.EXCLUDED: {lc.DISCOVERED},
    lc.DELETED: set(),
}


def _now():
    return datetime.now(timezone.utc).replace(tzinfo=None, microsecond=0)


def _matches(value, op, wanted) -> bool:
    """Evaluate one ObjectQuery.column_conditions() entry the way SQL Server would (NULL never matches)."""
    if value is None:
        return False
    if op == "like":
        return wanted.casefold() in str(value).casefold()
    if isinstance(value, datetime) and value.tzinfo:
        value = value.astimezone(timezone.utc).replace(tzinfo=None)
    return {"=": value == wanted, ">": value > wanted, "<": value < wanted,
            ">=": value >= wanted, "<=": value <= wanted}[op]


class DemoRepository:
    def __init__(self):
        now = _now()
        self.rules_data = [
            {"RuleId": 1, "RuleName": "Retired Applications", "ObjectType": "Application", "Category": "Applications",
             "IsEnabled": True, "LastRunUtc": now - timedelta(hours=3), "LastRunStatus": "Succeeded"},
            {"RuleId": 2, "RuleName": "Standard Packages not deployed or referenced in a Task Sequence",
             "ObjectType": "Package", "Category": "Packages", "IsEnabled": True,
             "LastRunUtc": now - timedelta(hours=3), "LastRunStatus": "Succeeded"},
            {"RuleId": 3, "RuleName": "Driver Packages not referenced in a Task Sequence", "ObjectType": "DriverPackage",
             "Category": "OSD", "IsEnabled": True, "LastRunUtc": now - timedelta(hours=3), "LastRunStatus": "Failed"},
            {"RuleId": 4, "RuleName": "Collections with 0 members", "ObjectType": "Collection",
             "Category": "Collections", "IsEnabled": False, "LastRunUtc": None, "LastRunStatus": None},
            {"RuleId": 5, "RuleName": "Application deployments with 0 deployment results or targeted at 0 resources",
             "ObjectType": "Deployment", "Category": "IneffectiveDeployment", "IsEnabled": True,
             "LastRunUtc": now - timedelta(hours=3), "LastRunStatus": "Succeeded"},
            {"RuleId": 6, "RuleName": "Task Sequences not deployed", "ObjectType": "TaskSequence",
             "Category": "OSD", "IsEnabled": True, "LastRunUtc": now - timedelta(hours=3),
             "LastRunStatus": "Succeeded"},
        ]
        specs = [
            ("Application", "ScopeId_1/Application_11", "Contoso Viewer 4.1", lc.DISCOVERED, 1, 524_288_000),
            ("Application", "ScopeId_1/Application_12", "Fabrikam Agent 2019", lc.UNDER_REVIEW, 1, 1_073_741_824),
            ("Application", "ScopeId_1/Application_13", "Legacy <Script> Tool", lc.ARCHIVED, 1, 15_000_000),
            ("Package", "CAS00012", "RETIRED_Old Office Package", lc.ARCHIVED, 2, 2_147_483_648),
            ("Package", "CAS00013", "=cmd|' /C calc'!A0", lc.DISCOVERED, 2, 1000),
            ("DriverPackage", "CAS00020", "HP EliteBook 840 G3 Drivers", lc.DELETED, 3, 3_221_225_472),
            ("DriverPackage", "CAS00021", "Dell Latitude E7450 Drivers", lc.EXCLUDED, 3, 2_000_000_000),
            ("Collection", "CAS00100", "Empty Pilot Collection", lc.DISCOVERED, 4, None),
            ("Deployment", "16777220", "Fabrikam Agent 2019 -> All Workstations", lc.ARCHIVED, 5, None),
            ("TaskSequence", "CAS00040", "Windows 10 22H2 In-place Upgrade", lc.DISCOVERED, 6, None),
            ("TaskSequence", "CAS00041", "Windows 11 Bare Metal - Break Glass", lc.DISCOVERED, 6, None),
            ("TaskSequence", "CAS00042", "Windows 7 Capture", lc.DELETED, 6, None),
            ("Collection", "CAS00101", "DR - Recovery Servers", lc.DISCOVERED, 4, None),
            ("Package", "CAS00014", "BIOS Password Utility", lc.DISCOVERED, 2, 5_242_880),
        ]
        # ConfigMgr comment/description captured by the collector (SkipAutomationRemoval bypass).
        protected = {
            "TaskSequence:CAS00041": "SkipAutomationRemoval - break-glass rebuild, owner EUC",
            "Collection:CAS00101": "SkipAutomationRemoval: DR collection, deployments added during incidents",
            "Package:CAS00014": "Used by helpdesk on demand. SkipAutomationRemoval",
        }
        self.objects_data = []
        self.history = []
        for i, (otype, oid, name, stage, rule_id, size) in enumerate(specs, start=1):
            changed = now - (timedelta(days=10 - i) if i < 10 else timedelta(hours=4 + i))
            rule_name = next(r["RuleName"] for r in self.rules_data if r["RuleId"] == rule_id)
            self.objects_data.append({
                "ObjectKey": f"{otype}:{oid}", "ObjectType": otype, "ObjectId": oid, "ObjectName": name, "SiteCode": "CAS",
                "ContentSource": f"\\\\configmgr.example\\Sources$\\{otype}\\{i}" if size else None, "SizeBytes": size,
                "FirstDiscoveredUtc": now - timedelta(days=30), "LastSeenUtc": now - timedelta(hours=3),
                "LifecycleStage": stage, "StageChangedUtc": changed,
                "OpenFindingCount": 0 if stage in (lc.DELETED, lc.EXCLUDED) else 1,
                "RuleNames": rule_name,
                "LastArchivedUtc": changed if stage in (lc.ARCHIVED, lc.DELETED) else None,
                "IsProtected": f"{otype}:{oid}" in protected,
                "ProtectionNote": protected.get(f"{otype}:{oid}"),
                "FolderPath": "/Retired" if stage in (lc.ARCHIVED, lc.DELETED) else
                              "/" if otype == "Collection" else "/Production",
            })
            self.history.append({"ObjectKey": f"{otype}:{oid}", "EventId": i * 10, "EventUtc": now - timedelta(days=30),
                                 "FromStage": None, "ToStage": lc.DISCOVERED, "Actor": "collector",
                                 "Source": "Discovery", "Notes": None})
            if stage != lc.DISCOVERED:
                from_stage, actor, source, notes = {
                    lc.UNDER_REVIEW: (lc.DISCOVERED, "EXAMPLE\\admin", "Review", "Owner review started."),
                    lc.ARCHIVED: (lc.UNDER_REVIEW, "EXAMPLE\\admin", "Archive", "Metadata snapshot captured."),
                    lc.DELETED: (lc.ARCHIVED, "collector-reconciliation", "Deletion",
                                 "No longer present in ConfigMgr; removal confirmed by reconciliation."),
                    lc.EXCLUDED: (lc.DISCOVERED, "EXAMPLE\\admin", "Manual", "Keep for legacy support."),
                }[stage]
                self.history.append({"ObjectKey": f"{otype}:{oid}", "EventId": i * 10 + 1, "EventUtc": changed,
                                     "FromStage": from_stage, "ToStage": stage, "Actor": actor,
                                     "Source": source, "Notes": notes})
        self.runs = [
            {"RunId": 2, "SiteCode": "CAS", "SourceServer": "configmgr-sql.example", "StartedUtc": now - timedelta(hours=3),
             "CompletedUtc": now - timedelta(hours=3) + timedelta(seconds=95), "DurationSeconds": 95,
             "Status": "PartiallySucceeded", "RulesSucceeded": 3, "RulesFailed": 1, "FindingCount": 6,
             "Notes": "Reconciliation: 1 Archived object marked Deleted."},
            {"RunId": 1, "SiteCode": "CAS", "SourceServer": "configmgr-sql.example", "StartedUtc": now - timedelta(days=1),
             "CompletedUtc": now - timedelta(days=1), "DurationSeconds": 80, "Status": "Failed",
             "RulesSucceeded": 0, "RulesFailed": 4, "FindingCount": 0, "Notes": "Login failed"},
        ]
        self.tests = [
            {"ScriptName": "Delete-CMApplicationsAndContentSource.ps1", "Category": "Deletion", "Passed": 12,
             "Failed": 0, "Skipped": 1, "LastExecutedUtc": now - timedelta(hours=5)},
            {"ScriptName": "Delete-CMPackagesAndContentSource.ps1", "Category": "Deletion", "Passed": 8,
             "Failed": 2, "Skipped": 0, "LastExecutedUtc": now - timedelta(hours=5)},
        ]
        self.diagnostics = [
            {"RunId": 2, "RuleId": 3, "RuleName": self.rules_data[2]["RuleName"], "Status": "Failed",
             "CompletedUtc": self.runs[0]["CompletedUtc"], "ErrorMessage": "Query timed out."},
            {"RunId": 2, "RuleId": 2, "RuleName": self.rules_data[1]["RuleName"], "Status": "Succeeded",
             "CompletedUtc": self.runs[0]["CompletedUtc"], "ErrorMessage": "Warnings: 1 row without an identifier skipped."},
        ]
        self.exceptions = [
            {"ArchiveId": 1, "ObjectKey": "Package:CAS00012", "ArchivedUtc": now - timedelta(days=6),
             "ArchivedBy": "EXAMPLE\\admin", "Section": "content",
             "Message": "Content metadata could not be collected."},
        ]
        self.transitions: list[dict] = []
        run2 = self.runs[0]["StartedUtc"]

        def stage_run(run_id, stage, process, started, seconds, status, actor, processed, failed, notes,
                      collection_run=None):
            return {"StageRunId": run_id, "Stage": stage, "ProcessName": process, "CollectionRunId": collection_run,
                    "StartedUtc": started, "CompletedUtc": started + timedelta(seconds=seconds),
                    "DurationSeconds": seconds, "Status": status, "Actor": actor,
                    "ObjectsProcessed": processed, "ObjectsFailed": failed, "Notes": notes}

        self.stage_runs_data = [
            stage_run(6, lc.DELETED, "Deletion reconciliation (collector discover)", run2 + timedelta(seconds=90), 5,
                      "Succeeded", "collector-reconciliation", 1, 0,
                      "Reconciliation: 1 Archived object(s) marked Deleted.", 2),
            stage_run(5, lc.DISCOVERED, "Discovery scan (collector discover)", run2, 88, "PartiallySucceeded",
                      "collector", 6, 0, "Rules ok=3 failed=1; 6 object(s) found, 2 newly discovered.", 2),
            stage_run(4, lc.ARCHIVED, "Metadata archive (collector archive)", now - timedelta(days=2), 4, "Failed",
                      "EXAMPLE\\admin", 0, 1, "Application:ScopeId_X/Application_9: was not found in CM_CAS; "
                      "refusing to archive (use --allow-missing to archive the hk record only)."),
            stage_run(3, lc.UNDER_REVIEW, "Review (collector archive --review-first)", now - timedelta(days=6), 1,
                      "Succeeded", "EXAMPLE\\admin", 1, 0, "Package:CAS00012 moved to review before archiving."),
            stage_run(2, lc.ARCHIVED, "Metadata archive (collector archive)", now - timedelta(days=6), 6,
                      "PartiallySucceeded", "EXAMPLE\\admin", 1, 0,
                      "Package:CAS00012 archived (ArchiveId=1).\ncontent: Content metadata could not be collected."),
            stage_run(1, lc.DISCOVERED, "Discovery scan (collector discover)", self.runs[1]["StartedUtc"], 80,
                      "Failed", "collector", 0, 0, "Cannot connect to ConfigMgr database: Login failed", 1),
        ]

    # -- contract surface --------------------------------------------------
    def health(self):
        return {"database": "ConfigMgrHousekeeping (demo)",
                "views": dict.fromkeys(VIEW_NAMES, True)}

    def lifecycle_summary(self):
        out: dict[tuple, dict] = {}
        for o in self.objects_data:
            k = (o["LifecycleStage"], o["ObjectType"])
            row = out.setdefault(k, {"LifecycleStage": k[0], "ObjectType": k[1], "ObjectCount": 0, "TotalSizeBytes": 0,
                                     "ProtectedCount": 0})
            row["ObjectCount"] += 1
            row["TotalSizeBytes"] += o["SizeBytes"] or 0
            row["ProtectedCount"] += 1 if o["IsProtected"] else 0
        return list(out.values())

    def run_history(self, limit=50):
        return copy.deepcopy(self.runs[: int(limit)])

    def _with_folder(self, rows):
        folders = {o["ObjectKey"]: o.get("FolderPath") for o in self.objects_data}
        return [dict(r, FolderPath=folders.get(r["ObjectKey"])) for r in copy.deepcopy(rows)]

    def stage_activity(self, limit_per_stage):
        counts = dict.fromkeys(lc.STAGES, 0)
        recent = []
        for event in sorted(self.history, key=lambda e: (e["EventUtc"], e["EventId"]), reverse=True):
            stage = event["ToStage"]
            if counts[stage] < limit_per_stage:
                recent.append(event)
                counts[stage] += 1
        return self._with_folder(recent)

    def stage_runs(self, limit_per_stage):
        counts = dict.fromkeys(lc.STAGES, 0)
        recent = []
        for run in sorted(self.stage_runs_data, key=lambda r: (r["StartedUtc"], r["StageRunId"]), reverse=True):
            if counts[run["Stage"]] < limit_per_stage:
                recent.append(run)
                counts[run["Stage"]] += 1
        return copy.deepcopy(recent)

    def scan_diagnostics(self, limit):
        return copy.deepcopy(self.diagnostics[:limit])

    def archive_exceptions(self, limit):
        return self._with_folder(self.exceptions[:limit])

    def timeline(self, days=90):
        counts: dict[tuple, int] = {}
        for h in self.history:
            k = (h["EventUtc"].date(), h["ToStage"])
            counts[k] = counts.get(k, 0) + 1
        return [{"EventDate": d, "ToStage": s, "EventCount": c} for (d, s), c in sorted(counts.items())]

    def script_tests(self):
        return copy.deepcopy(self.tests)

    def rules(self):
        out = []
        for r in self.rules_data:
            row = dict(r)
            row["OpenFindingCount"] = sum(1 for o in self.objects_data
                                          if r["RuleName"] in (o["RuleNames"] or "") and o["OpenFindingCount"])
            out.append(row)
        return out

    def rule(self, rule_id):
        return next((r for r in self.rules() if str(r["RuleId"]) == str(rule_id)), None)

    def _filtered(self, q: ObjectQuery, fixed_stage=None):
        rows = self.objects_data
        stage = fixed_stage or q.stage
        if stage:
            rows = [o for o in rows if o["LifecycleStage"] == stage]
        if q.object_type:
            rows = [o for o in rows if o["ObjectType"] == q.object_type]
        if q.rule:
            rows = [o for o in rows if q.rule in (o["RuleNames"] or "").split(", ")]
        if q.search:
            s = q.search.lower()
            rows = [o for o in rows if any(s in str(o.get(c) or "").lower() for c in ("ObjectName", "ObjectId", "ContentSource"))]
        if q.protected:
            rows = [o for o in rows if o["IsProtected"]]
        conditions, _ = q.column_conditions()
        for column, op, value in conditions:
            rows = [o for o in rows if _matches(o.get(column), op, value)]
        return rows

    def objects(self, q: ObjectQuery, fixed_stage=None):
        rows = self._filtered(q, fixed_stage)
        col = OBJECT_SORTS[q.sort]
        present = [o for o in rows if o.get(col) is not None]
        missing = [o for o in rows if o.get(col) is None]
        present.sort(key=lambda o: o["ObjectKey"])
        present.sort(key=lambda o: o[col], reverse=q.direction == "desc")
        rows = (missing + present) if q.direction == "asc" else (present + missing)
        return ObjectPage(rows=copy.deepcopy(rows[q.offset: q.offset + q.page_size]), total=len(rows), query=q)

    def object_types(self):
        return sorted({o["ObjectType"] for o in self.objects_data})

    def get_object(self, key):
        return copy.deepcopy(next((o for o in self.objects_data if str(o["ObjectKey"]) == str(key)), None))

    def object_history(self, key):
        rows = [h for h in self.history if str(h["ObjectKey"]) == str(key)]
        return sorted(rows, key=lambda h: (h["EventUtc"], h["EventId"]), reverse=True)

    def deletion_runs_since(self, since):
        return sorted(
            (row for row in self.stage_runs_data if row["Stage"] == "Deleted"
             and row["ProcessName"] == "Deletion of due archived objects (collector delete)"
             and row["StartedUtc"].replace(tzinfo=None) >= since and row.get("Notes")),
            key=lambda row: (row["StartedUtc"], row["StageRunId"]), reverse=True,
        )

    def archive_snapshot(self, key):
        return {}

    def archived_objects(self):
        return [copy.deepcopy(o) for o in self.objects_data if o["LifecycleStage"] == lc.ARCHIVED]

    def deleted_objects(self):
        return [copy.deepcopy(o) for o in self.objects_data if o["LifecycleStage"] == lc.DELETED]

    def transition(self, key, to_stage, actor, source, notes=None, metadata_json=None):
        obj = next((o for o in self.objects_data if str(o["ObjectKey"]) == str(key)), None)
        if obj is None:
            raise TransitionError(f"Object {key} does not exist.")
        if to_stage not in PROC_TRANSITIONS.get(obj["LifecycleStage"], set()):
            raise TransitionError(f"Transition {obj['LifecycleStage']} -> {to_stage} is not allowed.")
        now = _now()
        self.transitions.append({"key": key, "to": to_stage, "actor": actor, "source": source,
                                 "notes": notes, "metadata": metadata_json})
        self.history.append({"ObjectKey": obj["ObjectKey"], "EventId": 1000 + len(self.transitions), "EventUtc": now,
                             "FromStage": obj["LifecycleStage"], "ToStage": to_stage, "Actor": actor,
                             "Source": source, "Notes": notes})
        obj["LifecycleStage"] = to_stage
        obj["StageChangedUtc"] = now
        if to_stage == lc.ARCHIVED:
            obj["LastArchivedUtc"] = now
