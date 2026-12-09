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
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.base import NetezzaDialect  # noqa: E402


class Result:
    def __init__(self, rows):
        self.rows = rows

    def __iter__(self):
        return iter(self.rows)

    def scalar(self):
        return self.rows[0][0] if self.rows else None

    def fetchall(self):
        return self.rows


class Conn:
    """Answers each catalog query from the rows of a fake _v_relation_keydata.

    The rows come in a scrambled order on purpose. The dialect must order
    them itself (ORDER BY conseq), as the appliance gives no fixed order.
    """

    def __init__(self, answers):
        self.answers = answers
        self.sql = []

    def execute(self, stmt, params=None):
        text = " ".join(str(stmt).split())
        self.sql.append(text)
        for key, rows in self.answers:
            if key(text):
                return Result(rows(text))
        raise AssertionError("unexpected SQL: " + text)


def by_conseq(rows, pos):
    return lambda text: (sorted(rows, key=lambda r: r[pos])
                         if "order by" in text.lower() and "conseq" in text.lower().split("order by")[1]
                         else list(rows))


d = NetezzaDialect()
d.get_table_oid = lambda *a, **k: 42
d.is_system_in_lowercase = lambda: False
d._get_current_schema_name = lambda c: "admin"
d.default_schema_name = "admin"

# 1. Table and view names are normalised like the column names.
conn = Conn([(lambda t: "from _v_table" in t, lambda t: [("SWSCAN_T",), ("MixedCase",)]),
             (lambda t: "from _v_view" in t, lambda t: [("SWSCAN_V",)])])
assert d.get_table_names(conn) == ["swscan_t", "MixedCase"], d.get_table_names(conn)
assert d.get_view_names(conn) == ["swscan_v"]

# 2. The primary key: lower case, in key order (conseq), not catalog order.
pk_rows = [("S", "SWSCAN_T_PK", 2), ("ID", "SWSCAN_T_PK", 1)]
conn = Conn([(lambda t: "contype = 'p'" in t,
              lambda t: [r[:2] for r in by_conseq(pk_rows, 2)(t)])])
pk = d.get_pk_constraint(conn, "swscan_t")
assert pk["constrained_columns"] == ["id", "s"], pk
assert pk["name"] == "swscan_t_pk", pk

# 3. A composite foreign key is ONE constraint, columns in key order.
fk_rows = [("SWSCAN_C_FK", "PB", "ADMIN", "SWSCAN_P", "PB", 2),
           ("SWSCAN_C_FK", "PA", "ADMIN", "SWSCAN_P", "PA", 1)]
conn = Conn([(lambda t: "contype = 'f'" in t, by_conseq(fk_rows, 5))])
fks = d.get_foreign_keys(conn, "swscan_c")
assert len(fks) == 1, fks
fk = fks[0]
assert fk["constrained_columns"] == ["pa", "pb"], fk
assert fk["referred_columns"] == ["pa", "pb"], fk
assert fk["referred_table"] == "swscan_p", fk
assert fk["referred_schema"] is None, fk
assert fk["name"] == "swscan_c_fk", fk

# 4. Unique constraint columns are normalised.
conn = Conn([(lambda t: "contype = 'u'" in t,
              lambda t: [("SWSCAN_P_UK", "PA", 1), ("SWSCAN_P_UK", "PB", 2)])])
uq = d.get_unique_constraints(conn, "swscan_p")
assert uq == [{"name": "swscan_p_uk", "column_names": ["pa", "pb"]}], uq
print("ok")
