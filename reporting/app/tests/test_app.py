import csv
import io
from datetime import date, datetime, timedelta, timezone

import pytest

from app import lifecycle as lc
from app.config import UnsafeConnectionString, check_connection_string
from app.data import (DataUnavailable, ObjectQuery, SqlRepository, build_object_filter, build_order_by, escape_like,
                      friendly_sql_error)
from conftest import DownRepository, csrf_from, make_app

PAGES = ["/", "/work-queue", "/discovery", "/discovery/rules/1", "/objects", "/archive", "/deletion-plan",
         "/deletion", "/testing"]


# ---------------------------------------------------------------- routing

@pytest.mark.parametrize("url", PAGES)
def test_pages_render(client, url):
    resp = client.get(url)
    assert resp.status_code == 200
    html = resp.get_data(as_text=True)
    assert "SCCM Lifecycle Automation" in html and "ConfigMgr Housekeeping" not in html
    assert "Housekeeping database unavailable" not in html


def test_work_queue_shows_stage_activity_and_diagnostics(client, repo):
    repo.exceptions[0]["Message"] = "<snapshot error>"
    html = client.get("/work-queue").get_data(as_text=True)
    assert 'href="/work-queue" class="active" aria-current="page"' in html
    assert all(f'href="/objects?stage={stage}"' in html for stage in lc.STAGES)
    assert "Owner review started." in html and "Metadata snapshot captured." in html
    assert "collector-reconciliation" in html.split('id="deletion-audits"')[1]
    assert 'href="#run-2"' in html and 'id="run-2"' in html
    assert "Query timed out." in html and "row without an identifier skipped." in html
    assert "&lt;snapshot error&gt;" in html and "<snapshot error>" not in html
    assert not repo.transitions


def test_work_queue_lists_process_runs_per_stage(client, repo):
    html = client.get("/work-queue").get_data(as_text=True)
    section = lambda stage: html.split(f'id="stage-runs-{stage}"')[1].split("</details>")[0]
    assert "Discovery scan (collector discover)" in section("Discovered")
    assert "Review (collector archive --review-first)" in section("UnderReview")
    assert "Metadata archive (collector archive)" in section("Archived")
    assert "Deletion reconciliation (collector discover)" in section("Deleted")
    assert "Exclusions and restores are manual site actions" in section("Excluded")
    assert 'href="#run-2"' in section("Deleted")
    archive_issues = html.split('id="archive-exceptions"')[1]
    assert "refusing to archive" in archive_issues


def test_work_queue_stage_runs_unavailable(client, repo, monkeypatch):
    def missing_view(*_):
        raise DataUnavailable("missing stage-run view", "schema")

    monkeypatch.setattr(repo, "stage_runs", missing_view)
    html = client.get("/work-queue").get_data(as_text=True)
    assert "Stage process runs are unavailable." in html
    assert "Archive runs are unavailable." in html
    assert "Owner review started." in html


def test_work_queue_distinguishes_empty_from_unavailable(client, repo, monkeypatch):
    repo.history.clear()
    repo.runs.clear()
    repo.exceptions.clear()

    def missing_view(*_):
        raise DataUnavailable("missing rule-run view", "schema")

    monkeypatch.setattr(repo, "scan_diagnostics", missing_view)
    html = client.get("/work-queue").get_data(as_text=True)
    assert "No collection runs recorded." in html
    assert "No deletion audits recorded." in html
    assert "No archive exceptions recorded." in html
    assert "Scan warnings are unavailable." in html
    assert "No scan warnings or failures recorded." not in html


def test_dashboard_pie_charts_per_object_type(client):
    html = client.get("/").get_data(as_text=True)
    for label in ("Collections", "Task sequences", "Packages", "Applications"):
        assert f">{label}</a></figcaption>" in html
    ts = html.split('href="/objects?type=TaskSequence">Task sequences</a>')[1].split("</figure>")[0]
    assert 'aria-label="Task sequences: 3 tracked, Discovered 1, Deleted 1, Protected 1"' in ts
    assert 'href="/objects?type=TaskSequence&amp;protected=1"' in ts


