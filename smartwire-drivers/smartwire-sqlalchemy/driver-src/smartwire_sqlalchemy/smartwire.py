# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

from . import processors
from .base import NetezzaExecutionContext, NetezzaDialect, log
from sqlalchemy import exc, types as sqltypes, util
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

    # Transactions (#157). The smartwire driver (#146, #154) owns the
    # transaction: with autocommit=False it sends BEGIN before the first
    # statement of each transaction, and commit() / rollback() end it. The
    # dialect only chooses the mode: AUTOCOMMIT sets autocommit=True, every
    # other level sets autocommit=False. NPS runs every transaction as
    # SERIALIZABLE, so the other level names are accepted and all give the
    # same behaviour.
    _isolation_levels = ("AUTOCOMMIT", "READ COMMITTED", "READ UNCOMMITTED",
                         "REPEATABLE READ", "SERIALIZABLE")

    def __init__(self, isolation_level=None, **kwargs):
        # The base dialect dropped create_engine(isolation_level=...), so
        # AUTOCOMMIT on the engine did nothing and uncommitted work was lost
        # (#157). on_connect() applies it to every new connection.
        super(NetezzaDialect_smartwire, self).__init__(**kwargs)
        if isolation_level is not None:
            self.isolation_level = isolation_level

    def get_isolation_level_values(self, dbapi_connection):
        return list(self._isolation_levels)

    def do_begin(self, connection):
        # Send nothing and keep the mode. SQLAlchemy calls do_begin also in
        # AUTOCOMMIT; setting autocommit=False here undid
        # execution_options(isolation_level="AUTOCOMMIT"), and the pool
        # return then rolled the work back (#157). The driver sends BEGIN
        # itself before the first statement.
        pass

    def set_isolation_level(self, connection, level):
        level = level.replace("_", " ").upper()
        if level not in self._isolation_levels:
            raise exc.ArgumentError(
                "Invalid value '%s' for isolation_level. Valid isolation "
                "levels for %s are %s"
                % (level, self.name, ", ".join(self._isolation_levels)))
        # adjust for ConnectionFairy possibly being present
        connection = self._raw(connection)
        # Never send "BEGIN" here: it opened a transaction on connect and on
        # every pool return, and the next user of the pooled connection got
        # it (#157). Setting autocommit=True commits an open transaction
        # (the driver's rule, as JDBC setAutoCommit).
        connection.autocommit = level == "AUTOCOMMIT"

    def get_isolation_level(self, connection):
        # Read the connection, not the engine setting: SQLAlchemy restores
        # this level when a connection returns to the pool.
        if self._raw(connection).autocommit:
            return "AUTOCOMMIT"
        return "SERIALIZABLE"

dialect = NetezzaDialect_smartwire
