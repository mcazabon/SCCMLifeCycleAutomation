"""ConfigMgr housekeeping collector.

Runs the repository's discovery rules ("SQL Queries\\*.sql") read-only against the
ConfigMgr site database and records results in the ConfigMgrHousekeeping
reporting database (schema hk). See reporting\\database\\CONTRACT.md.
"""

__version__ = "1.0.0"
