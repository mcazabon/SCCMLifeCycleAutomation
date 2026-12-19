import csv
import io

import pytest

from app import lifecycle as lc
from app.config import UnsafeConnectionString, check_connection_string
from app.data import (ObjectQuery, SqlRepository, build_object_filter, build_order_by, escape_like,
                      friendly_sql_error)
from conftest import DownRepository, csrf_from, make_app

PAGES = ["/", "/discovery", "/discovery/rules/1", "/objects", "/archive", "/deletion", "/testing"]


# ---------------------------------------------------------------- routing

@pytest.mark.parametrize("url", PAGES)
def test_pages_render(client, url):
    resp = client.get(url)
    assert resp.status_code == 200
    assert "ConfigMgr Housekeeping" in resp.get_data(as_text=True)
    assert "Housekeeping database unavailable" not in resp.get_data(as_text=True)


def test_object_key_with_slash_and_escaping(client):
    resp = client.get("/objects/Application:ScopeId_1/Application_13")
    html = resp.get_data(as_text=True)
    assert resp.status_code == 200
    assert "Legacy &lt;Script&gt; Tool" in html and "<Script>" not in html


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


def test_archive_csv_group_has_script_columns(client):
    rows = _csv(client, "/archive/export.csv?group=Package")
    assert [r["PackageID"] for r in rows] == ["CAS00012"]
    assert rows[0]["Name"] == "Old Office Package"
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
