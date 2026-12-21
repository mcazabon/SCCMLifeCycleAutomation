import dataclasses
import datetime as dt

import collector.delete as delete
from collector.cmqueries import Enricher
from collector.discover import collect_rule
from collector.epp import EPP_SQL, EppIndex, EppSource
from test_stage_runs import SETTINGS, FakeHk, FakeRemover, _archived_objects, summary

EPP_ROWS = [
    {"EPP Status": "Retired", "Package Name": "Contoso Tool 1.0", "Package Short Name": "isContosoTool0100"},
    {"EPP Status": "Live", "Package Name": "Fabrikam Client", "Package Short Name": "isFabClient"},
    {"EPP Status": "Retired", "Package Name": "Fabrikam Client", "Package Short Name": "isFabClientOld"},
    {"EPP Status": "Cancel Package", "Package Name": "Woodgrove Agent", "Package Short Name": "isWoodAgent"},
    {"EPP Status": " retired ", "Package Name": "Short Wins", "Package Short Name": "CAS00001"},
    {"EPP Status": "Live", "Package Name": "CAS00001", "Package Short Name": None},
]


class FakeEppReader:
    def __init__(self, rows, error=None):
        self.rows, self.error, self.closed = rows, error, False

    def query(self, sql, params=()):
        assert sql == EPP_SQL
        if self.error:
            raise self.error
        return self.rows

    def close(self):
        self.closed = True


def epp_source(rows=EPP_ROWS, error=None):
    return EppSource("Server=spdw;Database=SPDW_Staging", lambda _conn: FakeEppReader(rows, error))


def test_epp_match_prefers_short_name_ignores_retired_prefix_and_case_and_keeps_least_deletable_status():
    index = EppIndex.from_rows(EPP_ROWS)
    assert index.match("RETIRED_contoso tool 1.0").retired
    assert index.match("  ISCONTOSOTOOL0100 ").match_type == "ShortName"
    fabrikam = index.match("Fabrikam Client")
    assert fabrikam.status == "Live" and fabrikam.records == 2 and not fabrikam.retired
    assert not index.match("Woodgrove Agent").retired
    short_first = index.match("CAS00001")
    assert short_first.match_type == "ShortName" and short_first.retired
    assert index.match("Contoso Tool") is None and index.match("") is None


def test_epp_rule_keeps_only_retired_objects_and_fails_without_epp(tmp_path):
    (tmp_path / "rule.sql").write_text("SELECT Name, PackageID, PkgSourcePath, SourceSite FROM dbo.v_Package")
    rows = [{"Name": "Contoso Tool 1.0", "PackageID": "CAS00010", "PkgSourcePath": None, "SourceSite": "CAS"},
            {"Name": "Fabrikam Client", "PackageID": "CAS00011", "PkgSourcePath": None, "SourceSite": "CAS"},
            {"Name": "Not In EPP", "PackageID": "CAS00012", "PkgSourcePath": None, "SourceSite": "CAS"}]

    class Cm:
        def query(self, sql, params=()):
            return [dict(r) for r in rows] if "v_Package" in sql else []

    rule = {"RuleId": 1, "RuleName": "Standard Packages Retired in EPP", "ObjectType": "Package",
            "SqlFileName": "rule.sql"}
    settings = dataclasses.replace(SETTINGS, rules_dir=tmp_path)
    cm = Cm()
    out, objects = collect_rule(cm, rule, settings, Enricher(cm.query), epp_source())
    assert out.status == "Succeeded" and out.raw_rows == 3
    assert [o.object_id for o in objects] == ["CAS00010"]
    assert objects[0].details["EppStatus"] == "Retired" and objects[0].details["EppMatchType"] == "PackageName"

    out, objects = collect_rule(cm, rule, settings, Enricher(cm.query), EppSource(None))
    assert out.status == "Failed" and "not configured" in out.error and objects == []


def test_epp_connection_comes_from_the_spdwsql_node(tmp_path):
    from collector.resources import load_resource
    xml = tmp_path / "Resources.xml"
    xml.write_text('<sites><site1 uat="" sccmsqldbname="SCCM" sqlserver="UATSQL" site="cas" sccmserver="s"/>'
                   '<spdwsql spdwsql="" sqlserver="SPDWSQL\\INST" sqldbname="SPDW_Staging"/></sites>')
    conn = load_resource("UAT", xml).epp_conn
    assert "Server=SPDWSQL\\INST;Database=SPDW_Staging;" in conn and "ApplicationIntent=ReadOnly" in conn


def _epp_due_objects():
    names = {"Package:CAS00001": "RETIRED_Contoso Tool 1.0", "Application:ScopeId_1/Application_2": "Fabrikam Client"}
    return [dict(o, ObjectName=names.get(o["ObjectKey"], o["ObjectName"])) for o in _archived_objects()]


def test_delete_skips_applications_and_packages_not_retired_in_epp(monkeypatch):
    hk = FakeHk(objects=_epp_due_objects())
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    remover = FakeRemover({})
    assert delete.run_delete(SETTINGS, "Reviewer", runner=remover, today=dt.date(2026, 12, 20), epp=epp_source()) == 0
    assert remover.calls == [("Package", "CAS00001"), ("Collection", "CAS00005"), ("TaskSequence", "CAS00006")]
    notes = hk.stage_runs[0]["Notes"]
    assert "Application:ScopeId_1/Application_2 not deleted: EPP Status is 'Live'" in notes
    assert "EPP validation: 1 Retired, 1 not Retired (skipped), 0 without an EPP record" in notes


def test_delete_holds_back_applications_and_packages_when_epp_cannot_be_read(monkeypatch):
    hk = FakeHk(objects=_epp_due_objects())
    monkeypatch.setattr(delete, "HkDb", lambda _conn: hk)
    remover = FakeRemover({})
    assert delete.run_delete(SETTINGS, "Reviewer", runner=remover, today=dt.date(2026, 12, 20),
                             epp=epp_source(rows=[])) == 1
    assert remover.calls == [("Collection", "CAS00005"), ("TaskSequence", "CAS00006")]
    assert summary(hk) == [("Deleted", "PartiallySucceeded", 2, 2)]
    assert "2 application(s)/package(s) held back: EPP lookup failed" in hk.stage_runs[0]["Notes"]
