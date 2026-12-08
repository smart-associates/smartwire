"""Offline: reflection for a normal user (issue #339).

1. get_table_comment read _t_description, a system table NPS refuses to a
   normal user, so autoload_with failed. It must read the user view
   _v_object_data.
2. get_columns returned upper-case names although the dialect sets
   requires_name_normalize. It must pass each name through normalize_name.

Run: python3 test/reflection_339_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.base import NetezzaDialect  # noqa: E402
from sqlalchemy.sql import sqltypes  # noqa: E402


class Result:
    def __init__(self, rows):
        self.rows = rows

    def scalar(self):
        return self.rows[0][0] if self.rows else None

    def fetchall(self):
        return self.rows


class Conn:
    def __init__(self, rows):
        self.rows = rows
        self.sql = []

    def execute(self, stmt, params=None):
        text = str(stmt)
        self.sql.append(text)
        if "_t_description" in text.lower():
            raise AssertionError("normal user cannot read _t_description")
        return Result(self.rows)


d = NetezzaDialect()
d.get_table_oid = lambda *a, **k: 42
d.is_system_in_lowercase = lambda: False

conn = Conn([("hello",)])
assert d.get_table_comment(conn, "t") == {"text": "hello"}
assert any("_v_object_data" in s.lower() for s in conn.sql), conn.sql

conn = Conn([("ID", 23, None, True, 4, "INTEGER", None),
             ("AMT", 1700, None, True, 8, "NUMERIC(12,3)", None),
             ("MixedCase", 23, None, True, 4, "INTEGER", None)])
names = [c["name"] for c in d.get_columns(conn, "t")]
assert names == ["id", "amt", "MixedCase"], names
print("ok")
