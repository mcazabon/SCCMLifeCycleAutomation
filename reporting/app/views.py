"""Routes for the reporting site."""
from __future__ import annotations

import csv
import io
import os
from collections import OrderedDict
from datetime import date, datetime, timedelta, timezone

from flask import (Blueprint, Response, abort, current_app, flash, g, jsonify,
                   redirect, render_template, request, url_for)

from . import lifecycle as lc
from .data import (DEFAULT_DIRECTION, DEFAULT_SORT, OBJECT_SORTS, DataUnavailable,
                   ObjectQuery, TransitionError)

bp = Blueprint("main", __name__)

TIMELINE_DAYS = 90
NOTES_MAX = 1000


def repo():
    return current_app.extensions["hk_repo"]


def fetch(label: str, fn, *args, default=None, **kwargs):
    """Call a repository method; on failure record a banner message and return ``default``."""
    if g.get("db_down"):
        return default
    try:
        return fn(*args, **kwargs)
    except DataUnavailable as exc:
        issues = g.setdefault("data_issues", [])
        issues.append({"label": label, "kind": exc.kind, "detail": str(exc)})
        if exc.kind == "connection":
            g.db_down = True
        current_app.logger.warning("Data unavailable for %s: %s", label, exc)
        return default


@bp.app_context_processor
def inject_globals():
    return {
        "data_issues": g.get("data_issues", []),
        "db_down": g.get("db_down", False),
        "stage_labels": lc.STAGE_LABELS,
        "pipeline": lc.PIPELINE,
        "all_stages": lc.STAGES,
        "current_actor": current_actor(),
    }


def current_actor() -> str:
    user = request.environ.get("REMOTE_USER") if request else None
    if user:
        return user
    name = os.environ.get("USERNAME")
    if not name:
        try:
            name = os.getlogin()
        except OSError:
            name = None
    domain = os.environ.get("USERDOMAIN")
    if name and domain and "\\" not in name:
        return f"{domain}\\{name}"
    return name or "unknown"


# ---------------------------------------------------------------- helpers

def _to_date(value):
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    if isinstance(value, str):
        try:
            return date.fromisoformat(value[:10])
        except ValueError:
            return None
    return None


def summarise(summary_rows):
    stages = OrderedDict((s, {"count": 0, "size": 0}) for s in lc.STAGES)
    types: dict[str, dict] = {}
    for row in summary_rows or []:
        stage = row.get("LifecycleStage")
        count = int(row.get("ObjectCount") or 0)
        size = int(row.get("TotalSizeBytes") or 0)
        bucket = stages.setdefault(stage, {"count": 0, "size": 0})
        bucket["count"] += count
        bucket["size"] += size
        t = types.setdefault(row.get("ObjectType") or "Unknown", {"total": 0, "size": 0, "stages": {}})
        t["total"] += count
        t["size"] += size
        t["stages"][stage] = t["stages"].get(stage, 0) + count
    type_list = sorted(types.items(), key=lambda kv: (-kv[1]["total"], kv[0]))
    max_type = max((t["total"] for _, t in type_list), default=0)
    reclaimable = sum(stages[s]["size"] for s in (lc.DISCOVERED, lc.UNDER_REVIEW, lc.ARCHIVED))
    return {
        "stages": stages,
        "types": type_list,
        "max_type": max_type,
        "total": sum(v["count"] for v in stages.values()),
        "reclaimable": reclaimable,
        "reclaimed": stages[lc.DELETED]["size"],
    }


def timeline_chart(rows, days: int = TIMELINE_DAYS, today: date | None = None):
    today = today or datetime.now(timezone.utc).date()
    start = today - timedelta(days=days - 1)
    per_day: dict[date, dict[str, int]] = {}
    for row in rows or []:
        d = _to_date(row.get("EventDate"))
        if d is None or d < start or d > today:
            continue
        stage = row.get("ToStage") or "Unknown"
        per_day.setdefault(d, {})
        per_day[d][stage] = per_day[d].get(stage, 0) + int(row.get("EventCount") or 0)

    width, height, pad_left, pad_bottom = 900, 180, 36, 22
    plot_w, plot_h = width - pad_left - 6, height - pad_bottom - 8
    bar_w = plot_w / days
    max_total = max((sum(v.values()) for v in per_day.values()), default=0)
    scale = plot_h / max_total if max_total else 0
    order = list(lc.STAGES) + sorted({s for v in per_day.values() for s in v} - set(lc.STAGES))
    bars, labels = [], []
    for i in range(days):
        d = start + timedelta(days=i)
        x = pad_left + i * bar_w
        y = 8 + plot_h
        segments = []
        for stage in order:
            count = per_day.get(d, {}).get(stage, 0)
            if not count:
                continue
            h = count * scale
            y -= h
            segments.append({"stage": stage, "count": count, "y": round(y, 2), "h": round(h, 2)})
        if segments:
            bars.append({"x": round(x + 1, 2), "w": round(max(bar_w - 2, 1), 2), "date": d, "segments": segments,
                         "total": sum(s["count"] for s in segments)})
        if i % 15 == 0 or i == days - 1:
            labels.append({"x": round(x + bar_w / 2, 2), "text": d.strftime("%b %d")})
    totals = {s: sum(v.get(s, 0) for v in per_day.values()) for s in order}
    return {
        "width": width, "height": height, "pad_left": pad_left, "plot_h": plot_h,
        "bars": bars, "labels": labels, "max": max_total, "baseline": 8 + plot_h,
        "legend": [(s, totals[s]) for s in order if totals.get(s) or s in lc.STAGES],
        "has_data": bool(bars),
    }


