"""Offline: NPS has no indexes, so index DDL is skipped (issue #850).

CREATE INDEX and DROP INDEX must compile to nothing, the dialect must log a
WARNING, and the executor must not send an empty statement. UNIQUE
constraints stay in CREATE TABLE.

Run: python3 test/index_skip_850_test.py
"""
import logging
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy.schema import CreateIndex, DropIndex, CreateTable  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402

d = NetezzaDialect_smartwire()


class Grab(logging.Handler):
    def __init__(self):
        super().__init__(logging.DEBUG)
        self.records = []

    def emit(self, record):
        self.records.append(record)


grab = Grab()
logging.getLogger("smartwire_sqlalchemy").addHandler(grab)

m = sa.MetaData()
t = sa.Table("t", m, sa.Column("a", sa.Integer, unique=True),
             sa.Column("b", sa.Integer, index=True),
             sa.Column("c", sa.Integer))
ix = sa.Index("ix_c", t.c.c)
uix = sa.Index("ux_c", t.c.c, unique=True)
auto = [i for i in t.indexes if i.name != "ix_c" and i.name != "ux_c"][0]

# 1. Index DDL compiles to nothing, and logs a WARNING that names the index.
for el in (CreateIndex(ix), DropIndex(ix), CreateIndex(auto)):
    assert str(el.compile(dialect=d)).strip() == "", el
warns = [r for r in grab.records if r.levelno == logging.WARNING]
assert len(warns) == 3 and "ix_c" in warns[0].getMessage(), warns
assert "no indexes" in warns[0].getMessage().lower(), warns[0].getMessage()

# 2. A UNIQUE index warns louder: uniqueness is not kept.
grab.records.clear()
assert str(CreateIndex(uix).compile(dialect=d)).strip() == ""
msg = [r.getMessage() for r in grab.records if r.levelno == logging.WARNING][0]
assert "UNIQUE" in msg and "ux_c" in msg, msg

# 3. UNIQUE constraints are constraints, not indexes: they stay in CREATE TABLE.
create = str(CreateTable(t).compile(dialect=d))
assert "UNIQUE" in create.upper(), create
assert "INDEX" not in create.upper(), create

# 4. The executor skips the empty statement and sends nothing to the cursor.
class Cur:
    sent = []

    def execute(self, *a, **k):
        Cur.sent.append(a)


d.do_execute(Cur(), "", (), None)
d.do_execute(Cur(), "  \n", (), None)
assert Cur.sent == [], Cur.sent
d.do_execute(Cur(), "SELECT 1", (), None)
assert len(Cur.sent) == 1, Cur.sent

# 5. create_all through a fake DBAPI sends CREATE TABLE and no index SQL.
sent = []


class FakeCursor:
    description = None
    rowcount = -1

    def execute(self, sql, params=None):
        sent.append(sql)

    def close(self):
        pass

    def fetchall(self):
        return []


class FakeConn:
    def cursor(self):
        return FakeCursor()

    def commit(self):
        pass

    def rollback(self):
        pass

    def close(self):
        pass


eng = sa.create_engine("smartwire://u:p@h:5480/db", creator=lambda: FakeConn(),
                       _initialize=False)
m2 = sa.MetaData()
sa.Table("t2", m2, sa.Column("a", sa.Integer), sa.Column("b", sa.Integer, index=True))
m2.create_all(eng, checkfirst=False)
joined = "\n".join(str(s) for s in sent)
assert "CREATE TABLE" in joined, sent
assert "INDEX" not in joined.upper(), sent
assert all(str(s).strip() for s in sent), sent
print("index_skip_850_test: OK")
