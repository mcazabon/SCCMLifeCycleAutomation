"""Routes for the reporting site."""
from __future__ import annotations

import csv
import io
import math
import os
from collections import OrderedDict
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

from flask import (Blueprint, Response, abort, current_app, flash, g, jsonify,
                   redirect, render_template, request, send_from_directory, url_for)

from . import lifecycle as lc
from .data import (DEFAULT_DIRECTION, DEFAULT_SORT, OBJECT_SORTS, DataUnavailable,
                   ObjectQuery, TransitionError)

bp = Blueprint("main", __name__)

TIMELINE_DAYS = 90
PIE_TYPES = (("Collection", "Collections"), ("TaskSequence", "Task sequences"),
             ("Package", "Packages"), ("Application", "Applications"))
NOTES_MAX = 1000
WORK_QUEUE_LIMIT = 20
DELETION_PLAN_DAYS = 30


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
        "protected": sum(int(r.get("ProtectedCount") or 0) for r in summary_rows or []
                         if r.get("LifecycleStage") != lc.DELETED),
    }


def _point(cx: float, cy: float, r: float, fraction: float) -> tuple[float, float]:
    angle = 2 * math.pi * fraction - math.pi / 2
    return round(cx + r * math.cos(angle), 2), round(cy + r * math.sin(angle), 2)