def test_pie_chart_counts_protected_outside_their_stage():
    from app.views import pie_chart

    rows = [{"ObjectType": "Collection", "LifecycleStage": "Discovered", "ObjectCount": 3, "ProtectedCount": 1},
            {"ObjectType": "Collection", "LifecycleStage": "Deleted", "ObjectCount": 1, "ProtectedCount": 1},
            {"ObjectType": "Package", "LifecycleStage": "Archived", "ObjectCount": 9, "ProtectedCount": 0}]
    pie = pie_chart(rows, "Collection", "Collections")
    assert pie["total"] == 4
    assert [(s["key"], s["count"]) for s in pie["slices"]] == [("Discovered", 2), ("Deleted", 1), ("Protected", 1)]
    single = pie_chart(rows, "Package", "Packages")
    assert single["slices"] == [{"key": "Archived", "count": 9, "pct": 100.0, "path": None}]
    assert pie_chart([], "Application", "Applications")["slices"] == []


def test_protected_objects_are_reported(client):
    html = client.get("/objects?protected=1").get_data(as_text=True)
    assert "Windows 11 Bare Metal - Break Glass" in html and "DR - Recovery Servers" in html
    assert "Windows 10 22H2 In-place Upgrade" not in html
    detail = client.get("/objects/TaskSequence:CAS00041").get_data(as_text=True)
    assert "break-glass rebuild, owner EUC" in detail and "stage-protected" in detail
    queue = client.get("/work-queue").get_data(as_text=True).split('id="protected-objects"')[1]
    assert "break-glass rebuild, owner EUC</td>" in queue and "BIOS Password Utility" in queue
    assert queue.count("Needs attention") == 0


def test_protected_filter_is_parameterised():
    where, params = build_object_filter(ObjectQuery(protected="1", object_type="Package"))
    assert where == " WHERE ObjectType = ? AND IsProtected = 1" and params == ["Package"]
    assert ObjectQuery(protected="nope").protected is False


def test_archive_exceptions_expand_saved_diagnostics_with_a_shared_limit(monkeypatch):
    repo = SqlRepository("unused")
    monkeypatch.setattr(repo, "_query", lambda sql, params: [
        {"ArchiveId": 2, "WarningMessage": "Source object missing", "SectionErrors": '{"content":"Timeout"}'},
        {"ArchiveId": 1, "WarningMessage": None, "SectionErrors": '{"object":"Access denied"}'},
    ])
    assert repo.archive_exceptions(2) == [
        {"ArchiveId": 2, "Section": "Snapshot warning", "Message": "Source object missing"},
        {"ArchiveId": 2, "Section": "content", "Message": "Timeout"},
    ]


def test_object_key_with_slash_and_escaping(client):
    resp = client.get("/objects/Application:ScopeId_1/Application_13")
    html = resp.get_data(as_text=True)
    assert resp.status_code == 200
    assert "Legacy &lt;Script&gt; Tool" in html and "<Script>" not in html


def test_archived_object_without_retired_prefix_shows_retire_command(client):
    hint = 'collector retire --object'
    assert hint in client.get("/objects/Application:ScopeId_1/Application_13").get_data(as_text=True)
    assert hint not in client.get("/objects/Package:CAS00012").get_data(as_text=True)

def test_unknown_object_and_rule_404(client):
    assert client.get("/objects/Package:NOPE").status_code == 404
    assert client.get("/discovery/rules/999").status_code == 404


def test_health_ok(client):
    resp = client.get("/health")
    assert resp.status_code == 200
    assert resp.get_json()["database"] is True
    assert resp.get_json()["status"] == "ok"


def test_no_delete_route_or_button(client):
    html = client.get("/objects/DriverPackage:CAS00020").get_data(as_text=True)  # a Deleted object
    assert 'name="action"' not in html
    assert client.post("/objects/DriverPackage:CAS00020/delete").status_code in (404, 405, 400)


