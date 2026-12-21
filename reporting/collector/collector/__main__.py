"""CLI entry point: python -m collector {discover|import-tests|archive|retire|delete}."""
from __future__ import annotations

import argparse
import logging
import sys
from pathlib import Path

from .config import load_settings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m collector",
                                     description="ConfigMgr housekeeping data collector.")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("discover", help="Run discovery rules against the ConfigMgr DB (read-only) and reconcile.")

    p_imp = sub.add_parser("import-tests", help="Import Pester results JSON into hk.ScriptTestResult.")
    p_imp.add_argument("path", nargs="?", type=Path, default=None,
                       help="Results JSON (default: <repo>\\tests\\results\\latest.json).")

    p_arc = sub.add_parser("archive", help="Capture a metadata snapshot and transition an object to Archived.")
    p_arc.add_argument("object_key", nargs="?", default=None,
                       help="'<ObjectType>:<ObjectId>', e.g. Package:CAS0000A. Omit with --all.")
    p_arc.add_argument("--all", action="store_true",
                       help="Archive every UnderReview object that is not Protected.")
    p_arc.add_argument("--dry-run", action="store_true", help="With --all, only list the objects that would be archived.")
    p_arc.add_argument("--actor", required=True, help="Who is archiving (recorded in the lifecycle event).")
    p_arc.add_argument("--notes", default=None)
    p_arc.add_argument("--review-first", action="store_true",
                       help="If the object is Discovered, move it to UnderReview first.")
    p_arc.add_argument("--allow-missing", action="store_true",
                       help="Archive even if the object is no longer found in ConfigMgr.")
    p_arc.add_argument("--no-rename", action="store_true",
                       help="Do not add the RETIRED_ prefix to the object's name in ConfigMgr after archiving.")

    p_ret = sub.add_parser("retire", help="Add the RETIRED_ prefix in ConfigMgr to Archived objects not yet renamed "
                                          "(e.g. objects archived from the reporting site).")
    p_ret.add_argument("--object", dest="object_key", default=None,
                       help="Only this Archived object ('<ObjectType>:<ObjectId>').")
    p_ret.add_argument("--actor", default=None, help="Recorded in the stage process run (default: HK_ACTOR).")

    p_del = sub.add_parser("delete", help="Delete from ConfigMgr every Archived object that is not Protected and "
                                          "whose deletion date (archive date + 30 days) has passed.")
    p_del.add_argument("--actor", default=None, help="Recorded in the lifecycle event (default: HK_ACTOR).")
    p_del.add_argument("--dry-run", action="store_true", help="Only list the objects that would be deleted.")
    p_del.add_argument("--retention-days", type=int, default=None, metavar="N",
                       help="Override the 30-day retention (e.g. 0 = everything archived is due; for testing).")

    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args(argv)
    if args.command == "archive":
        if args.all == bool(args.object_key):
            parser.error("archive needs either an object key or --all (not both)")
        if args.dry_run and not args.all:
            parser.error("--dry-run is only valid with --all")
        if args.all and args.review_first:
            parser.error("--review-first cannot be used with --all: only UnderReview objects are archived")

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)-7s %(message)s", stream=sys.stdout)
    settings = load_settings()

    if args.command == "discover":
        from .discover import run_discover
        return run_discover(settings)
    if args.command == "import-tests":
        from .import_tests import run_import_tests
        return run_import_tests(settings, args.path)
    if args.command == "archive" and args.all:
        from .archive import run_archive_all
        return run_archive_all(settings, args.actor, args.notes, allow_missing=args.allow_missing,
                               rename=not args.no_rename, dry_run=args.dry_run)
    if args.command == "archive":
        from .archive import run_archive
        return run_archive(settings, args.object_key, args.actor, args.notes,
                           review_first=args.review_first, allow_missing=args.allow_missing,
                           rename=not args.no_rename)
    if args.command == "retire":
        from .retire import run_retire
        return run_retire(settings, args.actor or settings.actor, args.object_key)
    if args.command == "delete":
        if args.retention_days is not None and not 0 <= args.retention_days <= 3650:
            parser.error("--retention-days must be between 0 and 3650")
        from .delete import run_delete
        return run_delete(settings, args.actor or settings.actor, dry_run=args.dry_run,
                          retention_days=args.retention_days)
    parser.error("unknown command")
    return 2


if __name__ == "__main__":
    sys.exit(main())
