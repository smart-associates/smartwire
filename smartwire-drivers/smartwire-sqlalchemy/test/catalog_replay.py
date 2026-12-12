"""Test helper: a SQLAlchemy connection that answers catalog queries.

The dialect reads the catalog through smartwire.catalog (#1019). This
connection answers a statement only when its SQL text and values are
exactly what the shared file catalog-queries.json gives for one of the
given calls. Every other statement is an error, as on a server.
"""
from sqlalchemy import exc

from smartwire import catalog

VERSION = (11, 2, 1, 10)


class Result:
    def __init__(self, columns, rows):
        self._columns, self._rows = columns, rows

    def keys(self):
        # The server gives upper-case names; the reader must not depend
        # on the case.
        return [c.upper() for c in self._columns]

    def fetchall(self):
        return [tuple(r[c] for c in self._columns) for r in self._rows]


class ReplayConn:
    """calls: a list of (key, params, rows); rows are dicts that may hold
    only some columns of the query (the others are None). A query with no
    matching call raises ProgrammingError."""

    def __init__(self, calls=(), schema="ADMIN", error=None):
        self.calls = [(k, dict(p), list(r)) for k, p, r in calls]
        self.calls.append(("nps_version", {},
                           [{"version": "Release 11.2.1.10 [Build 300]"}]))
        self.schema = schema
        self.error = error
        self.info = {}
        self.sql = []

    def scalar(self, stmt, params=None):
        assert "current_schema" in str(stmt).lower(), str(stmt)
        return self.schema

    def exec_driver_sql(self, sql, params=None):
        self.sql.append((sql, tuple(params or ())))
        if self.error is not None:
            raise self.error
        doc = catalog.document()
        for key, call_params, rows in self.calls:
            row = catalog._query_row(doc, key, VERSION)
            want_sql, want_values = catalog.build(row, call_params)
            if (sql, tuple(params or ())) == (want_sql, tuple(want_values)):
                columns = row["columns"]
                return Result(columns, [dict(dict.fromkeys(columns), **r)
                                        for r in rows])
        raise exc.ProgrammingError(sql, params, Exception(
            "the replay has no answer for this statement"))
