"""Live: Alembic migrations (issue #497).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). Makes the tables SW497_* and drops them.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import pandas as pd  # noqa: E402
import sqlalchemy as sa  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.engine import URL  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire")
TABLES = ['SW497_T']


def run(host):
    e = sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")))
    try:
        from alembic.migration import MigrationContext
        from alembic.operations import Operations
        from alembic.autogenerate import compare_metadata
        with e.connect() as c0:
            c = c0.execution_options(isolation_level="AUTOCOMMIT")
            ctx = MigrationContext.configure(c)
            op = Operations(ctx)
            op.create_table("sw497_t", sa.Column("id", sa.Integer, nullable=False),
                            sa.Column("s", sa.String(10)), sa.Column("d", sa.Integer))
            op.add_column("sw497_t", sa.Column("n", sa.Integer))
            op.alter_column("sw497_t", "s", type_=sa.String(40), existing_type=sa.String(10))
            op.drop_column("sw497_t", "d")
            cols = {x["name"]: x for x in sa.inspect(c).get_columns("sw497_t")}
            assert set(cols) == {"id", "s", "n"}, cols
            assert cols["s"]["type"].length == 40, cols["s"]
            m = sa.MetaData()
            sa.Table("sw497_t", m, sa.Column("id", sa.Integer, nullable=False),
                     sa.Column("s", sa.String(40)), sa.Column("n", sa.Integer),
                     sa.Column("extra", sa.Integer))
            diff = compare_metadata(MigrationContext.configure(c, opts={"include_name": lambda n, t, p: t != "table" or n == "sw497_t"}), m)
            assert [d[0] for d in diff] == ["add_column"], diff
    finally:
        with e.begin() as c:
            for tname in TABLES:
                c.exec_driver_sql("drop table %s if exists" % tname)
        e.dispose()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    bad = 0
    for n, h in enumerate(hosts, 1):
        try:
            run(h)
            print("host %d: ok" % n)
        except Exception as exc:  # report every host, then fail
            bad += 1
            print("host %d: FAIL %s: %s" % (n, type(exc).__name__, exc))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