def pie_chart(summary_rows, object_type: str, label: str, size: int = 160):
    """SVG pie for one object type: a slice per lifecycle stage plus a Protected slice.

    Protected (SkipAutomationRemoval) objects are counted in the Protected slice instead
    of their stage, except Deleted ones, which are gone from ConfigMgr.
    """
    counts = OrderedDict((s, 0) for s in lc.STAGES)
    counts[lc.PROTECTED] = 0
    for row in summary_rows or []:
        if row.get("ObjectType") != object_type:
            continue
        stage = row.get("LifecycleStage")
        count = int(row.get("ObjectCount") or 0)
        protected = 0 if stage == lc.DELETED else min(int(row.get("ProtectedCount") or 0), count)
        counts[stage] = counts.get(stage, 0) + count - protected
        counts[lc.PROTECTED] += protected
    total = sum(counts.values())
    cx = cy = size / 2
    radius = size / 2 - 4
    slices, start = [], 0
    for key, count in counts.items():
        if not count:
            continue
        frac = count / total
        x0, y0 = _point(cx, cy, radius, start)
        x1, y1 = _point(cx, cy, radius, start + frac)
        path = None if frac >= 1 else (
            f"M{cx},{cy} L{x0},{y0} A{radius},{radius} 0 {1 if frac > 0.5 else 0} 1 {x1},{y1} Z")
        slices.append({"key": key, "count": count, "pct": round(100 * frac, 1), "path": path})
        start += frac
    return {
        "type": object_type, "label": label, "size": size, "cx": cx, "cy": cy, "r": radius,
        "inner": round(radius * 0.55, 2), "total": total, "slices": slices,
        "legend": [(k, v, round(100 * v / total, 1) if total else 0) for k, v in counts.items()],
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
    summary_rows = fetch("lifecycle summary", r.lifecycle_summary, default=[])
    summary = summarise(summary_rows)
    runs = fetch("run history", r.run_history, 1, default=[])
    timeline_rows = fetch("lifecycle timeline", r.timeline, TIMELINE_DAYS, default=[])
    tests = fetch("script tests", r.script_tests, default=[])
    if request.args.get("format") == "csv":
        return _report_csv("dashboard", {"Lifecycle summary": summary_rows, "Lifecycle timeline": timeline_rows,
                                         "Latest collection run": runs, "Script tests": tests})
    timeline = timeline_chart(timeline_rows)
    return render_template(
        "dashboard.html",
        summary=summary,
        pies=[pie_chart(summary_rows, t, label) for t, label in PIE_TYPES],
        latest_run=runs[0] if runs else None,
        timeline=timeline,
        tests=test_totals(tests),
        test_rows=tests,
    )


@bp.route("/work-queue")
def work_queue():
    r = repo()
    summary = fetch("lifecycle summary", r.lifecycle_summary)
    history = fetch("stage activity and deletion audits", r.stage_activity, WORK_QUEUE_LIMIT)
    activity = None
    if history is not None:
        activity = {stage: [] for stage in lc.STAGES}
        for event in history:
            activity[event["ToStage"]].append(event)
    runs = fetch("collection runs", r.run_history, WORK_QUEUE_LIMIT)
    stage_run_rows = fetch("stage process runs", r.stage_runs, WORK_QUEUE_LIMIT)
    stage_runs = None
    if stage_run_rows is not None:
        stage_runs = {stage: [] for stage in lc.STAGES}
        for run in stage_run_rows:
            stage_runs.setdefault(run["Stage"], []).append(run)
    diagnostics = fetch("scan warnings", r.scan_diagnostics, WORK_QUEUE_LIMIT)
    exceptions = fetch("archive exceptions", r.archive_exceptions, WORK_QUEUE_LIMIT)
    protected = fetch("protected objects", r.objects,
                      ObjectQuery(protected=True, sort="stage", direction="asc", page_size=WORK_QUEUE_LIMIT))
    if request.args.get("format") == "csv":
        return _report_csv("work-queue", {
            "Lifecycle summary": summary, "Stage activity and deletion audits": history, "Collection runs": runs,
            "Stage process runs": stage_run_rows, "Scan warnings": diagnostics, "Archive exceptions": exceptions,
            "Protected objects": protected.rows if protected else None,
        })
    return render_template(
        "work_queue.html", stages=summarise(summary)["stages"] if summary is not None else None,
        activity=activity, runs=runs, stage_runs=stage_runs, diagnostics=diagnostics, exceptions=exceptions,
        protected=protected, limit=WORK_QUEUE_LIMIT,
    )


@bp.route("/discovery")
def discovery():
    r = repo()
    rules = fetch("discovery rules", r.rules, default=[])
    runs = fetch("run history", r.run_history, 50, default=[])
    if request.args.get("format") == "csv":
        return _report_csv("discovery", {"Rules": rules, "Run history": runs})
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
    if request.args.get("format") == "csv":
        return _report_csv("rule-objects", {"Objects": page.rows if page else None})
    return render_template("rule.html", rule=rule, page=page, query=q)


def _query_from_args() -> ObjectQuery:
    a = request.args
    return ObjectQuery(
        stage=a.get("stage"),
        object_type=a.get("type"),
        rule=a.get("rule"),
        search=a.get("q"),
        protected=a.get("protected", ""),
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
    if request.args.get("format") == "csv":
        return _report_csv("objects", {"Objects": page.rows if page else None})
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
    if request.args.get("format") == "csv":
        return _report_csv("object-detail", {"Object": [obj], "History": history})
    return render_template("object_detail.html", obj=obj, history=history,
                           actions=lc.allowed_actions(obj.get("LifecycleStage"), bool(obj.get("IsProtected"))),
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
    protected = bool(obj.get("IsProtected"))
    action = lc.resolve_action(obj.get("LifecycleStage"), action_name, protected)
    if action is None and protected and action_name in lc.BLOCKED_WHEN_PROTECTED:
        flash(f"'{action_name}' was refused: this object is Protected (its ConfigMgr comment/description "
              f"contains {lc.PROTECTION_MARKER}). Remove the marker in ConfigMgr and re-run discovery first.", "error")
        return redirect(target, code=303)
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


def _csv_download(filename, header, rows):
    buf = io.StringIO()
    writer = csv.writer(buf, lineterminator="\r\n")
    writer.writerow(header)
    writer.writerows([_csv_cell(value) for value in row] for row in rows)
    return Response(
        "\ufeff" + buf.getvalue(),
        mimetype="text/csv",
        headers={"Content-Disposition": f'attachment; filename="{filename}"', "Cache-Control": "no-store"},
    )


def _report_csv(name, sections):
    if g.get("data_issues"):
        return Response("Some report data is unavailable; CSV was not generated.\r\n",
                        status=503, mimetype="text/plain")
    filename = f"{name}-{datetime.now(timezone.utc):%Y%m%d}.csv"
    if len(sections) == 1:
        rows = next(iter(sections.values())) or []
        columns = list(dict.fromkeys(key for row in rows for key in row)) or ["ObjectKey"]
        return _csv_download(filename, columns, ([row.get(key) for key in columns] for row in rows))
    records = ((section, index, field, value)
               for section, rows in sections.items() for index, row in enumerate(rows or (), 1)
               for field, value in row.items())
    return _csv_download(filename, ("Section", "Record", "Field", "Value"), records)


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
    def values(r):
        return [r.get(src) for _, src in aliases] + [
            r.get(c) if c != "DeletionScript" else lc.deletion_script(r.get("ObjectType"), r.get("RuleNames"))
            for c in BASE_CSV_COLUMNS]

    safe_name = "".join(ch for ch in (group or "all") if ch.isalnum()) or "all"
    return _csv_download(f"archived-{safe_name}-{datetime.now():%Y%m%d}.csv", header, (values(r) for r in rows))


@bp.route("/branding/<filename>")
def branding(filename):
    if filename != "theme.css":
        abort(404)
    return send_from_directory(Path(current_app.root_path).parent / "SCCM", filename)


def _deletion_plan(rows, today: date):
    horizon = today + timedelta(days=DELETION_PLAN_DAYS)
    planned, protected, undated = [], 0, 0
    for row in rows:
        if row.get("IsProtected"):
            protected += 1
            continue
        archived = row.get("LastArchivedUtc")
        if archived is None:
            undated += 1
            continue
        archive_date = (archived.astimezone(timezone.utc) if archived.tzinfo else archived).date()
        due = archive_date + timedelta(days=DELETION_PLAN_DAYS)
        if due <= horizon:
            planned.append(dict(row, DueDate=due, DueStatus="Overdue" if due < today else
                                "Due today" if due == today else "Upcoming"))
    planned.sort(key=lambda row: (row["DueDate"], row["ObjectKey"]))
    return planned, protected, undated


@bp.route("/deletion-plan")
@bp.route("/deletion-plan/export.csv", endpoint="deletion_plan_export")
def deletion_plan():
    export = request.endpoint == "main.deletion_plan_export"
    rows = fetch("deletion plan", repo().archived_objects)
    if rows is None:
        if export:
            return Response("The deletion plan is unavailable.\r\n", status=503, mimetype="text/plain")
        return render_template("deletion_plan.html", plan=None, days=DELETION_PLAN_DAYS), 503
    today = datetime.now(timezone.utc).date()
    plan, protected, undated = _deletion_plan(rows, today)
    if export:
        header = ("ObjectKey", "ObjectType", "ObjectId", "ObjectName", "SiteCode", "LastArchivedUtc",
                  "DueDate", "DueStatus", "SizeBytes")
        return _csv_download(f"deletion-plan-{today}.csv", header, ([r.get(c) for c in header] for r in plan))
    return render_template("deletion_plan.html", plan=plan, days=DELETION_PLAN_DAYS, protected=protected,
                           undated=undated, through=today + timedelta(days=DELETION_PLAN_DAYS))


@bp.route("/deletion")
def deletion():
    rows = fetch("deleted objects", repo().deleted_objects, default=[])
    if request.args.get("format") == "csv":
        return _report_csv("deletion", {"Deleted objects": rows})
    by_type = _group_by_type(rows)
    return render_template("deletion.html", rows=rows, by_type=by_type, total=len(rows), total_size=_sum_size(rows),
                           max_type=max((len(v["rows"]) for v in by_type.values()), default=0))


@bp.route("/testing")
def testing():
    rows = fetch("script tests", repo().script_tests, default=[])
    if request.args.get("format") == "csv":
        return _report_csv("testing", {"Script tests": rows})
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
