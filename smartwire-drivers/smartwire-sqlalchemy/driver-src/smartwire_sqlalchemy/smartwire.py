# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

from . import processors
from .base import NetezzaExecutionContext, NetezzaDialect, log
from sqlalchemy import types as sqltypes, util
import decimal
from .base import DATETIME

class _netezzaNumeric_smartwire(sqltypes.Numeric):
    def result_processor(self, dialect, coltype):
        if self.asdecimal:
            if coltype == 701:
                return processors.to_decimal_processor_factory( decimal.Decimal, self._effective_decimal_return_scale )
            elif coltype == 1700:
                return decimal.Decimal
            else:
                return 
        else:
            return processors.to_float

class _netezzaTimestamp_smartwire(sqltypes.TIMESTAMP):
    def result_processor(self, dialect, coltype):
        return processors.str_to_datetime

class _netezzaDateTime_smartwire(sqltypes.DateTime):
    def result_processor(self, dialect, coltype):
        return processors.str_to_datetime

class _netezzaDate_smartwire(sqltypes.Date):
    def result_processor(self, dialect, coltype):
        return processors.str_to_date

class _netezzaTime_smartwire(sqltypes.Time):
    def result_processor(self, dialect, coltype):
        return processors.str_to_time

class NetezzaExecutionContext_smartwire(NetezzaExecutionContext):
    pass

class _netezzaString_smartwire(sqltypes.String):
    def result_processor(self, dialect, coltype):
        def process(value):
            if value is None:
                return None
            if isinstance(value, bytes):
                return value.decode('utf-8')
            return str(value)
        return process

class NetezzaDialect_smartwire(NetezzaDialect):
    supports_statement_cache = True
    execution_ctx_cls = NetezzaExecutionContext_smartwire
    colspecs = util.update_copy(
        NetezzaDialect.colspecs,
        {
            sqltypes.Numeric: _netezzaNumeric_smartwire,
            sqltypes.TIMESTAMP: _netezzaTimestamp_smartwire,
            sqltypes.Date: _netezzaDate_smartwire, 
            sqltypes.Time: _netezzaTime_smartwire,
            sqltypes.DateTime: _netezzaDateTime_smartwire,
            sqltypes.String: _netezzaString_smartwire,
            sqltypes.CHAR: _netezzaString_smartwire,
            sqltypes.VARCHAR: _netezzaString_smartwire
        }
    )
    @classmethod
    def import_dbapi(cls):
        return __import__("smartwire")

    @classmethod
    def dbapi(cls):
        return cls.import_dbapi()

    def create_connect_args(self, url):
        opts = url.translate_connect_args(username="user")
        opts.update(url.query)
        return ([], opts)

    @staticmethod
    def _raw(connection):
        # Unwrap a possible SQLAlchemy ConnectionFairy to the real DBAPI
        # connection. `_ConnectionFairy.connection` is deprecated in SA 2.0
        # (removed in 2.1) — prefer `driver_connection`, fall back for 1.4.
        raw = getattr(connection, "driver_connection", None)
        if raw is not None:
            return raw
        if hasattr(connection, "connection"):
            return connection.connection
        return connection

    def do_begin(self, connection):
        connection = self._raw(connection)
        connection.autocommit = False

    def set_isolation_level(self, connection, level):
        level = level.replace("_", " ")
        # adjust for ConnectionFairy possibly being present
        connection = self._raw(connection)

        if level == "AUTOCOMMIT":
            connection.autocommit = True
        else:
            cursor = connection.cursor()
            cursor.execute("BEGIN")
            cursor.close

dialect = NetezzaDialect_smartwire
