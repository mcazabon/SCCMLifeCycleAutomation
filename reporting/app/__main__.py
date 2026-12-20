"""Serve the site with waitress: ``python -m app`` (run from reporting\\)."""
from __future__ import annotations

import logging
import os


def main() -> None:
    from waitress import serve

    from . import create_app

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    host = os.environ.get("HK_HOST", "127.0.0.1")
    port = int(os.environ.get("HK_PORT", "5080"))
    repository = None
    if os.environ.get("HK_DEMO") == "1":
        from .demo import DemoRepository

        repository = DemoRepository()
        logging.getLogger(__name__).warning("HK_DEMO=1: serving in-memory sample data, not the database.")
    app = create_app(repository=repository)
    if host not in ("127.0.0.1", "localhost", "::1"):
        logging.getLogger(__name__).warning(
            "Binding to %s exposes the site beyond this machine; there is no authentication layer.", host)
    logging.getLogger(__name__).info("SCCM Lifecycle Automation site on http://%s:%s/", host, port)
    serve(app, host=host, port=port, threads=8, ident="hk-reporting")


if __name__ == "__main__":
    main()