# ------------------------------------------------------ filters / sorting

def test_object_query_whitelists_sort_and_direction():
    q = ObjectQuery(sort="ObjectName; DROP TABLE x--", direction="sideways", page="-3", page_size="99999")
    assert q.sort == "changed" and q.direction == "desc" and q.page == 1 and q.page_size == 500
    assert "DROP" not in build_order_by(q)
    assert build_order_by(ObjectQuery(sort="size", direction="ASC")) == " ORDER BY SizeBytes ASC, ObjectKey ASC"


def test_filter_is_parameterised_and_escapes_like():
    q = ObjectQuery(stage="Archived", object_type="Package", rule="Retired Applications", search="50%_[x]' OR 1=1")
    where, params = build_object_filter(q)
    assert "OR 1=1" not in where and "Archived" not in where
    assert params[:2] == ["Archived", "Package"]
    assert params[2] == "%, Retired Applications, %"
    assert params[3] == "%" + escape_like("50%_[x]' OR 1=1") + "%"
    assert escape_like("a%b_c[d") == "a[%]b[_]c[[]d"


def test_sql_repository_passes_user_input_only_as_parameters(monkeypatch):
    captured = []
    repo = SqlRepository("unused")
    monkeypatch.setattr(repo, "_query", lambda sql, params=(): captured.append((sql, list(params))) or [{"n": 0}])
    repo.objects(ObjectQuery(search="x'; DROP TABLE hk.ManagedObject;--", sort="size"))
    for sql, params in captured:
        assert "DROP" not in sql
    assert any("DROP" in str(p) for _, params in captured for p in params)
    assert "ORDER BY SizeBytes DESC" in captured[1][0]


def test_objects_page_filters(client):
    html = client.get("/objects?stage=Archived").get_data(as_text=True)
    assert "Old Office Package" in html and "Contoso Viewer" not in html
    html = client.get("/objects?type=Package&q=office").get_data(as_text=True)
    assert "Old Office Package" in html and "Legacy" not in html
    html = client.get("/objects?rule=Retired+Applications").get_data(as_text=True)
    assert "Contoso Viewer" in html and "Old Office Package" not in html


def test_objects_page_sort_and_bad_input(client):
    html = client.get("/objects?sort=name&dir=asc").get_data(as_text=True)
    assert html.index("Contoso Viewer") < html.index("Old Office Package")
    html = client.get("/objects?sort=name&dir=desc").get_data(as_text=True)
    assert html.index("Contoso Viewer") > html.index("Old Office Package")
    assert client.get("/objects?sort=evil--&dir=x&page=abc&stage=Bogus").status_code == 200


def test_objects_pagination(client):
    html = client.get("/objects?size=2&page=2").get_data(as_text=True)
    assert "Page 2 of" in html


# ------------------------------------------------------- lifecycle actions

def test_allowed_action_matrix():
    names = {stage: [a.name for a in lc.allowed_actions(stage)] for stage in lc.STAGES}
    assert names == {
        "Discovered": ["review", "exclude"],
        "UnderReview": ["archive", "exclude"],
        "Archived": ["exclude"],
        "Deleted": [],
        "Excluded": ["restore"],
    }
    assert all(a.to_stage != lc.DELETED for a in lc.ACTIONS.values())
    assert lc.resolve_action("Discovered", "archive") is None
    assert lc.resolve_action("UnderReview", "archive").source == "Archive"
    assert lc.resolve_action("Discovered", "review").source == "Review"
    assert lc.resolve_action("Excluded", "restore").source == "Manual"
    assert [a.name for a in lc.allowed_actions("Discovered", protected=True)] == ["exclude"]
    assert [a.name for a in lc.allowed_actions("UnderReview", protected=True)] == ["exclude"]
    assert lc.resolve_action("Discovered", "review", protected=True) is None
    assert lc.resolve_action("UnderReview", "archive", protected=True) is None
    assert lc.resolve_action("Excluded", "restore", protected=True).source == "Manual"


