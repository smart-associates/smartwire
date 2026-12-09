"""Offline: Alembic loads the dialect and renders NPS DDL (issue #497).

Alembic raised KeyError: 'nzdbapi' because the package registered no
Alembic impl. drop_column needs RESTRICT or CASCADE on NPS, and an
alter_column type change is ALTER TABLE ... MODIFY COLUMN (...) on NPS.
The test runs Alembic in offline (as_sql) mode and reads the SQL.

Run: python3 test/alembic_497_test.py
"""
import io
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
import smartwire_sqlalchemy  # noqa: E402,F401
from alembic.migration import MigrationContext  # noqa: E402
from alembic.operations import Operations  # noqa: E402

buf = io.StringIO()
ctx = MigrationContext.configure(url="smartwire://u:p@h:5480/db", opts={"as_sql": True, "output_buffer": buf})
assert ctx.impl.__class__.__name__ == "NetezzaImpl", ctx.impl
assert ctx.impl.transactional_ddl is False
op = Operations(ctx)
op.drop_column("t", "c")
op.alter_column("t", "s", type_=sa.String(40), existing_type=sa.String(10))
op.add_column("t", sa.Column("n", sa.Integer))
sql = " ".join(buf.getvalue().split())
assert "ALTER TABLE t DROP COLUMN c RESTRICT" in sql, sql
assert "ALTER TABLE t MODIFY COLUMN (s VARCHAR(40))" in sql, sql
assert "ALTER TABLE t ADD COLUMN n INTEGER" in sql or "ALTER TABLE t ADD n INTEGER" in sql, sql
for call in (lambda: op.create_index("ix", "t", ["c"]), lambda: op.drop_index("ix", "t")):
    try:
        call()
    except NotImplementedError as e:
        assert "index" in str(e).lower(), e
    else:
        raise AssertionError("index DDL must raise NotImplementedError")
print("ok")
