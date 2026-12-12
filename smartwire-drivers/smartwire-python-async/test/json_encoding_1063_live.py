"""Live: decoding of JSON, JSONB and JSONPATH values (issue #1063).

On each host of SMARTWIRE_TEST_HOSTS:
1. An untyped literal and a VARCHAR with 'é' and '€' read back unchanged.
2. When the server has the JSON types (NPS 11.2; NPS 7.2 has none): the
   table path (I1063_J, I1063_B, I1063_P) and the text-row path give the
   stored text for a LATIN9 value ('é€') and for a value with a character
   outside LATIN9 ('é€ż'), with json_encoding auto.
3. json_encoding utf8 raises 22021 for the LATIN9 value; the transaction
   stays usable and COMMIT works. json_encoding latin9 reads the LATIN9
   value.

Environment: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB.
Objects: I1063_J, I1063_B, I1063_P (dropped at the end).
Run: python3 test/json_encoding_1063_live.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

FAILS = []
TABLES = {"I1063_J": "JSON", "I1063_B": "JSONB", "I1063_P": "JSONPATH"}
VALUES = {"JSON": ['{"a":"é€"}', '{"a":"é€ż"}', '{"a":1}'],
          "JSONB": ['{"a": "é"}', '{"a": 1}'],          # JSONB refuses 'ż' and '€' (measured)
          "JSONPATH": ['$."é€"', '$."é€ż"']}


def check(cond, msg):
    print(f"    {'ok  ' if cond else 'FAIL'} {msg}")
    if not cond:
        FAILS.append(msg)


def kw(host, **more):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"], **more)


async def drop(conn):
    for t in TABLES:
        try:
            await conn.execute(f"DROP TABLE {t}")
        except SmartWireError:
            pass


async def run_host(n, host):
    print(f"host {n}")
    conn = await sa.connect(**kw(host))
    try:
        r = await conn.query("select 'é€', 'é€'::varchar(10), 'é€ż'::nvarchar(10)")
        check(r.rows == [["é€", "é€", "é€ż"]], f"an untyped literal, VARCHAR and NVARCHAR: {r.rows!r}")
        try:
            await conn.query("select '{}'::json")
        except SmartWireError as e:
            check("JSON" in str(e), f"this server has no JSON type (NPS 7.2): {str(e)[:80]}")
            print("    note: the JSON checks did not run on this host")
            return
        await drop(conn)
        for t, kind in TABLES.items():
            await conn.execute(f"CREATE TABLE {t} (ID INT, V {kind})")
            for i, v in enumerate(VALUES[kind]):
                await conn.query_params(f"INSERT INTO {t} VALUES (?, ?)", [i, v])
            r = await conn.query(f"SELECT V FROM {t} ORDER BY ID")
            check(r.rows == [[v] for v in VALUES[kind]], f"{kind}, table path, auto: {r.rows!r}")
            for v in VALUES[kind]:
                lit = v.replace("'", "''")
                r = await conn.query(f"select '{lit}'::{kind}")
                check(r.rows == [[v]], f"{kind}, text row, auto: {r.rows!r}")
        strict = await sa.connect(**kw(host, json_encoding="utf8"))
        try:
            await strict.begin()
            for sql in ("SELECT V FROM I1063_J ORDER BY ID", """select '{"a":"é€"}'::json"""):
                try:
                    r = await strict.query(sql)
                    check(False, f"utf8: the LATIN9 value must raise 22021, got {r.rows!r}")
                except SmartWireError as e:
                    check(e.sqlstate == "22021" and isinstance(e.results[0].rows[0][0], bytes),
                          f"utf8: 22021, raw bytes in e.results: {e.sqlstate} {str(e)[:90]}")
            r = await strict.query("SELECT COUNT(*) FROM I1063_J")
            check(r.rows == [[3]], f"utf8: the transaction is usable after 22021: {r.rows!r}")
            await strict.commit()
        finally:
            await strict.close()
        latin = await sa.connect(**kw(host, json_encoding="latin9"))
        try:
            r = await latin.query("SELECT V FROM I1063_J WHERE ID = 0")
            check(r.rows == [['{"a":"é€"}']], f"latin9: the LATIN9 value: {r.rows!r}")
        finally:
            await latin.close()
    finally:
        await drop(conn)
        await conn.close()


async def main():
    for n, host in enumerate(os.environ["SMARTWIRE_TEST_HOSTS"].split(",")):
        await run_host(n, host.strip())
    if FAILS:
        raise SystemExit(f"[FAIL] json_encoding_1063_live: {len(FAILS)} check(s) failed")
    print("[OK] json_encoding_1063_live")


if __name__ == "__main__":
    asyncio.run(main())
