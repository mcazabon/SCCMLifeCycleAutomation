"""In-memory repository with sample data.

Used by the unit tests and by ``HK_DEMO=1`` to preview the site without SQL Server.
It mimics the contract views and the validation done by hk.usp_TransitionStage.
"""
from __future__ import annotations

import copy
from datetime import datetime, timedelta, timezone

from . import lifecycle as lc
from .data import OBJECT_SORTS, ObjectPage, ObjectQuery, TransitionError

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
        ]
        specs = [
            ("Application", "ScopeId_1/Application_11", "Contoso Viewer 4.1", lc.DISCOVERED, 1, 524_288_000),
            ("Application", "ScopeId_1/Application_12", "Fabrikam Agent 2019", lc.UNDER_REVIEW, 1, 1_073_741_824),
            ("Application", "ScopeId_1/Application_13", "Legacy <Script> Tool", lc.ARCHIVED, 1, 15_000_000),
            ("Package", "CAS00012", "Old Office Package", lc.ARCHIVED, 2, 2_147_483_648),
            ("Package", "CAS00013", "=cmd|' /C calc'!A0", lc.DISCOVERED, 2, 1000),
            ("DriverPackage", "CAS00020", "HP EliteBook 840 G3 Drivers", lc.DELETED, 3, 3_221_225_472),
            ("DriverPackage", "CAS00021", "Dell Latitude E7450 Drivers", lc.EXCLUDED, 3, 2_000_000_000),
            ("Collection", "CAS00100", "Empty Pilot Collection", lc.DISCOVERED, 4, None),
            ("Deployment", "16777220", "Fabrikam Agent 2019 -> All Workstations", lc.ARCHIVED, 5, None),
        ]
        self.objects_data = []
        self.history = []
        for i, (otype, oid, name, stage, rule_id, size) in enumerate(specs, start=1):
            changed = now - timedelta(days=10 - i)
            rule_name = next(r["RuleName"] for r in self.rules_data if r["RuleId"] == rule_id)
            self.objects_data.append({
                "ObjectKey": f"{otype}:{oid}", "ObjectType": otype, "ObjectId": oid, "ObjectName": name, "SiteCode": "CAS",
                "ContentSource": f"\\\\configmgr.example\\Sources$\\{otype}\\{i}" if size else None, "SizeBytes": size,
                "FirstDiscoveredUtc": now - timedelta(days=30), "LastSeenUtc": now - timedelta(hours=3),
                "LifecycleStage": stage, "StageChangedUtc": changed,
                "OpenFindingCount": 0 if stage in (lc.DELETED, lc.EXCLUDED) else 1,
                "RuleNames": rule_name,
                "LastArchivedUtc": changed if stage in (lc.ARCHIVED, lc.DELETED) else None,
            })
            self.history.append({"ObjectKey": f"{otype}:{oid}", "EventId": i * 10, "EventUtc": now - timedelta(days=30),
                                 "FromStage": None, "ToStage": lc.DISCOVERED, "Actor": "collector",
                                 "Source": "Discovery", "Notes": None})
            if stage != lc.DISCOVERED:
                self.history.append({"ObjectKey": f"{otype}:{oid}", "EventId": i * 10 + 1, "EventUtc": changed,
                                     "FromStage": lc.DISCOVERED, "ToStage": stage, "Actor": "EXAMPLE\\admin",
                                     "Source": "Manual", "Notes": "sample"})
        self.runs = [
            {"RunId": 2, "SiteCode": "CAS", "SourceServer": "configmgr-sql.example", "StartedUtc": now - timedelta(hours=3),
             "CompletedUtc": now - timedelta(hours=3) + timedelta(seconds=95), "DurationSeconds": 95,
             "Status": "Succeeded", "RulesSucceeded": 3, "RulesFailed": 1, "FindingCount": 6, "Notes": None},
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
        self.transitions: list[dict] = []

    # -- contract surface --------------------------------------------------
    def health(self):
        return {"database": "ConfigMgrHousekeeping (demo)",
                "views": {name: True for name in (
                    "vw_LifecycleSummary", "vw_ObjectCurrentState", "vw_RunHistory", "vw_LifecycleTimeline",
                    "vw_RuleFindings", "vw_ObjectHistory", "vw_ScriptTestSummary")}}

    def lifecycle_summary(self):
        out: dict[tuple, dict] = {}
        for o in self.objects_data:
            k = (o["LifecycleStage"], o["ObjectType"])
            row = out.setdefault(k, {"LifecycleStage": k[0], "ObjectType": k[1], "ObjectCount": 0, "TotalSizeBytes": 0})
            row["ObjectCount"] += 1
            row["TotalSizeBytes"] += o["SizeBytes"] or 0
        return list(out.values())

    def run_history(self, limit=50):
        return copy.deepcopy(self.runs[: int(limit)])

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