def test_totals(rows):
    totals = {"passed": 0, "failed": 0, "skipped": 0, "scripts": 0, "failing": []}
    for r in rows or []:
        passed, failed, skipped = (int(r.get(k) or 0) for k in ("Passed", "Failed", "Skipped"))
        totals["passed"] += passed
        totals["failed"] += failed
        totals["skipped"] += skipped
        totals["scripts"] += 1
        if failed:
            totals["failing"].append(r)
    totals["total"] = totals["passed"] + totals["failed"] + totals["skipped"]
    executed = totals["passed"] + totals["failed"]
    totals["pass_rate"] = round(100 * totals["passed"] / executed, 1) if executed else None
    return totals


def _sum_size(rows):
    return sum(int(r.get("SizeBytes") or 0) for r in rows or [])


def _group_by_type(rows):
    groups: "OrderedDict[str, dict]" = OrderedDict()
    for r in rows or []:
        label = lc.deletion_group(r.get("ObjectType"), r.get("RuleNames"))
        grp = groups.setdefault(label, {"rows": [], "size": 0,
                                        "script": lc.deletion_script_path(r.get("ObjectType"), r.get("RuleNames"))})
        grp["rows"].append(r)
        grp["size"] += int(r.get("SizeBytes") or 0)
    return groups


# ------------------------------------------------------------------ pages

@bp.route("/")
def dashboard():
    r = repo()
    summary = summarise(fetch("lifecycle summary", r.lifecycle_summary, default=[]))
    runs = fetch("run history", r.run_history, 1, default=[])
    timeline = timeline_chart(fetch("lifecycle timeline", r.timeline, TIMELINE_DAYS, default=[]))
    tests = fetch("script tests", r.script_tests, default=[])
    return render_template(
        "dashboard.html",
        summary=summary,
        latest_run=runs[0] if runs else None,
        timeline=timeline,
        tests=test_totals(tests),
        test_rows=tests,
    )


@bp.route("/discovery")
def discovery():
    r = repo()
    rules = fetch("discovery rules", r.rules, default=[])
    runs = fetch("run history", r.run_history, 50, default=[])
    return render_template("discovery.html", rules=rules, runs=runs,
                           total_findings=sum(int(x.get("OpenFindingCount") or 0) for x in rules))


@bp.route("/discovery/rules/<rule_id>")
def rule_detail(rule_id):
    r = repo()
    rule = fetch("discovery rule", r.rule, rule_id)
    if rule is None:
        if g.get("data_issues"):
            return render_template("rule.html", rule=None, page=None), 503
        abort(404)
    q = ObjectQuery(rule=rule.get("RuleName"), sort=request.args.get("sort", "name"),
                    direction=request.args.get("dir", "asc"), page=request.args.get("page", 1),
                    page_size=current_app.config.get("HK_PAGE_SIZE", 50))
    page = fetch("objects", r.objects, q)
    return render_template("rule.html", rule=rule, page=page, query=q)


def _query_from_args() -> ObjectQuery:
    a = request.args
    return ObjectQuery(
        stage=a.get("stage"),
        object_type=a.get("type"),
        rule=a.get("rule"),
        search=a.get("q"),
        sort=a.get("sort", DEFAULT_SORT),
        direction=a.get("dir", DEFAULT_DIRECTION),
        page=a.get("page", 1),
        page_size=a.get("size", current_app.config.get("HK_PAGE_SIZE", 50)),
    )


@bp.route("/objects")
def objects():
    r = repo()
    q = _query_from_args()
    if q.stage and q.stage not in lc.STAGES:
        q.stage = None
    page = fetch("objects", r.objects, q)
    types = fetch("object types", r.object_types, default=[])
    rules = fetch("discovery rules", r.rules, default=[])
    rule_names = sorted({x.get("RuleName") for x in rules if x.get("RuleName")})
    return render_template("objects.html", page=page, query=q, types=types, rule_names=rule_names,
                           sorts=OBJECT_SORTS)


@bp.route("/objects/<path:key>")
def object_detail(key):
    r = repo()
    obj = fetch("object", r.get_object, key)
    if obj is None:
        if g.get("db_down") or g.get("data_issues"):
            return render_template("object_detail.html", obj=None, history=[], actions=()), 503
        abort(404)
    history = fetch("object history", r.object_history, key, default=[])
    return render_template("object_detail.html", obj=obj, history=history,
                           actions=lc.allowed_actions(obj.get("LifecycleStage")),
                           script=lc.deletion_script_path(obj.get("ObjectType"), obj.get("RuleNames")))


