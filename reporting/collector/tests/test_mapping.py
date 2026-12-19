from pathlib import Path

import pytest

from collector.config import REPO_ROOT
from collector.mapping import derive_site_code, map_rows, parse_object_key
from collector.rules import RULES, RuleSpec
from collector.sqlguard import UnsafeSqlError, assert_read_only
from collector.cmqueries import Enricher
from collector.mapping import MappedObject

RULES_DIR = REPO_ROOT / "SQL Queries"


def test_every_rule_file_has_a_mapping():
    names = {p.stem for p in RULES_DIR.glob("*.sql")}
    assert names, "no rule files found"
    assert names - set(RULES) == set()
    assert set(RULES) - names == set()


@pytest.mark.parametrize("path", sorted(RULES_DIR.glob("*.sql")), ids=lambda p: p.stem)
def test_rule_files_pass_read_only_guard(path: Path):
    assert_read_only(path.read_text(encoding="utf-8-sig"))


@pytest.mark.parametrize("name", sorted(n for n, s in RULES.items() if s.wrapper_sql))
def test_wrappers_pass_read_only_guard(name):
    assert_read_only(RULES[name].wrapper_sql)


@pytest.mark.parametrize("sql", [
    "DELETE FROM v_Package",
    "SELECT * INTO #x FROM v_Package",
    "SELECT 1; DROP TABLE foo",
    "EXEC sp_who",
    "UPDATE SMSPackages SET Name = 'x'",
    "-- just a comment",
    "SELECT 1\nGO\nSELECT 2",
])
def test_guard_rejects_non_read_only(sql):
    with pytest.raises(UnsafeSqlError):
        assert_read_only(sql)


def test_guard_ignores_keywords_inside_literals_and_comments():
    assert_read_only("-- delete me\nSELECT 'DROP TABLE x' AS [Update], N'exec' AS c /* insert */ FROM t")


def test_direct_mapping_with_dedupe_and_skips():
    spec = RuleSpec("Package", "PackageID", "Name", source_col="PkgSourcePath")
    rows = [
        {"PackageID": "DEP00012", "Name": "7-Zip", "PkgSourcePath": r"\\srv\src\7zip "},
        {"PackageID": "DEP00012", "Name": "7-Zip", "PkgSourcePath": r"\\srv\src\7zip"},
        {"PackageID": None, "Name": "orphan", "PkgSourcePath": None},
        {"PackageID": "CAS00001", "Name": "", "PkgSourcePath": ""},
    ]
    objs, skipped = map_rows(spec, rows, "CAS")
    assert skipped == 1
    assert [o.object_key for o in objs] == ["Package:DEP00012", "Package:CAS00001"]
    first, second = objs
    assert first.site_code == "DEP"
    assert first.content_source == r"\\srv\src\7zip"
    assert first.details["DuplicateRowCount"] == 2
    assert second.object_name == "CAS00001"  # falls back to id when name is blank
    assert second.content_source is None


def test_name_template_for_deployments():
    spec = RuleSpec("Deployment", "AssignmentID", name_template="{SoftwareName} -> {CollectionName}")
    objs, _ = map_rows(spec, [{"AssignmentID": 16777220, "SoftwareName": "Notepad++", "CollectionName": "All Systems"}], "CAS")
    assert objs[0].object_key == "Deployment:16777220"
    assert objs[0].object_name == "Notepad++ -> All Systems"
    assert objs[0].details["AssignmentID"] == 16777220


def test_missing_id_column_raises():
    spec = RuleSpec("Collection", "ObjectId", "ObjectName")
    with pytest.raises(KeyError):
        map_rows(spec, [{"CollectionName": "x"}], "CAS")


@pytest.mark.parametrize("object_id, explicit, expected", [
    ("DEP0001A", None, "DEP"),
    ("SMS00001", None, "CAS"),
    ("ScopeId_X/Application_1", "dep", "DEP"),
    ("16777220", None, "CAS"),
])
def test_derive_site_code(object_id, explicit, expected):
    assert derive_site_code(object_id, explicit, "CAS") == expected


def test_parse_object_key():
    assert parse_object_key("Application:ScopeId_A/Application_B") == ("Application", "ScopeId_A/Application_B")
    for bad in ("Nope:1", "Package", "Package:"):
        with pytest.raises(ValueError):
            parse_object_key(bad)


def test_enricher_fills_size_and_survives_errors():
    def query(sql):
        if "v_PackageStatusRootSummarizer" in sql:
            return [{"ObjectId": "CAS00002", "ContentSource": r"\\x\boot", "SiteCode": "CAS", "SizeKB": 10}]
        raise RuntimeError("boom")

    e = Enricher(query)
    pkg = MappedObject("BootImage", "CAS00002", "Boot", "CAS")
    app = MappedObject("Application", "ScopeId/App", "App", "CAS")
    e.enrich(pkg)
    e.enrich(app)
    assert pkg.size_bytes == 10 * 1024 and pkg.content_source == r"\\x\boot"
    assert app.size_bytes is None and "application" in e.errors
