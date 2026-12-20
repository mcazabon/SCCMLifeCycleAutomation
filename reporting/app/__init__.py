"""SCCM Lifecycle Automation reporting site (Flask app factory)."""
from __future__ import annotations

import hmac
import os
import secrets
from datetime import date, datetime

from flask import Flask, abort, render_template, request, session
from markupsafe import Markup

from .config import ENVIRONMENTS, load_config
from .lifecycle import STAGE_LABELS

__all__ = ["create_app"]


def create_app(config: dict | None = None, repository=None, repositories: dict | None = None) -> Flask:
    """``repository`` serves the default environment; ``repositories`` maps DEV/UAT/PROD to repositories."""
    app = Flask(__name__)
    app.config.update(load_config())
    if config:
        app.config.update(config)
    app.debug = False

    if repositories is None:
        if repository is not None:
            repositories = {app.config["HK_DEFAULT_ENV"]: repository}
        else:
            from .data import SqlRepository

            timeout = app.config.get("HK_DB_TIMEOUT", 5)
            repositories = {env: SqlRepository(conn, timeout) for env, conn in app.config["HK_ENV_CONNS"].items()}
    unknown = set(repositories) - set(ENVIRONMENTS)
    if unknown or not repositories:
        raise ValueError(f"Repositories must be keyed by {', '.join(ENVIRONMENTS)}; got {sorted(repositories)}.")
    from .data import ReadOnlyRepository

    default_env = app.config["HK_DEFAULT_ENV"]
    if default_env not in repositories:
        raise ValueError(f"The default environment {default_env} has no repository.")
    app.extensions["hk_repos"] = {
        env: repositories[env] if env == default_env else ReadOnlyRepository(repositories[env], env)
        for env in ENVIRONMENTS if env in repositories}

    _register_csrf(app)
    _register_filters(app)
    _register_security_headers(app)

    from .views import bp

    app.register_blueprint(bp)

    @app.errorhandler(400)
    def bad_request(err):
        return render_template("error.html", code=400, message=getattr(err, "description", "Bad request")), 400

    @app.errorhandler(404)
    def not_found(err):
        return render_template("error.html", code=404, message="The page or object was not found."), 404

    @app.errorhandler(405)
    def not_allowed(err):
        return render_template("error.html", code=405, message="Method not allowed."), 405

    return app


def _register_csrf(app: Flask) -> None:
    def csrf_token() -> str:
        token = session.get("_csrf")
        if not token:
            token = secrets.token_urlsafe(32)
            session["_csrf"] = token
        return token

    @app.before_request
    def check_csrf():
        if request.method in ("POST", "PUT", "PATCH", "DELETE"):
            expected = session.get("_csrf")
            supplied = request.form.get("csrf_token", "") or request.headers.get("X-CSRF-Token", "")
            if not expected or not supplied or not hmac.compare_digest(str(expected), str(supplied)):
                abort(400, description="The form has expired or the security token is invalid. Reload the page and try again.")

    app.jinja_env.globals["csrf_token"] = csrf_token


def _register_security_headers(app: Flask) -> None:
    @app.after_request
    def headers(resp):
        resp.headers.setdefault(
            "Content-Security-Policy",
            "default-src 'self'; script-src 'none'; style-src 'self' 'unsafe-inline'; "
            "img-src 'self' data:; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
        )
        resp.headers.setdefault("X-Content-Type-Options", "nosniff")
        resp.headers.setdefault("X-Frame-Options", "DENY")
        resp.headers.setdefault("Referrer-Policy", "same-origin")
        if request.method == "POST" or request.endpoint in ("main.object_detail",):
            resp.headers.setdefault("Cache-Control", "no-store")
        return resp


def format_bytes(value) -> str:
    if value is None or value == "":
        return "—"
    try:
        size = float(value)
    except (TypeError, ValueError):
        return str(value)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(size) < 1024 or unit == "TB":
            return f"{size:,.0f} {unit}" if unit == "B" else f"{size:,.1f} {unit}"
        size /= 1024
    return f"{size:,.1f} TB"


def format_dt(value, fmt: str = "%Y-%m-%d %H:%M") -> str:
    if value is None or value == "":
        return "—"
    if isinstance(value, datetime):
        return value.strftime(fmt)
    if isinstance(value, date):
        return value.strftime("%Y-%m-%d")
    return str(value)


def format_number(value) -> str:
    if value is None or value == "":
        return "—"
    try:
        return f"{int(value):,}"
    except (TypeError, ValueError):
        return str(value)


def format_duration(seconds) -> str:
    if seconds is None:
        return "—"
    try:
        seconds = int(seconds)
    except (TypeError, ValueError):
        return str(seconds)
    if seconds < 60:
        return f"{seconds}s"
    minutes, sec = divmod(seconds, 60)
    if minutes < 60:
        return f"{minutes}m {sec:02d}s"
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h {minutes:02d}m"


def status_class(value) -> str:
    v = str(value or "").lower()
    if v in ("succeeded", "success", "completed", "ok", "passed"):
        return "ok"
    if v in ("failed", "error", "failure"):
        return "bad"
    if v in ("running", "inprogress", "in progress", "started"):
        return "info"
    if v in ("partial", "partiallysucceeded", "completedwitherrors", "warning", "partialsuccess"):
        return "warn"
    return "muted"


def _register_filters(app: Flask) -> None:
    app.jinja_env.filters.update(
        bytes=format_bytes,
        dt=format_dt,
        num=format_number,
        duration=format_duration,
        status_class=status_class,
        stage_label=lambda s: STAGE_LABELS.get(s, s or "—"),
        stage_class=lambda s: "stage-" + "".join(ch for ch in str(s or "unknown").lower() if ch.isalnum()),
    )
    app.jinja_env.globals["Markup"] = Markup
    app.jinja_env.globals["env_user"] = os.environ.get("USERNAME", "")
