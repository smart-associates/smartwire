#!/usr/bin/env python3
"""Build corpus.json: the SWDIFF_* tables, their rows and the cases.

corpus.json is generated from this file and is tracked. The CI self-test
fails when corpus.json and this file disagree. Expected values are written
here BY HAND from the literals that setup.py loads. They never come from a
driver run.

Non-ASCII text is loaded with chr() (LATIN9 byte) and unichr() (code point)
so that the load does not depend on the client encoding of any driver.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def latin9_sql(s):
    """SQL expression for a LATIN9 string, built with chr() for non-ASCII."""
    if s == "":
        return "''"
    parts, run = [], ""
    for ch in s:
        b = ch.encode("iso8859_15")[0]
        if b < 0x20 or b >= 0x7F:
            if run:
                parts.append("'" + run.replace("'", "''") + "'")
                run = ""
            parts.append("chr(%d)" % b)
        else:
            run += ch
    if run:
        parts.append("'" + run.replace("'", "''") + "'")
    return "(" + "||".join(parts) + ")"


def utf8_sql(s, target):
    """Parts are NVARCHAR; the whole is cast once (NCHAR parts would pad)."""
    return "CAST(%s AS %s)" % (_utf8_parts(s), target)


def _utf8_parts(s, cast="NVARCHAR(200)"):
    if s == "":
        return "''::" + cast
    parts, run = [], ""
    for ch in s:
        cp = ord(ch)
        if cp < 0x20 or cp >= 0x7F:
            if run:
                parts.append("'" + run.replace("'", "''") + "'::" + cast)
                run = ""
            parts.append("unichr(%d)::%s" % (cp, cast))
        else:
            run += ch
    if run:
        parts.append("'" + run.replace("'", "''") + "'::" + cast)
    return "(" + "||".join(parts) + ")"


def q(s):
    return "'" + s.replace("'", "''") + "'"


TABLES = []
CASES = []


def lit(sql, sqltype):
    """Bare numeric literals overflow the parser (make_const): quote and cast."""
    if sql != "NULL" and sql[:1] in "-0123456789":
        return "CAST('%s' AS %s)" % (sql, sqltype)
    return sql


def table(name, cols, rows):
    """cols: [(name, sqltype, canon_type)]; rows: [(id, [(sql, expected)])]."""
    ddl = "CREATE TABLE %s (ID INTEGER NOT NULL, %s) DISTRIBUTE ON (ID)" % (
        name, ", ".join("%s %s" % (c, t) for c, t, _ in cols))
    inserts, expected = [], []
    for rid, vals in rows:
        inserts.append("INSERT INTO %s VALUES (%d, %s)" % (
            name, rid, ", ".join(lit(v[0], c[1]) for v, c in zip(vals, cols))))
        expected.append([str(rid)] + [v[1] for v in vals])
    TABLES.append({"name": name, "ddl": ddl, "inserts": inserts})
    CASES.append({
        "id": "select_" + name.lower(),
        "kind": "select",
        "sql": "SELECT ID, %s FROM %s ORDER BY ID" % (
            ", ".join(c for c, _, _ in cols), name),
        "types": ["int4"] + [ct for _, _, ct in cols],
        "expected": {"rows": expected},
    })


N = ("NULL", None)

# --- integers ---------------------------------------------------------------
table("SWDIFF_INT", [("B1", "BYTEINT", "int1"), ("S2", "SMALLINT", "int2"),
                     ("I4", "INTEGER", "int4"), ("I8", "BIGINT", "int8")], [
    (1, [("-128", "-128"), ("-32768", "-32768"), ("-2147483648", "-2147483648"),
         ("-9223372036854775808", "-9223372036854775808")]),
    (2, [("127", "127"), ("32767", "32767"), ("2147483647", "2147483647"),
         ("9223372036854775807", "9223372036854775807")]),
    (3, [("0", "0"), ("0", "0"), ("0", "0"), ("0", "0")]),
    (4, [N, N, N, N]),
])

# --- exact numerics ------------------------------------------------------------
table("SWDIFF_NUM", [("N38", "NUMERIC(38,0)", "numeric"),
                     ("N38S", "NUMERIC(38,10)", "numeric"),
                     ("N18", "NUMERIC(18,4)", "numeric"),
                     ("N9", "NUMERIC(9,2)", "numeric")], [
    (1, [("99999999999999999999999999999999999999", "99999999999999999999999999999999999999"),
         ("9999999999999999999999999999.9999999999", "9999999999999999999999999999.9999999999"),
         ("99999999999999.9999", "99999999999999.9999"), ("9999999.99", "9999999.99")]),
    (2, [("-99999999999999999999999999999999999999", "-99999999999999999999999999999999999999"),
         ("-0.0000000001", "-0.0000000001"), ("-0.0001", "-0.0001"), ("-0.01", "-0.01")]),
    (3, [("0", "0"), ("0", "0.0000000000"), ("0", "0.0000"), ("0", "0.00")]),
    (4, [("12345678901234567890", "12345678901234567890"),
         ("1.5", "1.5000000000"), ("123.4567", "123.4567"), ("-1234567.89", "-1234567.89")]),
    (5, [N, N, N, N]),
])

# --- floats --------------------------------------------------------------------
table("SWDIFF_FLT", [("R4", "REAL", "float4"), ("D8", "DOUBLE PRECISION", "float8")], [
    (1, [("3.40282e38", "3.40282e38"), ("1.7976931348623157e308", "1.7976931348623157e308")]),
    (2, [("-3.40282e38", "-3.40282e38"), ("-1.7976931348623157e308", "-1.7976931348623157e308")]),
    (3, [("1.2e-38", "1.2e-38"), ("2.2250738585072014e-308", "2.2250738585072014e-308")]),
    (4, [("0.1", "0.1"), ("0.1", "0.1")]),
    (5, [("0", "0"), ("-0.5", "-0.5")]),
    (6, [("1234567", "1234567"), ("123456789012345.6", "123456789012345.6")]),
    (7, [N, N]),
])

# --- LATIN9 text -----------------------------------------------------------------
LAT = [
    "€ uro",                       # euro sign, LATIN9 0xA4
    "Šš Žž Œœ Ÿ",  # LATIN9-only letters
    "àéîõü ÿ ß",
    "O'Brien \\ back",
    "tab\there\nnewline",
    "trail  ",
    "",
    None,
]
rows = []
for i, s in enumerate(LAT, 1):
    if s is None:
        rows.append((i, [N, N]))
    else:
        rows.append((i, [(latin9_sql(s), s), (latin9_sql(s[:5]), (s[:5] + " " * 5)[:5])]))
table("SWDIFF_TXT", [("V", "VARCHAR(100)", "text"), ("C5", "CHAR(5)", "text")], rows)

# --- UTF-8 text (NCHAR/NVARCHAR) ---------------------------------------------------
UTF = [
    "Grüße €",
    "日本語 Рус",
    "\U0001F600 \U0001D11E non-BMP",
    "é combining",
    "",
    None,
]
rows = []
for i, s in enumerate(UTF, 1):
    if s is None:
        rows.append((i, [N, N]))
    else:
        c = s[:4]
        rows.append((i, [(utf8_sql(s, "NVARCHAR(100)"), s),
                         (utf8_sql(c, "NCHAR(4)"), (c + " " * 4)[:4])]))
table("SWDIFF_NTXT", [("NV", "NVARCHAR(100)", "text"), ("NC", "NCHAR(4)", "text")], rows)

# --- dates and times ----------------------------------------------------------------
table("SWDIFF_DT", [("D", "DATE", "date"), ("T", "TIME", "time"),
                    ("TS", "TIMESTAMP", "timestamp")], [
    (1, [("'0001-01-01'", "0001-01-01"), ("'00:00:00'", "00:00:00"),
         ("'0001-01-01 00:00:00'", "0001-01-01 00:00:00")]),
    (2, [("'9999-12-31'", "9999-12-31"), ("'23:59:59.999999'", "23:59:59.999999"),
         ("'9999-12-31 23:59:59.999999'", "9999-12-31 23:59:59.999999")]),
    (3, [("'0044-03-15 BC'", "0044-03-15 BC"), ("'12:00:00.5'", "12:00:00.5"),
         ("'0044-03-15 12:30:00 BC'", "0044-03-15 12:30:00 BC")]),
    (4, [("'2000-02-29'", "2000-02-29"), ("'01:02:03.000001'", "01:02:03.000001"),
         ("'1970-01-01 00:00:00'", "1970-01-01 00:00:00")]),
    (5, [("'1582-10-10'", "1582-10-10"), ("'13:14:15'", "13:14:15"),
         ("'1899-12-31 23:59:59.123456'", "1899-12-31 23:59:59.123456")]),
    (6, [N, N, N]),
])

table("SWDIFF_TZ", [("TZ", "TIME WITH TIME ZONE", "timetz")], [
    (1, [("'12:34:56.789+05:30'", "12:34:56.789+05:30")]),
    (2, [("'00:00:00-08:00'", "00:00:00-08:00")]),
    (3, [("'23:59:59+00:00'", "23:59:59+00:00")]),
    (4, [N]),
])

table("SWDIFF_IV", [("IV", "INTERVAL", "interval")], [
    (1, [("'1 year 2 mons 3 days 04:05:06.5'", "1 year 2 mons 3 days 04:05:06.5")]),
    (2, [("'-5 days -01:00:00'", "-5 days -01:00:00")]),
    (3, [("'00:00:00'", "00:00:00")]),
    (4, [("'100 years'", "100 years")]),
    (5, [N]),
])

table("SWDIFF_BOOL", [("B", "BOOLEAN", "bool")], [
    (1, [("TRUE", "true")]), (2, [("FALSE", "false")]), (3, [N]),
])

table("SWDIFF_BIN", [("VB", "VARBINARY(300)", "bytes")], [
    (1, [("x'" + bytes(range(256)).hex() + "'", bytes(range(256)).hex())]),
    (2, [("x'00'", "00")]),
    (3, [("x'ff'", "ff")]),
    (4, [N]),
])

# --- many rows: 1024 rows built by doubling (small on purpose) ----------------------
TABLES.append({
    "name": "SWDIFF_MANY",
    "ddl": "CREATE TABLE SWDIFF_MANY (ID INTEGER NOT NULL, V VARCHAR(20)) DISTRIBUTE ON (ID)",
    "inserts": ["INSERT INTO SWDIFF_MANY VALUES (1, 'row-1')"] + [
        "INSERT INTO SWDIFF_MANY SELECT ID + %d, 'row-' || (ID + %d) FROM SWDIFF_MANY" % (2 ** k, 2 ** k)
        for k in range(10)],
})
CASES.append({
    "id": "select_swdiff_many", "kind": "select",
    "sql": "SELECT ID, V FROM SWDIFF_MANY ORDER BY ID",
    "types": ["int4", "text"],
    "expected": {"rows": [[str(i), "row-%d" % i] for i in range(1, 1025)]},
})
CASES.append({
    "id": "select_empty", "kind": "select",
    "sql": "SELECT ID FROM SWDIFF_INT WHERE ID < 0",
    "types": ["int4"], "expected": {"rows": []},
})

# --- bound-parameter round trips ------------------------------------------------------
# param: {"type": canon type, "value": canonical string or null}
BINDS = [
    ("int4_min", "INTEGER", "int4", "-2147483648"),
    ("int8_max", "BIGINT", "int8", "9223372036854775807"),
    ("int8_min", "BIGINT", "int8", "-9223372036854775808"),
    ("num38", "NUMERIC(38,10)", "numeric", "1234567890123456789012345678.0123456789"),
    ("float8", "DOUBLE PRECISION", "float8", "0.1"),
    ("text_latin9", "VARCHAR(50)", "text", "€ Šš O'Br \\"),
    ("text_quote_semicolon", "VARCHAR(50)", "text", "a'; SELECT 1; --"),
    ("text_empty", "VARCHAR(50)", "text", ""),
    ("text_null", "VARCHAR(50)", "text", None),
    ("ntext_nonbmp", "NVARCHAR(50)", "text", "\U0001F600 日本"),
    ("date_max", "DATE", "date", "9999-12-31"),
    ("date_min", "DATE", "date", "0001-01-01"),
    ("ts_micro", "TIMESTAMP", "timestamp", "2024-02-29 23:59:59.123456"),
    ("bool_true", "BOOLEAN", "bool", "true"),
    ("bool_false", "BOOLEAN", "bool", "false"),
]
for bid, sqlt, ct, v in BINDS:
    CASES.append({
        "id": "bind_" + bid, "kind": "bind",
        "sql": "SELECT CAST(? AS %s)" % sqlt,
        "params": [{"type": ct, "value": v}],
        "types": [ct], "expected": {"rows": [[v]]},
    })
# The server prints a computed DOUBLE with 14 significant digits, so a plain
# SELECT ? cannot show a bind that loses precision. Compare on the server.
for bid, v in [("float8_max_exact", "1.7976931348623157e308"),
               ("float8_min_normal_exact", "2.2250738585072014e-308"),
               ("float8_17_digits_exact", "0.30000000000000004")]:
    CASES.append({
        "id": "bind_" + bid, "kind": "bind",
        "sql": "SELECT CAST(? AS DOUBLE PRECISION) = CAST('%s' AS DOUBLE PRECISION)" % v,
        "params": [{"type": "float8", "value": v}],
        "types": ["bool"], "expected": {"rows": [["true"]]},
    })
CASES.append({
    "id": "bind_two_params_where", "kind": "bind",
    "sql": "SELECT ID FROM SWDIFF_INT WHERE I8 = ? OR S2 = ? ORDER BY ID",
    "params": [{"type": "int8", "value": "9223372036854775807"}, {"type": "int2", "value": "-32768"}],
    "types": ["int4"], "expected": {"rows": [["1"], ["2"]]},
})

# --- multi-statement text ---------------------------------------------------------------
CASES.append({
    "id": "multi_two_selects", "kind": "multi",
    "sql": "SELECT 1 AS A; SELECT 2 AS B",
    "types": ["int4"], "expected": {"resultsets": [[["1"]], [["2"]]]},
})
CASES.append({
    "id": "multi_semicolon_in_literal", "kind": "multi",
    "sql": "SELECT 'a;b' AS A; SELECT 'c' AS B",
    "types": ["text"], "expected": {"resultsets": [[["a;b"]], [["c"]]]},
})
CASES.append({
    "id": "multi_error_second", "kind": "multi",
    "sql": "SELECT 1 AS A; SELECT 1/0 AS B",
    "types": ["int4"], "expected": {"error": {"message_contains": "Divide by 0"}},
})

# --- error cases ------------------------------------------------------------------------
# NPS sends no SQLSTATE in its error message; expected sqlstate is null and the
# comparator checks that an error came back and that its text matches.
for eid, sql, frag in [
    ("divide_by_zero", "SELECT 1/0", "Divide by 0"),
    ("missing_table", "SELECT * FROM SWDIFF_NO_SUCH_TABLE", "does not exist"),
    ("syntax", "SELECT 1 2", "expecting"),
    ("numeric_overflow", "SELECT CAST(1000 AS NUMERIC(3,0))", "overflow"),
    ("int_overflow", "SELECT CAST(2147483647 AS INTEGER) + CAST(1 AS INTEGER)", "overflow"),
    ("float4_overflow", "SELECT CAST('3.5e38' AS REAL)", "overflow"),
]:
    CASES.append({"id": "error_" + eid, "kind": "select", "sql": sql, "types": [],
                  "expected": {"error": {"message_contains": frag, "sqlstate": None}}})
CASES.append({
    "id": "after_errors_session_usable", "kind": "select",
    "sql": "SELECT COUNT(*) FROM SWDIFF_INT", "types": ["int8"],
    "expected": {"rows": [["4"]]},
})


def corpus():
    return {"_note": "Generated by build_corpus.py. Do not edit by hand.",
            "tables": TABLES, "cases": CASES}


if __name__ == "__main__":
    text = json.dumps(corpus(), indent=1, ensure_ascii=False) + "\n"
    path = os.path.join(HERE, "corpus.json")
    if "--check" in sys.argv:
        with open(path, encoding="utf-8") as f:
            sys.exit(0 if f.read() == text else "corpus.json is stale: run build_corpus.py")
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    print("wrote %s: %d tables, %d cases" % (path, len(TABLES), len(CASES)))
