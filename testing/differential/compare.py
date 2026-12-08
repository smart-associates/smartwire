#!/usr/bin/env python3
"""Compare runner results with the expected canonical values.

usage: compare.py CORPUS_JSON RESULT_JSON... [--json OUT]

Each RESULT_JSON is one runner output with the keys "driver", "system" and
"cases". The report gives per driver and per system: pass, differs (with
the value) and error. Exit code 0 only when every case passes.

Normalisation is per column type (README.md, "Canonical values"). It only
removes differences of notation (for example "1.50" and "1.5" for NUMERIC,
"12:00:00.500000" and "12:00:00.5" for TIME). It never hides a different
value.
"""
import decimal
import json
import re
import struct
import sys

_TIME = re.compile(r"^(\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?$")
_OFF = re.compile(r"^(.*?)([+-])(\d{2})(?::?(\d{2}))?$")
_DATE = re.compile(r"^(\d{4,})-(\d{2})-(\d{2})( BC)?$")
_TS = re.compile(r"^(\d{4,})-(\d{2})-(\d{2})[ T](\S+?)( BC)?$")


class Bad(Exception):
    pass


def _micros(t):
    m = _TIME.match(t)
    if not m:
        raise Bad("not a time: %r" % t)
    h, mi, s, f = m.groups()
    frac = (f or "").ljust(6, "0")
    if len(frac) > 6 and frac[6:].strip("0"):
        raise Bad("sub-microsecond time: %r" % t)
    return ((int(h) * 60 + int(mi)) * 60 + int(s or 0)) * 1000000 + int(frac[:6])


def _date(v):
    m = _DATE.match(v)
    if not m:
        raise Bad("not a date: %r" % v)
    y, mo, d, bc = m.groups()
    return (-int(y) if bc else int(y), int(mo), int(d))


def _interval(v):
    """(months, microseconds): NPS stores an interval as months + time."""
    months, us, rest = 0, 0, v.strip()
    for num, unit in re.findall(r"([+-]?\d+)\s+(years?|mons?|months?|days?)", rest):
        n = int(num)
        if unit.startswith("year"):
            months += 12 * n
        elif unit.startswith("mon"):
            months += n
        else:
            us += n * 86400 * 1000000
    rest = re.sub(r"([+-]?\d+)\s+(years?|mons?|months?|days?)", "", rest).strip()
    if rest:
        sign = -1 if rest.startswith("-") else 1
        us += sign * _micros(rest.lstrip("+-"))
    return (months, us)


def norm(t, v):
    """Canonical comparable form of value v of canonical type t."""
    if v is None:
        return None
    if not isinstance(v, str):
        raise Bad("not a string: %r" % (v,))
    try:
        if t in ("int1", "int2", "int4", "int8"):
            if not re.match(r"^-?\d+$", v):
                raise Bad("not an integer: %r" % v)
            return int(v)
        if t == "numeric":
            return decimal.Decimal(v)
        if t == "float8":
            return float(v)
        if t == "float4":
            return struct.unpack("f", struct.pack("f", float(v)))[0]
        if t == "bool":
            if v not in ("true", "false"):
                raise Bad("not a boolean: %r" % v)
            return v
        if t == "date":
            return _date(v)
        if t == "time":
            return _micros(v)
        if t == "timetz":
            m = _OFF.match(v)
            if not m or not _TIME.match(m.group(1)):
                raise Bad("no zone offset: %r" % v)
            off = (int(m.group(3)) * 60 + int(m.group(4) or 0)) * (1 if m.group(2) == "+" else -1)
            return (_micros(m.group(1)), off)
        if t == "timestamp":
            m = _TS.match(v)
            if not m:
                raise Bad("not a timestamp: %r" % v)
            y, mo, d, tm, bc = m.groups()
            return (_date("%s-%s-%s%s" % (y, mo, d, bc or "")), _micros(tm))
        if t == "interval":
            return _interval(v)
        if t == "bytes":
            if not re.match(r"^[0-9a-fA-F]*$", v) or len(v) % 2:
                raise Bad("not hex: %r" % v[:40])
            return v.lower()
        if t == "text":
            return v
    except (ValueError, decimal.InvalidOperation, OverflowError) as e:
        raise Bad("%s: %r" % (e, v[:60]))
    raise Bad("unknown type %s" % t)


def _rows_equal(types, exp, got, limit=4):
    """None when equal, else a text that names up to `limit` differences."""
    found = []
    for d in _row_diffs(types, exp, got):
        found.append(d)
        if len(found) == limit:
            found.append("...")
            break
    return "; ".join(found) or None