@pytest.mark.parametrize(("stage", "action"), [
    (lc.DISCOVERED, "review"),
    (lc.UNDER_REVIEW, "archive"),
])
def test_protected_objects_cannot_be_reviewed_or_archived(client, repo, monkeypatch, stage, action):
    key = "TaskSequence:CAS00041"
    obj = repo.get_object(key)
    obj["LifecycleStage"] = stage
    monkeypatch.setattr(repo, "get_object", lambda requested_key: obj if requested_key == key else None)
    html = client.get(f"/objects/{key}").get_data(as_text=True)
    assert f'value="{action}"' not in html
    assert "unavailable until the marker is removed" in html

    token = csrf_from(client, f"/objects/{key}")
    response = client.post("/actions/transition", data={"csrf_token": token, "key": key, "action": action},
                           follow_redirects=True)
    assert repo.transitions == []
    assert "was refused: this object is Protected" in response.get_data(as_text=True)


def test_review_action_transitions_with_actor(client, repo, monkeypatch):
    monkeypatch.setenv("USERDOMAIN", "EXAMPLE")
    monkeypatch.setenv("USERNAME", "tester")
    key = "Application:ScopeId_1/Application_11"
    token = csrf_from(client, f"/objects/{key}")
    resp = client.post("/actions/transition", data={"csrf_token": token, "key": key, "action": "review", "notes": "owner asked"})
    assert resp.status_code == 303
    assert repo.transitions == [{"key": key, "to": "UnderReview", "actor": "EXAMPLE\\tester", "source": "Review",
                                 "notes": "owner asked", "metadata": None}]
    html = client.get(resp.headers["Location"]).get_data(as_text=True)
    assert "moved to Under review" in html


def test_archive_passes_null_metadata(client, repo):
    key = "Application:ScopeId_1/Application_12"
    token = csrf_from(client, f"/objects/{key}")
    client.post("/actions/transition", data={"csrf_token": token, "key": key, "action": "archive"})
    assert repo.transitions[-1]["to"] == "Archived" and repo.transitions[-1]["metadata"] is None
    assert repo.transitions[-1]["source"] == "Archive"


def test_action_not_allowed_from_stage_is_rejected(client, repo):
    key = "Application:ScopeId_1/Application_11"  # Discovered
    token = csrf_from(client, f"/objects/{key}")
    resp = client.post("/actions/transition", data={"csrf_token": token, "key": key, "action": "archive"},
                       follow_redirects=True)
    assert repo.transitions == []
    assert "not allowed" in resp.get_data(as_text=True)


def test_proc_error_is_flashed(client, repo, monkeypatch):
    from app.data import TransitionError

    def boom(*a, **k):
        raise TransitionError("Transition not allowed: Discovered -> UnderReview is invalid")
    monkeypatch.setattr(repo, "transition", boom)
    key = "Application:ScopeId_1/Application_11"
    token = csrf_from(client, f"/objects/{key}")
    html = client.post("/actions/transition", data={"csrf_token": token, "key": key, "action": "review"},
                       follow_redirects=True).get_data(as_text=True)
    assert "Change rejected: Transition not allowed" in html


def test_friendly_sql_error_parses_throw():
    exc = Exception("42000", "[42000] [Microsoft][ODBC Driver 18 for SQL Server][SQL Server]"
                             "Transition Archived -> UnderReview is not allowed. (50001) (SQLExecDirectW)")
    assert friendly_sql_error(exc) == (50001, "Transition Archived -> UnderReview is not allowed.")


# -------------------------------------------------------------------- CSRF

@pytest.mark.parametrize("token", [None, "wrong"])
def test_csrf_rejected(client, repo, token):
    client.get("/objects/Application:ScopeId_1/Application_11")
    data = {"key": "Application:ScopeId_1/Application_11", "action": "review"}
    if token:
        data["csrf_token"] = token
    resp = client.post("/actions/transition", data=data)
    assert resp.status_code == 400
    assert repo.transitions == []


