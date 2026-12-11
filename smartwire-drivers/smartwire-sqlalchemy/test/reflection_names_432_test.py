"""Offline: reflected names and keys (issue #432).

get_columns returns normalised (lower-case) names since #339. The other
reflection methods returned the raw upper-case catalog names, so SQLAlchemy
could not match the primary key and the foreign keys to the columns. The
primary key also came in catalog order, and a composite foreign key came
back as one constraint per column.

Run: python3 test/reflection_names_432_test.py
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
d.default_schema_name = "admin"
S = "ADMIN"


def table(name):
    """The 'table' lookup that each key method does first (#1019)."""
    return ("table", dict(schema=S, relation=name),
            [{"tablename": name, "objid": 42}])


# 1. Table and view names are normalised like the column names.
conn = ReplayConn([
    ("tables", dict(schema_pattern=S),
     [{"tablename": "SWSCAN_T"}, {"tablename": "MixedCase"}]),
    ("views", dict(schema_pattern=S), [{"viewname": "SWSCAN_V"}])])
assert d.get_table_names(conn) == ["swscan_t", "MixedCase"], d.get_table_names(conn)
assert d.get_view_names(conn) == ["swscan_v"]

# 2. The primary key: lower case, in key order. The query of the shared
# file orders the rows by conseq; the rows here are in that order.
conn = ReplayConn([table("SWSCAN_T"), ("primary_key", dict(schema=S, relation="SWSCAN_T"), [
    {"attname": "ID", "constraintname": "SWSCAN_T_PK", "conseq": 1},
    {"attname": "S", "constraintname": "SWSCAN_T_PK", "conseq": 2}])])
pk = d.get_pk_constraint(conn, "swscan_t")
assert pk["constrained_columns"] == ["id", "s"], pk
assert pk["name"] == "swscan_t_pk", pk
assert "ORDER BY conseq" in [s for s, _ in conn.sql if "contype = 'p'" in s][0]

# 3. A composite foreign key is ONE constraint, columns in key order.
fk = dict(constraintname="SWSCAN_C_FK", pkschema="ADMIN", pkrelation="SWSCAN_P")
conn = ReplayConn([table("SWSCAN_C"), ("foreign_keys", dict(schema=S, relation="SWSCAN_C"), [
    dict(fk, attname="PA", pkattname="PA", conseq=1),
    dict(fk, attname="PB", pkattname="PB", conseq=2)])])
fks = d.get_foreign_keys(conn, "swscan_c")
assert len(fks) == 1, fks
fk = fks[0]
assert fk["constrained_columns"] == ["pa", "pb"], fk
assert fk["referred_columns"] == ["pa", "pb"], fk
assert fk["referred_table"] == "swscan_p", fk
assert fk["referred_schema"] is None, fk
assert fk["name"] == "swscan_c_fk", fk
assert "ORDER BY constraintname, conseq" in [s for s, _ in conn.sql if "contype = 'f'" in s][0]

# 4. Unique constraint columns are normalised.
conn = ReplayConn([table("SWSCAN_P"), ("unique_keys", dict(schema=S, relation="SWSCAN_P"), [
    {"constraintname": "SWSCAN_P_UK", "attname": "PA", "conseq": 1},
    {"constraintname": "SWSCAN_P_UK", "attname": "PB", "conseq": 2}])])
uq = d.get_unique_constraints(conn, "swscan_p")
assert uq == [{"name": "swscan_p_uk", "column_names": ["pa", "pb"]}], uq
print("ok")
