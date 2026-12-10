"""Shared helpers: test-system config and the Python-driver connection.

Systems come ONLY from the untracked file testing/systems.local.json or
from the path in the environment variable SMARTWIRE_TEST_SYSTEMS. Never
print a password or a host: report systems by name.
"""
import copy
import json
import os
import random
import stat
import string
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
    fallback = system["database"].upper()
    if not n:
        return fallback, "%s missing; using %s" % (want, fallback)
    # The database exists, but the login may not open it. Probe it, so that
    # setup does not fail later with a bare error. A failed probe falls back
    # and the NOTE gives the reason (#693).
    try:
        probe = connect(system, want)
        probe.close()
    except Exception as e:
        reason = (str(e).strip().splitlines() or [type(e).__name__])[0][:120]
        return fallback, "%s exists but cannot be opened (%s); using %s" % (want, reason, fallback)
    return want, None


BASE_PREFIX = "SWDIFF_"


def new_prefix():
    """A fresh table prefix for one run, such as SWDIFF_K3J9QZ_.

    Two runs at once use two prefixes, so their tables never collide (#693).
    The random source is the OS source, so two runs do not repeat a prefix.
    """
    rnd = random.SystemRandom()
    return BASE_PREFIX + "".join(rnd.choice(string.ascii_uppercase + string.digits)
                                 for _ in range(6)) + "_"


def apply_prefix(corpus, prefix):
    """A copy of the corpus with every SWDIFF_ table name replaced by prefix.

    Only the table names in the table DDL, the inserts and the case SQL change.
    The expected values and the case ids do not change, so compare.py does not
    need the prefix.
    """
    out = copy.deepcopy(corpus)
    for t in out["tables"]:
        t["name"] = t["name"].replace(BASE_PREFIX, prefix, 1)
        t["ddl"] = t["ddl"].replace(BASE_PREFIX, prefix)
        t["inserts"] = [i.replace(BASE_PREFIX, prefix) for i in t["inserts"]]
    for case in out["cases"]:
        case["sql"] = case["sql"].replace(BASE_PREFIX, prefix)
    return out


def table_names(corpus, prefix):
    """The table names of one run, in corpus order."""
    return [t["name"].replace(BASE_PREFIX, prefix, 1) for t in corpus["tables"]]