# --------------------------------------------------------- DB unavailable

@pytest.mark.parametrize("url", PAGES)
def test_pages_degrade_when_db_down(url):
    client = make_app(DownRepository()).test_client()
    resp = client.get(url)
    assert resp.status_code in (200, 503)
    assert "Housekeeping database unavailable" in resp.get_data(as_text=True)


def test_db_down_short_circuits_after_first_failure():
    repo = DownRepository()
    make_app(repo).test_client().get("/")
    assert repo.calls == ["lifecycle_summary"]


def test_missing_views_banner():
    html = make_app(DownRepository("schema")).test_client().get("/").get_data(as_text=True)
    assert "Some reporting data is not available yet" in html


def test_health_and_detail_when_db_down():
    client = make_app(DownRepository()).test_client()
    resp = client.get("/health")
    assert resp.status_code == 503 and resp.get_json()["database"] is False
    assert client.get("/objects/Package:X").status_code == 503
    assert client.get("/archive/export.csv").status_code == 503


def test_transition_when_db_down_flashes():
    client = make_app(DownRepository()).test_client()
    with client.session_transaction() as s:
        s["_csrf"] = "t"
    html = client.post("/actions/transition", data={"csrf_token": "t", "key": "Package:X", "action": "review"},
                       follow_redirects=True).get_data(as_text=True)
    assert "not reachable" in html


# ------------------------------------------------------------ archive CSV

def _csv(client, url):
    resp = client.get(url)
    assert resp.status_code == 200 and resp.mimetype == "text/csv"
    return list(csv.DictReader(io.StringIO(resp.get_data(as_text=True).lstrip("\ufeff"))))


@pytest.mark.parametrize("url", PAGES + ["/objects/Package:CAS00012"])
def test_each_report_has_csv_and_print_exports(client, url):
    html = client.get(url).get_data(as_text=True)
    assert "Export CSV" in html and "Print / Save as PDF" in html
    csv_url = url + "/export.csv" if url in ("/archive", "/deletion-plan") else url + "?format=csv"
    response = client.get(csv_url)
    assert response.status_code == 200 and response.mimetype == "text/csv"
    assert response.headers["Content-Disposition"].startswith("attachment;")
    printed = client.get(url + "?format=print").get_data(as_text=True)
    assert 'class="reporting-theme print-view"' in printed and "Save as PDF" in printed


def test_filtered_objects_export_preserves_filter_and_neutralises_formula(client):
    rows = _csv(client, "/objects?stage=Discovered&type=Package&format=csv")
    assert {r["ObjectId"] for r in rows} == {"CAS00013", "CAS00014"}
    assert next(r["ObjectName"] for r in rows if r["ObjectId"] == "CAS00013").startswith("'=")


def test_deletion_plan_date_boundaries(monkeypatch, client, repo):
    from app import views

    class FrozenDateTime(datetime):
        @classmethod
        def now(cls, tz=None):
            return cls(2026, 12, 20, tzinfo=tz)

    today = date(2026, 12, 20)
    archive_times = [
        ("overdue", -31, False), ("today", -30, False), ("endpoint", 0, False),
        ("later", 1, False), ("protected", -7, True), ("undated", None, False),
    ]
    objects = []
    for key, offset, protected in archive_times:
        objects.append({"ObjectKey": key, "ObjectId": key, "ObjectName": key, "ObjectType": "Package",
                        "SiteCode": "CAS", "SizeBytes": None, "IsProtected": protected,
                        "LastArchivedUtc": None if offset is None else
                        datetime(2026, 12, 20, tzinfo=timezone.utc) + timedelta(days=offset)})
    monkeypatch.setattr(views, "datetime", FrozenDateTime)
    monkeypatch.setattr(repo, "archived_objects", lambda: objects)
    rows = _csv(client, "/deletion-plan/export.csv")
    assert [(r["ObjectKey"], r["DueDate"], r["DueStatus"]) for r in rows] == [
        ("overdue", "2026-12-19", "Overdue"), ("today", str(today), "Due today"),
        ("endpoint", "2027-01-19", "Upcoming"),
    ]
    html = client.get("/deletion-plan").get_data(as_text=True)
    assert "1 protected and 1 without an" in html
    assert "2027-01-19 UTC" in html
    assert not repo.transitions


