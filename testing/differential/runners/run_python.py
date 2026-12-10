#!/usr/bin/env python3
"""Differential runner for smartwire-python (driver-src).

usage: run_python.py TARGET_JSON CORPUS_JSON  -> result JSON on stdout

The runner converts each NATIVE value to the canonical text form
(README.md, "Canonical values"). It never looks at the expected values and
never repairs a driver value: a wrong type or text stays wrong.
"""
import datetime
import decimal
import json
import os
import sys

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
sys.path.insert(0, os.path.join(REPO, "smartwire-drivers", "smartwire-python", "driver-src"))
import smartwire  # noqa: E402


def canon(v):
    if v is None:
        return None
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, decimal.Decimal):
        return format(v, "f")
    if isinstance(v, float):
        return repr(v)
    if isinstance(v, datetime.datetime):
        s = "%04d-%02d-%02d %02d:%02d:%02d" % (v.year, v.month, v.day, v.hour, v.minute, v.second)
        if v.microsecond:
            s += ".%06d" % v.microsecond
        if v.utcoffset() is not None:
            s += _off(v.utcoffset())
        return s
    if isinstance(v, datetime.date):
        return "%04d-%02d-%02d" % (v.year, v.month, v.day)
    if isinstance(v, datetime.time):
        s = "%02d:%02d:%02d" % (v.hour, v.minute, v.second)
        if v.microsecond:
            s += ".%06d" % v.microsecond
        if v.utcoffset() is not None:
            s += _off(v.utcoffset())
        return s
    if isinstance(v, datetime.timedelta):
        us = (v.days * 86400 + v.seconds) * 1000000 + v.microseconds
        sign = "-" if us < 0 else ""
        us = abs(us)
        d, rem = divmod(us, 86400 * 1000000)
        h, rem = divmod(rem, 3600 * 1000000)
        m, rem = divmod(rem, 60 * 1000000)
        s, f = divmod(rem, 1000000)
        return "%s%d days %s%02d:%02d:%02d.%06d" % (sign, d, sign, h, m, s, f)
    if isinstance(v, (bytes, bytearray, memoryview)):
        return bytes(v).hex()
    if isinstance(v, str):
        return v
    return "<%s>%s" % (type(v).__name__, v)


def _off(td):
    secs = int(td.total_seconds())
    sign = "+" if secs >= 0 else "-"
    secs = abs(secs)
    return "%s%02d:%02d" % (sign, secs // 3600, secs % 3600 // 60)


def param(p):
    t, v = p["type"], p["value"]
    if v is None:
        return None
    if t.startswith("int"):
        return int(v)
    if t == "numeric":
        return decimal.Decimal(v)
    if t.startswith("float"):
        return float(v)
    if t == "bool":
        return v == "true"
    if t == "date":
        return datetime.date.fromisoformat(v)
    if t == "timestamp":
        return datetime.datetime.fromisoformat(v)
    return v


def err(e):
    return {"error": {"type": type(e).__name__, "sqlstate": getattr(e, "sqlstate", None),
                      "message": str(e)}}


def main():
    with open(sys.argv[1]) as f:
        tgt = json.load(f)
    with open(sys.argv[2], encoding="utf-8") as f:
        corpus = json.load(f)
    out = {"driver": "python", "version": getattr(smartwire, "__version__", None), "cases": {}}
    try:
        # text_values=True: a BC DATE or TIMESTAMP raises DataError in typed
        # mode, because Python cannot hold a BC date. In text mode the server
        # text "0044-03-15 BC" comes back as is, and the corpus expects it.
        # Typed date conversion is therefore not covered by this runner (#693).
        conn = smartwire.connect(user=tgt["user"], password=tgt["password"], host=tgt["host"],
                                 port=int(tgt["port"]), database=tgt["database"], timeout=60,
                                 text_values=True)
        conn.autocommit = True
    except Exception as e:
        out["connect_error"] = err(e)["error"]
        print(json.dumps(out, ensure_ascii=False))
        return
    for case in corpus["cases"]:
        cur = conn.cursor()
        try:
            if case["kind"] == "bind":
                cur.execute(case["sql"], tuple(param(p) for p in case["params"]))
            else:
                cur.execute(case["sql"])
            sets = [[[canon(v) for v in r] for r in cur.fetchall()]]
            if case["kind"] == "multi":
                nextset = getattr(cur, "nextset", None)
                while nextset is not None:
                    try:
                        more = nextset()
                    except Exception as e:  # not supported is a result, not a crash
                        sets.append({"nextset_error": str(e)})
                        break
                    if not more:
                        break
                    sets.append([[canon(v) for v in r] for r in cur.fetchall()])
                out["cases"][case["id"]] = {"resultsets": sets}
            else:
                out["cases"][case["id"]] = {"rows": sets[0]}
        except Exception as e:
            out["cases"][case["id"]] = err(e)
        finally:
            try:
                cur.close()
            except Exception:
                pass
    conn.close()
    print(json.dumps(out, ensure_ascii=False))


if __name__ == "__main__":
    main()
