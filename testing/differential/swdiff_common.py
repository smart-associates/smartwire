"""Shared helpers: test-system config and the Python-driver connection.

Systems come ONLY from the untracked file testing/systems.local.json or
from the path in the environment variable SMARTWIRE_TEST_SYSTEMS. Never
print a password or a host: report systems by name.
"""
import json
import os
import stat
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
DEFAULT_CONFIG = os.path.join(REPO, "testing", "systems.local.json")
sys.path.insert(0, os.path.join(REPO, "smartwire-drivers", "smartwire-python", "driver-src"))


def load_config():
    path = os.environ.get("SMARTWIRE_TEST_SYSTEMS", DEFAULT_CONFIG)
    if not os.path.exists(path):
        sys.exit("no test-system config: create %s (see testing/systems.example.json)" % path)
    mode = stat.S_IMODE(os.stat(path).st_mode)
    if mode & 0o077:
        sys.exit("%s must be mode 0600 (it holds passwords)" % path)
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def systems(cfg, names=None):
    out = [s for s in cfg["systems"] if not names or s["name"] in names]
    if names:
        missing = set(names) - {s["name"] for s in out}
        if missing:
            sys.exit("unknown system(s): %s" % ", ".join(sorted(missing)))
    return out


def connect(system, database):
    import smartwire
    conn = smartwire.connect(user=system["user"], password=system["password"],
                             host=system["host"], port=int(system.get("port", 5480)),
                             database=database, timeout=60)
    conn.autocommit = True
    return conn


def scalar(cur, sql, params=None):
    cur.execute(sql, params) if params else cur.execute(sql)
    row = cur.fetchone()
    return row[0] if row else None


def wanted_database(system, cfg):
    """The database name the run wants: system, then policy, then SMARTWIRE_DEV.

    setup.py creates this name and resolve_database looks for it. Both must
    use this one function, or setup and drop act on different databases.
    """
    return (system.get("test_database") or cfg.get("policy", {}).get("test_database")
            or "SMARTWIRE_DEV").upper()


def resolve_database(system, cfg):
    """The database the SWDIFF_* tables live in.

    policy.test_database (default SMARTWIRE_DEV) when it exists on the system,
    else the system's own "database" (a login that may not create databases).
    Returns (database, note).
    """
    want = wanted_database(system, cfg)
    conn = connect(system, system["database"])
    try:
        cur = conn.cursor()
        n = scalar(cur, "SELECT COUNT(*) FROM _V_DATABASE WHERE DATABASE = '%s'" % want)
    finally:
        conn.close()
    if n:
        return want, None
    return system["database"].upper(), "%s missing; using %s" % (want, system["database"].upper())