def test_exports_do_not_label_unavailable_reports_as_empty_csv():
    client = make_app(DownRepository()).test_client()
    for url in ("/work-queue?format=csv", "/deletion-plan/export.csv", "/objects?format=csv"):
        response = client.get(url)
        assert response.status_code == 503 and response.mimetype != "text/csv"


def test_branding_serves_only_the_local_theme(client):
    page = client.get("/")
    assert 'href="/branding/theme.css"' in page.get_data(as_text=True)
    assert "script-src 'none'" in page.headers["Content-Security-Policy"]
    css = client.get("/branding/theme.css")
    assert css.status_code == 200 and css.mimetype == "text/css" and b"#0d3a5d" in css.data
    assert client.get("/branding/demo.js").status_code == 404


def test_branding_script_is_served_and_wired_to_deletion_plan(client):
    html = client.get("/deletion-plan").get_data(as_text=True)
    assert '<script src="/static/branding.js" defer></script>' in html
    assert 'data-review-filter="planned objects"' in html and "data-filter-toggle" in html
    js = client.get("/static/branding.js")
    assert js.status_code == 200 and b"data-review-filter" in js.data
    assert "data-print" in client.get("/discovery?format=print").get_data(as_text=True)


def test_archive_csv_group_has_script_columns(client):
    rows = _csv(client, "/archive/export.csv?group=Package")
    assert [r["PackageID"] for r in rows] == ["CAS00012"]
    assert rows[0]["Name"] == "RETIRED_Old Office Package"
    assert rows[0]["DeletionScript"] == "Delete-CMPackagesAndContentSource.ps1"


def test_archive_csv_deployment_kind_from_rule(client):
    rows = _csv(client, "/archive/export.csv?group=Deployment (Application)")
    assert rows[0]["AssignmentID"] == "16777220"
    assert rows[0]["DeletionScript"] == "Delete-CMApplicationDeployments.ps1"


def test_archive_page_shows_scripts(client):
    html = client.get("/archive").get_data(as_text=True)
    assert "PowerShell Scripts\\Delete-CMApplicationsAndContentSource.ps1" in html
    assert "PowerShell Scripts\\Delete-CMApplicationDeployments.ps1" in html


def test_csv_neutralises_formulas(client, repo):
    key = "Package:CAS00013"  # name starts with '='
    for action in ("review", "archive"):
        token = csrf_from(client, f"/objects/{key}")
        client.post("/actions/transition", data={"csrf_token": token, "key": key, "action": action})
    rows = _csv(client, "/archive/export.csv")
    assert any(r["ObjectName"].startswith("'=") for r in rows)


def test_deletion_script_mapping():
    assert lc.deletion_script("Package") == "Delete-CMPackagesAndContentSource.ps1"
    assert lc.deletion_script("ConfigurationBaseline") == "Delete-CMComplianceBaselines.ps1"
    assert lc.deletion_script("Deployment", "Task Sequence deployments with no execution history in the last 180 days") \
        == "Delete-CMTaskSequenceDeployments.ps1"
    assert lc.deletion_script("Collection") is None


# ------------------------------------------------------------------ config

def test_refuses_configmgr_site_database():
    with pytest.raises(UnsafeConnectionString):
        check_connection_string("Driver={ODBC Driver 18 for SQL Server};Server=configmgr-sql.example;Database=CM_CAS;")
    with pytest.raises(UnsafeConnectionString):
        check_connection_string("Server=x;Initial Catalog = {CM_DEP}")
    assert check_connection_string("Server=x;Database=ConfigMgrHousekeeping")
