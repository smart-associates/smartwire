#!/usr/bin/env python3
"""Create SMARTWIRE_DEV and load the SWDIFF_* corpus on each test system.

Idempotent: it drops and re-creates each table of the run. All statements are
short (the 7.2 lab appliance restarts when a client closes mid-query).

  setup.py [--systems a,b] [--prefix SWDIFF_XXXXXX_] [--drop]

Each run has its own prefix (#693), so two runs at once never share a table.
Without --prefix a load makes a new one and prints it. --drop needs the
prefix of the run it removes, and it never drops another run's tables.
--drop never drops the database.
"""
import argparse
import json
import os
import sys

import swdiff_common as C


def create_db(system, cfg, cur_sys):
    # Same name as resolve_database uses, so setup and drop agree.
    want = C.wanted_database(system, cfg)
    if C.scalar(cur_sys, "SELECT COUNT(*) FROM _V_DATABASE WHERE DATABASE = '%s'" % want):
        return "exists"
    try:
        cur_sys.execute("CREATE DATABASE %s" % want)
        return "created"
    except Exception as e:  # permission denied: use the fallback database
        # Not fatal: resolve_database then falls back and prints a NOTE.
        return "not created (%s)" % str(e).strip().splitlines()[0][:120]


def grant(cur, who):
    for sql in ("GRANT ALL ON TABLE TO %s" % who,
                "GRANT CREATE TABLE, CREATE VIEW, CREATE SEQUENCE, CREATE EXTERNAL TABLE TO %s" % who):
        try:
            cur.execute(sql)
        except Exception as e:
            print("    grant to %s refused: %s" % (who, str(e).strip().splitlines()[0][:100]))
            return False
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--systems")
    ap.add_argument("--prefix")
    ap.add_argument("--drop", action="store_true")
    a = ap.parse_args()
    if a.drop and not a.prefix:
        sys.exit("--drop needs --prefix: it removes the tables of one run only")
    prefix = a.prefix or C.new_prefix()
    cfg = C.load_config()
    with open(os.path.join(C.HERE, "corpus.json"), encoding="utf-8") as f:
        base = json.load(f)
    corpus = C.apply_prefix(base, prefix)
    print("table prefix: %s" % prefix)
    rc = 0
    for s in C.systems(cfg, a.systems.split(",") if a.systems else None):
        print("== %s" % s["name"])
        try:
            if not a.drop:
                c0 = C.connect(s, s["database"])
                try:
                    print("  database:", create_db(s, cfg, c0.cursor()))
                finally:
                    c0.close()
            db, note = C.resolve_database(s, cfg)
            if note:
                print("  NOTE:", note)
            conn = C.connect(s, db)
            try:
                cur = conn.cursor()
                if not a.drop and C.scalar(cur, "SELECT CURRENT_USER") != "ADAM":
                    grant(cur, "ADAM") if C.scalar(cur, "SELECT COUNT(*) FROM _V_USER WHERE USERNAME = 'ADAM'") else None
                if a.drop:
                    drop_tables(cur, corpus)
                else:
                    load_tables(cur, corpus)
                if a.drop:
                    print("  dropped %d tables with prefix %s in %s" % (len(corpus["tables"]), prefix, db))
                    continue
                # Verify the load on the server side (row counts, char lengths).
                # Counts are keyed by the base name; the table has the prefix.
                counts = {b["name"]: C.scalar(cur, "SELECT COUNT(*) FROM %s" % t["name"])
                          for b, t in zip(base["tables"], corpus["tables"])}
                bad = {k: v for k, v in counts.items()
                       if v != (1024 if k == "SWDIFF_MANY" else len(t_rows(base, k)))}
                lens = verify_lengths(cur, base, prefix)
                if bad or lens:
                    rc = 1
                    print("  LOAD CHECK FAILED: counts %s lengths %s" % (bad, lens))
                else:
                    print("  loaded %d tables in %s with prefix %s, load check OK" % (len(counts), db, prefix))
            finally:
                conn.close()
        except Exception as e:
            rc = 1
            print("  ERROR: %s: %s" % (type(e).__name__, str(e).strip()[:200]))
    sys.exit(rc)


def drop_tables(cur, corpus):
    for t in corpus["tables"]:
        cur.execute("DROP TABLE %s IF EXISTS" % t["name"])


def load_tables(cur, corpus):
    """Drop, create and fill each table of this run. Missing tables are fine.

    DROP ... IF EXISTS runs first, so a database without the run's tables
    loads cleanly (#693).
    """
    for t in corpus["tables"]:
        cur.execute("DROP TABLE %s IF EXISTS" % t["name"])
        cur.execute(t["ddl"])
        for ins in t["inserts"]:
            try:
                cur.execute(ins)
            except Exception:
                print("  failed statement: %s" % ins[:300])
                raise


def t_rows(corpus, name):
    return [t for t in corpus["tables"] if t["name"] == name][0]["inserts"]


def verify_lengths(cur, corpus, prefix):
    """Server-side LENGTH() of each text value must equal the expected length."""
    bad = []
    for case in corpus["cases"]:
        base_name = case["id"].replace("select_", "").upper()
        if base_name not in ("SWDIFF_TXT", "SWDIFF_NTXT"):
            continue
        tname = base_name.replace(C.BASE_PREFIX, prefix, 1)
        cols = case["sql"].split("SELECT ID, ")[1].split(" FROM")[0].split(", ")
        cur.execute("SELECT ID, %s FROM %s ORDER BY ID" % (
            ", ".join("LENGTH(%s)" % c for c in cols), tname))
        got = [list(r) for r in cur.fetchall()]
        for g, e in zip(got, case["expected"]["rows"]):
            for gl, ev in zip(g[1:], e[1:]):
                want = None if ev is None else len(ev)
                # CHAR/NCHAR LENGTH() ignores trailing pad blanks on NPS.
                if gl is not None and want is not None and int(gl) not in (want, len(ev.rstrip(" "))):
                    bad.append("%s id %s: length %s, want %s" % (tname, g[0], gl, want))
    return bad


if __name__ == "__main__":
    main()