def _row_diffs(types, exp, got):
    if not isinstance(got, list):
        yield "rows is not a list"
        return
    if len(exp) != len(got):
        yield "row count %d, expected %d" % (len(got), len(exp))
        return
    for i, (er, gr) in enumerate(zip(exp, got)):
        if not isinstance(gr, list) or len(gr) != len(er):
            yield "row %d: %d columns, expected %d" % (i + 1, len(gr) if isinstance(gr, list) else -1, len(er))
            continue
        for j, (ev, gv) in enumerate(zip(er, gr)):
            t = types[j] if j < len(types) else "text"
            try:
                ne = norm(t, ev)
            except Bad as e:
                yield "corpus defect row %d col %d: %s" % (i + 1, j + 1, e)
                continue
            try:
                ng = norm(t, gv)
            except Bad as e:
                yield "row %d col %d (%s): %s; expected %r" % (i + 1, j + 1, t, e, _short(ev))
                continue
            if ne != ng:
                yield "row %d col %d (%s): got %r, expected %r" % (
                    i + 1, j + 1, t, _short(gv), _short(ev))


def _short(v, n=80):
    return v if not isinstance(v, str) or len(v) <= n else v[:n - 3] + "..."


def judge(case, got):
    """Return (status, detail). status: pass | differs | error."""
    exp = case["expected"]
    if got is None:
        return "error", "no result (runner skipped the case or crashed)"
    if "error" in exp:
        if "error" not in got:
            return "differs", "no error raised; expected an error with %r" % exp["error"]["message_contains"]
        e = got["error"] or {}
        msg = e.get("message") or ""
        if exp["error"]["message_contains"].lower() not in msg.lower():
            return "differs", "error text %r lacks %r" % (_short(msg), exp["error"]["message_contains"])
        want_state = exp["error"].get("sqlstate")
        if want_state and e.get("sqlstate") != want_state:
            return "differs", "sqlstate %r, expected %r" % (e.get("sqlstate"), want_state)
        return "pass", None
    if "error" in got:
        e = got["error"] or {}
        return "error", "%s: %s" % (e.get("type"), _short((e.get("message") or "").strip(), 200))
    if "resultsets" in exp:
        sets = got.get("resultsets")
        if not isinstance(sets, list):
            return "differs", "no result-set list"
        if len(sets) != len(exp["resultsets"]):
            return "differs", "%d result sets, expected %d" % (len(sets), len(exp["resultsets"]))
        for k, (es, gs) in enumerate(zip(exp["resultsets"], sets)):
            d = _rows_equal(case["types"], es, gs)
            if d:
                return "differs", "result set %d: %s" % (k + 1, d)
        return "pass", None
    d = _rows_equal(case["types"], exp["rows"], got.get("rows"))
    return ("differs", d) if d else ("pass", None)


def compare(corpus, results):
    report = []
    for res in results:
        # The database names what the run really used, after any fallback.
        entry = {"driver": res.get("driver"), "system": res.get("system"),
                 "database": res.get("database"), "pass": 0, "differs": [], "error": [], "notes": res.get("notes") or []}
        if res.get("connect_error"):
            entry["error"].append({"case": "<connect>", "detail": "%s: %s" % (
                res["connect_error"].get("type"), _short(res["connect_error"].get("message") or ""))})
            report.append(entry)
            continue
        cases = res.get("cases") or {}
        for case in corpus["cases"]:
            st, detail = judge(case, cases.get(case["id"]))
            if st == "pass":
                entry["pass"] += 1
            else:
                entry[st].append({"case": case["id"], "detail": detail})
        report.append(entry)
    return report


def render(report, ncases):
    lines = ["%-14s %-10s %-14s %5s %7s %6s" % ("driver", "system", "database", "pass", "differs", "error")]
    for e in report:
        lines.append("%-14s %-10s %-14s %5d %7d %6d" % (e["driver"], e["system"], e.get("database") or "-",
                                                       e["pass"], len(e["differs"]), len(e["error"])))
    for e in report:
        for kind in ("differs", "error"):
            for d in e[kind]:
                lines.append("  [%s/%s] %s %s: %s" % (e["driver"], e["system"], kind.upper(),
                                                      d["case"], d["detail"]))
        for n in e.get("notes", []):
            lines.append("  [%s/%s] NOTE %s" % (e["driver"], e["system"], n))
    lines.append("(%d cases per run)" % ncases)
    return "\n".join(lines)


def main(argv):
    out_json = None
    if "--json" in argv:
        i = argv.index("--json")
        out_json = argv[i + 1]
        argv = argv[:i] + argv[i + 2:]
    if len(argv) < 2:
        sys.exit(__doc__)
    with open(argv[0], encoding="utf-8") as f:
        corpus = json.load(f)
    results = []
    for p in argv[1:]:
        with open(p, encoding="utf-8") as f:
            results.append(json.load(f))
    report = compare(corpus, results)
    print(render(report, len(corpus["cases"])))
    if out_json:
        with open(out_json, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=1, ensure_ascii=False)
    return 0 if all(not e["differs"] and not e["error"] for e in report) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
