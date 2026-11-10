"""Live: session settings and query_timeout on real appliances (#102).

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480), SMARTWIRE_LIVE_DATABASE
(default SYSTEM), SMARTWIRE_LIVE_USER, SMARTWIRE_LIVE_PASSWORD or
SMARTWIRE_LIVE_KERBEROS=1. With SMARTWIRE_RELEASE_RUN=1 a missing host list
is a failure, never a silent skip (docs/session-settings.md section 8).
Run: python3 test/session_settings_102_live.py
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

# One value for each active 'set' row, and the text that SHOW must give.
VALUES = {
    "time_zone": ("Europe/Warsaw", "europe/warsaw"),
    "client_application_name": ("SW102 x'y\\z", "sw102 x'y\\z"),
    "client_workstation_name": ("ws-102", "ws-102"),
    "client_user_id": ("uid-102", "uid-102"),
    "client_accounting_string": ("acct-102", "acct-102"),
    "priority": ("LOW", None),
    "inlist_threshold": ("7", "7"),
    "show_deleted_records": ("on", ("on", "true")),
    "serializable": ("on", ("on", "true")),
    "max_query_restarts": ("3", "3"),
    "enable_hashjoin": ("off", ("off", "false")),
    "enable_mergejoin": ("off", ("off", "false")),
    "enable_nestloop": ("off", ("off", "false")),
    "enable_seqscan": ("off", ("off", "false")),
    "enable_jit_stats": ("off", ("off", "false")),
    "enable_jit_join": ("off", ("off", "false")),
    "enable_factrel_planner": ("off", ("off", "false")),
    "factrel_size_threshold": ("2e8", ("2e+08", "200000000")),
}
SLOW = ("SELECT count(*) FROM _v_obj_relation a, _v_obj_relation b, "
        "_v_obj_relation c, _v_obj_relation d")


def _connect(host, **kw):
    args = dict(host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SYSTEM"),
                user=os.environ["SMARTWIRE_LIVE_USER"], logLevel=40)
    if os.environ.get("SMARTWIRE_LIVE_KERBEROS") == "1":
        args["kerberos"] = True
    else:
        args["password"] = os.environ["SMARTWIRE_LIVE_PASSWORD"]
    args.update(kw)
    return smartwire.connect(**args)


def check_every_active_row(host):
    catalog = smartwire.session.load_catalog()
    active = sorted({r["name"] for r in catalog.values()
                     if r["is_active"] and r["apply"] == "set"})
    assert sorted(VALUES) == active, "VALUES must cover every active row"
    c = _connect(host, session={k: v[0] for k, v in VALUES.items()})
    cur = c.cursor()
    for name in active:
        row = catalog[name]
        want = VALUES[name][1]
        if row["show"] is None:
            print("  %-26s applied (no SHOW)" % name)
            continue
        cur.execute("SHOW " + row["show"])
        notice = " ".join(cur.notices)
        wants = want if isinstance(want, tuple) else (want,)
        assert any(w in notice.lower() for w in wants), (name, notice)
        print("  %-26s %s" % (name, notice))
    c.close()


def check_priority_above_limit(host):
    try:
        _connect(host, session={"priority": "HIGH"})
    except smartwire.ProgrammingError as exc:
        assert "session setting 'priority' failed" in str(exc), exc
        assert "priority limit" in str(exc), exc
        print("  priority HIGH refused: %s" % exc)
        return
    raise AssertionError("priority HIGH connected; the user limit is not hit")


def check_query_timeout(host):
    c = _connect(host, session={"query_timeout": 2})
    cur = c.cursor()
    t = time.time()
    try:
        cur.execute(SLOW)
        raise AssertionError("the slow query finished: %r" % (cur.fetchall(),))
    except smartwire.QueryTimeoutError as exc:
        took = time.time() - t
        print("  timeout after %.1f s: %s" % (took, exc))
        assert 1.5 < took < 15, took
    cur.execute("SELECT 1")
    rows = cur.fetchall()
    assert [list(r) for r in rows] == [[1]], rows
    print("  SELECT 1 after the timeout: %r" % (rows,))
    c.close()


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h.strip()]
    if not hosts:
        print("SKIP session_settings_102_live: SMARTWIRE_LIVE_HOSTS is not set")
        return 1 if os.environ.get("SMARTWIRE_RELEASE_RUN") == "1" else 0
    failed = 0
    for host in hosts:
        for check in (check_every_active_row, check_priority_above_limit,
                      check_query_timeout):
            print("%s %s" % (check.__name__, host))
            try:
                check(host)
                print("PASS")
            except Exception as exc:
                failed += 1
                print("FAIL %r" % (exc,))
    print("%d failed" % failed)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
