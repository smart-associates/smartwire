"""Offline: reflection for a normal user (issue #339).

1. get_table_comment read _t_description, a system table NPS refuses to a
   normal user, so autoload_with failed. It must read a user view.
2. get_columns returned upper-case names although the dialect sets
   requires_name_normalize. It must pass each name through normalize_name.

Run: python3 test/reflection_339_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.base import NetezzaDialect  # noqa: E402


from catalog_replay import ReplayConn  # noqa: E402

d = NetezzaDialect()
d.is_system_in_lowercase = lambda: False
T = dict(schema="ADMIN", relation="T")

# 1. The comment comes from the user view of the 'table' query (#1019: the
# shared catalog file), never from the system table _t_description.
conn = ReplayConn([("table", T, [{"tablename": "T", "objid": 42,
                                  "description": "hello"}])])
assert d.get_table_comment(conn, "t") == {"text": "hello"}
assert all("_t_description" not in s.lower() for s, _ in conn.sql), conn.sql
assert any("_v_table" in s.lower() for s, _ in conn.sql), conn.sql

# 2. Column names are normalised.
conn = ReplayConn([("columns", T, [
    {"attname": "ID", "atttypid": 23, "attnotnull": False, "attcolleng": 4,
     "format_type": "INTEGER"},
    {"attname": "AMT", "atttypid": 1700, "attnotnull": True, "attcolleng": 8,
     "format_type": "NUMERIC(12,3)"},
    {"attname": "MixedCase", "atttypid": 23, "attnotnull": False,
     "attcolleng": 4, "format_type": "INTEGER"}])])
cols = d.get_columns(conn, "t")
names = [c["name"] for c in cols]
assert names == ["id", "amt", "MixedCase"], names
assert [c["nullable"] for c in cols] == [True, False, True], cols
assert (cols[1]["type"].precision, cols[1]["type"].scale) == (12, 3)
print("ok")