@bp.route("/actions/transition", methods=["POST"])
def transition():
    r = repo()
    key = (request.form.get("key") or "").strip()
    if not key:
        abort(400, description="No object was specified.")
    target = url_for("main.object_detail", key=key)
    try:
        obj = r.get_object(key)
    except DataUnavailable as exc:
        flash(f"The database is not reachable, nothing was changed. ({exc.kind})", "error")
        return redirect(target, code=303)
    if obj is None:
        abort(404)
    action_name = request.form.get("action", "")
    action = lc.resolve_action(obj.get("LifecycleStage"), action_name)
    if action is None:
        flash(f"'{action_name}' is not allowed while the object is "
              f"{lc.STAGE_LABELS.get(obj.get('LifecycleStage'), obj.get('LifecycleStage'))}.", "error")
        return redirect(target, code=303)
    notes = (request.form.get("notes") or "").strip()[:NOTES_MAX] or None
    try:
        r.transition(key, action.to_stage, current_actor(), action.source, notes, None)
    except TransitionError as exc:
        flash(f"Change rejected: {exc}", "error")
    except DataUnavailable:
        flash("The database is not reachable, nothing was changed.", "error")
    else:
        flash(f"{obj.get('ObjectName') or key} moved to {lc.STAGE_LABELS[action.to_stage]}.", "success")
    return redirect(target, code=303)


@bp.route("/archive")
def archive():
    rows = fetch("archived objects", repo().archived_objects, default=[])
    return render_template("archive.html", groups=_group_by_type(rows), total=len(rows),
                           total_size=_sum_size(rows), script_folder=lc.SCRIPT_FOLDER)


BASE_CSV_COLUMNS = ("ObjectType", "ObjectId", "ObjectName", "SiteCode", "ContentSource",
                    "SizeBytes", "LastArchivedUtc", "ObjectKey", "DeletionScript")


def _csv_cell(value):
    if value is None:
        return ""
    if isinstance(value, datetime):
        return value.strftime("%Y-%m-%d %H:%M:%S")
    text = str(value)
    # Neutralise spreadsheet formula injection.
    if text and text[0] in ("=", "+", "@", "\t", "\r") or (text[:1] == "-" and not _is_number(text)):
        return "'" + text
    return text


def _is_number(text: str) -> bool:
    try:
        float(text)
        return True
    except ValueError:
        return False


@bp.route("/archive/export.csv")
def archive_export():
    rows = fetch("archived objects", repo().archived_objects, default=None)
    if rows is None:
        return Response("The housekeeping database is not available.\r\n", status=503, mimetype="text/plain")
    group = (request.args.get("group") or "").strip() or None
    if group:
        rows = [r for r in rows if lc.deletion_group(r.get("ObjectType"), r.get("RuleNames")) == group]
    scripts = {lc.deletion_script(r.get("ObjectType"), r.get("RuleNames")) for r in rows}
    aliases = lc.script_csv_aliases(next(iter(scripts))) if group and len(scripts) == 1 else ()
    header = [a for a, _ in aliases] + list(BASE_CSV_COLUMNS)
    buf = io.StringIO()
    writer = csv.writer(buf, lineterminator="\r\n")
    writer.writerow(header)
    for r in rows:
        values = [r.get(src) for _, src in aliases]
        values += [r.get(c) if c != "DeletionScript" else lc.deletion_script(r.get("ObjectType"), r.get("RuleNames"))
                   for c in BASE_CSV_COLUMNS]
        writer.writerow([_csv_cell(v) for v in values])
    safe_name = "".join(ch for ch in (group or "all") if ch.isalnum()) or "all"
    filename = f"archived-{safe_name}-{datetime.now():%Y%m%d}.csv"
    return Response(
        "\ufeff" + buf.getvalue(),
        mimetype="text/csv",
        headers={"Content-Disposition": f'attachment; filename="{filename}"', "Cache-Control": "no-store"},
    )


@bp.route("/deletion")
def deletion():
    rows = fetch("deleted objects", repo().deleted_objects, default=[])
    by_type = _group_by_type(rows)
    return render_template("deletion.html", rows=rows, by_type=by_type, total=len(rows), total_size=_sum_size(rows),
                           max_type=max((len(v["rows"]) for v in by_type.values()), default=0))


@bp.route("/testing")
def testing():
    rows = fetch("script tests", repo().script_tests, default=[])
    return render_template("testing.html", rows=rows, totals=test_totals(rows))


@bp.route("/health")
def health():
    try:
        info = repo().health()
    except DataUnavailable as exc:
        return jsonify({"status": "down", "database": False, "error": exc.kind}), 503
    except Exception:  # noqa: BLE001 - health must never raise
        current_app.logger.exception("health check failed")
        return jsonify({"status": "down", "database": False, "error": "unexpected"}), 503
    missing = [name for name, ok in info.get("views", {}).items() if not ok]
    return jsonify({
        "status": "ok" if not missing else "degraded",
        "database": True,
        "databaseName": info.get("database"),
        "views": info.get("views", {}),
        "missingViews": missing,
    }), 200
