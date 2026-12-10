# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

from . import processors
from .base import NetezzaExecutionContext, NetezzaDialect, log
from sqlalchemy import exc, types as sqltypes, util
import datetime
import decimal
import re
import socket
try:
    from sqlalchemy.engine.interfaces import BindTyping as _BindTyping
except ImportError:  # SQLAlchemy 1.4 has no bind typing
    _BindTyping = None
from .base import DATETIME, INTERVAL

def _decimal_or_none(value):
    return None if value is None else decimal.Decimal(value)


# #499: the driver sends bind parameters untyped, so NPS reads them as
# VARCHAR. sum(case(..., 1)) then fails with "SUM(VARCHAR)" and ? + ? with
# "operator '+' for types 'VARCHAR'". The dialect renders
# CAST(? AS <type>) for these numeric types (bind_typing RENDER_CASTS).
class _netezzaInteger_smartwire(sqltypes.Integer):
    render_bind_cast = True


class _netezzaBigInteger_smartwire(sqltypes.BigInteger):
    render_bind_cast = True


class _netezzaSmallInteger_smartwire(sqltypes.SmallInteger):
    render_bind_cast = True


class _netezzaFloat_smartwire(sqltypes.Float):
    render_bind_cast = True


class _netezzaNumeric_smartwire(sqltypes.Numeric):
    @property
    def render_bind_cast(self):
        # NPS reads NUMERIC with no precision as NUMERIC(18,0). A cast would
        # cut the decimals of the value, so cast only a Numeric that has a
        # precision (#499).
        return self.precision is not None

    def bind_processor(self, dialect):
        # #678: SQLAlchemy turns a Decimal into a float when the dialect has
        # no native Decimal support. A float keeps 15 to 17 digits, so
        # NUMERIC(18,0) and NUMERIC(38,10) values lost digits on INSERT with
        # no error. The driver sends a Decimal exactly, so keep it as it is.
        return None

    def result_processor(self, dialect, coltype):
        if self.asdecimal:
            if coltype == 701:
                return processors.to_decimal_processor_factory( decimal.Decimal, self._effective_decimal_return_scale )
            elif coltype == 1700:
                # A NULL arrives as None. decimal.Decimal(None) raises
                # TypeError, so one NULL failed the whole query (#338).
                return _decimal_or_none
            else:
                return 
        else:
            return processors.to_float

def _from_text(convert):
    """smartwire-python #342: the driver gives date, time and datetime
    objects (str only with text_values=True). SQLAlchemy's str_to_*
    processors raise TypeError on an object, so convert text only."""
    def process(value):
        if isinstance(value, str):
            return convert(value)
        return value
    return process

class _netezzaTimestamp_smartwire(sqltypes.TIMESTAMP):
    def result_processor(self, dialect, coltype):
        return _from_text(processors.str_to_datetime)

class _netezzaDateTime_smartwire(sqltypes.DateTime):
    def result_processor(self, dialect, coltype):
        return _from_text(processors.str_to_datetime)

class _netezzaDate_smartwire(sqltypes.Date):
    def result_processor(self, dialect, coltype):
        return _from_text(processors.str_to_date)

class _netezzaTime_smartwire(sqltypes.Time):
    def result_processor(self, dialect, coltype):
        return _from_text(processors.str_to_time)

# #679: NPS sends an interval as text, '-3 days -04:00:00'. The column gave
# that str, so date arithmetic raised TypeError. Parse it to a timedelta.
_INTERVAL_TIME = re.compile(r"^(-?)(\d+):(\d{2}):(\d{2})(?:\.(\d+))?$")
_INTERVAL_DAYS = re.compile(r"^(-?\d+) days?$")


def _interval_to_timedelta(value):
    if value is None or isinstance(value, datetime.timedelta):
        return value
    text = str(value).strip()
    days = 0
    rest = text
    m = re.match(r"^(-?\d+ days?)\s*(.*)$", text)
    if m:
        days = int(_INTERVAL_DAYS.match(m.group(1)).group(1))
        rest = m.group(2)
    delta = datetime.timedelta(days=days)
    if rest:
        m = _INTERVAL_TIME.match(rest)
        if not m:
            # A year or a month has no fixed length in a timedelta. Raise;
            # a guess of 30 days would give wrong data with no sign of it.
            raise ValueError(
                "cannot convert interval %r to datetime.timedelta" % text)
        sign = -1 if m.group(1) else 1
        micro = int((m.group(5) or "0").ljust(6, "0")[:6])
        delta += sign * datetime.timedelta(
            hours=int(m.group(2)), minutes=int(m.group(3)),
            seconds=int(m.group(4)), microseconds=micro)
    elif not m:
        raise ValueError(
            "cannot convert interval %r to datetime.timedelta" % text)
    return delta


class _netezzaInterval_smartwire(INTERVAL):
    def result_processor(self, dialect, coltype):
        return _interval_to_timedelta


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

# #277: a URL query gives strings. Copied as they were, ?securityLevel=2
# reached smartwire.connect() as '2' and the driver refused it (#231), and
# ?kerberos=false or ?tcp_keepalive=false read as true (a non-empty
# string). The type of each option comes from the driver itself: the
# default value in the signature of smartwire.connect() (bool or int).
# timeout has the default None, so its type is given here. The dialect
# converts the type only; the driver checks the range with its own text.
_URL_NUMBER_OPTIONS = {"timeout": float}
_TRUE = ("true", "1", "yes", "on")
_FALSE = ("false", "0", "no", "off")


def _url_option_types():
    import inspect
    import smartwire
    types = {}
    for name, param in inspect.signature(smartwire.connect).parameters.items():
        default = param.default
        if isinstance(default, bool):
            types[name] = bool
        elif isinstance(default, int):
            types[name] = int
    types.update(_URL_NUMBER_OPTIONS)
    return types


def _typed_url_options(query):
    types = _url_option_types()
    out = {}
    for name, value in query.items():
        kind = types.get(name)
        if kind is None:
            out[name] = value
            continue
        if not isinstance(value, str):
            raise exc.ArgumentError(
                "smartwire URL option %s must be given once (got %r)"
                % (name, value))
        text = value.strip()
        if kind is bool:
            if text.lower() in _TRUE:
                out[name] = True
            elif text.lower() in _FALSE:
                out[name] = False
            else:
                raise exc.ArgumentError(
                    "smartwire URL option %s must be true or false (got %r)"
                    % (name, value))
        elif kind is int:
            try:
                out[name] = int(text, 10)
            except ValueError:
                raise exc.ArgumentError(
                    "smartwire URL option %s must be an integer (got %r)"
                    % (name, value)) from None
        else:
            try:
                out[name] = kind(text)
            except ValueError:
                raise exc.ArgumentError(
                    "smartwire URL option %s must be a number (got %r)"
                    % (name, value)) from None
    return out


class NetezzaDialect_smartwire(NetezzaDialect):
    supports_statement_cache = True
    # #678: the driver binds a Decimal without loss. With False, SQLAlchemy
    # sent every Numeric bind as a float and cut the digits.
    supports_native_decimal = True
    if _BindTyping is not None:  # SQLAlchemy 2.0 only (#499)
        bind_typing = _BindTyping.RENDER_CASTS
    # smartwire-python #337: the driver now raises IntegrityError, DataError
    # and OperationalError for server errors. The owner kept one release of
    # compatibility: SQLAlchemy picks the first class name along the MRO,
    # so without this map it raised sqlalchemy.exc.DataError where code
    # catches sqlalchemy.exc.ProgrammingError. Only the new Server* names
    # are mapped; a real OperationalError (timeout, lost commit) keeps its
    # class. The next release removes this map.
    dbapi_exception_translation_map = {
        "ServerIntegrityError": "ProgrammingError",
        "ServerDataError": "ProgrammingError",
        "ServerOperationalError": "ProgrammingError",
    }
    execution_ctx_cls = NetezzaExecutionContext_smartwire
    colspecs = util.update_copy(
        NetezzaDialect.colspecs,
        {
            sqltypes.Numeric: _netezzaNumeric_smartwire,
            # Float is a Numeric. Without its own entry it adapted to the
            # Numeric colspec (#499).
            sqltypes.Float: _netezzaFloat_smartwire,
            sqltypes.Integer: _netezzaInteger_smartwire,
            sqltypes.BigInteger: _netezzaBigInteger_smartwire,
            sqltypes.SmallInteger: _netezzaSmallInteger_smartwire,
            sqltypes.TIMESTAMP: _netezzaTimestamp_smartwire,
            sqltypes.Date: _netezzaDate_smartwire, 
            sqltypes.Time: _netezzaTime_smartwire,
            sqltypes.DateTime: _netezzaDateTime_smartwire,
            sqltypes.String: _netezzaString_smartwire,
            sqltypes.Interval: _netezzaInterval_smartwire,
            INTERVAL: _netezzaInterval_smartwire,
            # Enum is a String. Without its own entry it adapted to
            # _netezzaString_smartwire, whose constructor refuses the Enum
            # arguments (TypeError '_enums'). Keep Enum as Enum (#435).
            sqltypes.Enum: sqltypes.Enum,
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
        opts.update(_typed_url_options(url.query))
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

    # #186: the InterfaceError texts of the driver that mean "the socket is
    # gone". Other InterfaceErrors ("Cursor closed", a bad parameter) leave
    # the connection usable.
    _disconnect_texts = ("connection is closed", "closed the connection",
                         "communication error", "malformed server message",
                         "connection closed")

    # #186: the socket errors that mean the link to the server is gone.
    # The driver can raise one of them raw, before it marks the connection
    # closed. Other OSErrors (a local_data_dir file that is missing or not
    # readable) leave the connection usable and are not disconnects.
    _socket_errors = (ConnectionError, socket.timeout)

    def _dbapi_module(self):
        return self.loaded_dbapi if hasattr(self, "loaded_dbapi") \
            else self.dbapi

    def _lost_socket(self, e, connection=None):
        if isinstance(e, self._socket_errors):
            return True
        # Any OSError after which the driver closed the connection.
        raw = self._raw(connection) if connection is not None else None
        return (isinstance(e, OSError) and raw is not None
                and getattr(raw, "_sock", True) is None)

    def is_disconnect(self, e, connection, cursor):
        # #186: without this, SQLAlchemy kept a dead connection in the pool
        # and gave it out again. A failed transaction (TransactionAborted,
        # TransactionRolledBack) is not a disconnect: rollback() ends it and
        # the connection stays in the pool. "connection busy" (two threads
        # on one connection) is not a disconnect either.
        dbapi = self._dbapi_module()
        core = getattr(dbapi, "core", None)
        closed_cls = getattr(core, "ConnectionClosedError", None)
        if closed_cls is not None and isinstance(e, closed_cls):
            return True
        if isinstance(e, OSError):
            return self._lost_socket(e, connection)
        if isinstance(e, dbapi.InterfaceError):
            text = str(e).lower()
            return any(t in text for t in self._disconnect_texts)
        return False

    def _wrap_lost_socket(self, e, connection):
        """SQLAlchemy asks is_disconnect() only for DBAPI errors, so a raw
        socket OSError from the driver left the dead connection in the pool
        (#186). Raise it as the driver's ConnectionClosedError instead."""
        if isinstance(e, OSError) and self._lost_socket(e, connection):
            closed = getattr(getattr(self._dbapi_module(), "core", None),
                             "ConnectionClosedError", None)
            if closed is not None:
                raise closed("connection lost: %r" % (e,)) from e

    def do_execute(self, cursor, statement, parameters, context=None):
        if not statement or not str(statement).strip():
            # Index DDL compiles to nothing (#850). Do not send it.
            return
        try:
            cursor.execute(statement, parameters)
        except OSError as e:
            self._wrap_lost_socket(e, getattr(cursor, "_c", None))
            raise
        except Exception as e:
            self._remember_error(cursor, e)
            raise
        else:
            self._forget_error(cursor)

    def do_execute_no_params(self, cursor, statement, context=None):
        if not statement or not str(statement).strip():
            # Index DDL compiles to nothing (#850). Do not send it.
            return
        try:
            cursor.execute(statement)
        except OSError as e:
            self._wrap_lost_socket(e, getattr(cursor, "_c", None))
            raise
        except Exception as e:
            self._remember_error(cursor, e)
            raise
        else:
            self._forget_error(cursor)

    def do_executemany(self, cursor, statement, parameters, context=None):
        try:
            cursor.executemany(statement, parameters)
        except OSError as e:
            self._wrap_lost_socket(e, getattr(cursor, "_c", None))
            raise
        except Exception as e:
            self._remember_error(cursor, e)
            raise
        else:
            self._forget_error(cursor)

    # #806: pandas to_sql swallows the server error of a failed statement and
    # then commits. The driver commit() of a failed transaction raises
    # TransactionRolledBackError with no reason, and that error replaced the
    # real one. The dialect keeps the first server error of the transaction on
    # the DBAPI connection and chains it to the commit error.
    @staticmethod
    def _remember_error(cursor, e):
        raw = getattr(cursor, "_c", None)
        if raw is not None and getattr(raw, "_sw_first_error", None) is None:
            try:
                raw._sw_first_error = e
            except AttributeError:
                pass  # a connection class without a __dict__

    @staticmethod
    def _forget_error(cursor):
        raw = getattr(cursor, "_c", None)
        if raw is not None and getattr(raw, "_sw_first_error", None) is not None:
            raw._sw_first_error = None

    @staticmethod
    def _unwrap(dbapi_connection):
        # The pool can pass its proxy; an attribute set on the proxy would
        # not reach the driver connection.
        return getattr(dbapi_connection, "dbapi_connection", dbapi_connection)

    def do_commit(self, dbapi_connection):
        dbapi_connection = self._unwrap(dbapi_connection)
        first = getattr(dbapi_connection, "_sw_first_error", None)
        try:
            self._do_commit(dbapi_connection)
        except Exception as e:
            rolled = getattr(getattr(self._dbapi_module(), "core", None),
                             "TransactionRolledBackError", None)
            if (first is not None and rolled is not None
                    and type(e) is rolled):
                dbapi_connection._sw_first_error = None
                raise rolled("%s [first error: %s]" % (e, first)) from first
            raise
        else:
            if first is not None:
                dbapi_connection._sw_first_error = None

    def _do_commit(self, dbapi_connection):
        try:
            dbapi_connection.commit()
        except OSError as e:
            self._wrap_lost_socket(e, dbapi_connection)
            raise
        except Exception as e:
            # #186: when the link breaks during COMMIT, the driver raises
            # TransactionRolledBackError and closes the connection. That is
            # true (the server ends the session and rolls back), but it is
            # not a disconnect, so the pool kept the dead connection. Raise
            # ConnectionClosedError when the driver closed the connection.
            closed = getattr(getattr(self._dbapi_module(), "core", None),
                             "ConnectionClosedError", None)
            if (closed is not None and not isinstance(e, closed)
                    and getattr(dbapi_connection, "_sock", True) is None):
                raise closed("connection lost during COMMIT; the server "
                             "rolls back the transaction: %s" % (e,)) from e
            raise

    def do_rollback(self, dbapi_connection):
        dbapi_connection = self._unwrap(dbapi_connection)
        if getattr(dbapi_connection, "_sw_first_error", None) is not None:
            dbapi_connection._sw_first_error = None
        try:
            dbapi_connection.rollback()
        except OSError as e:
            self._wrap_lost_socket(e, dbapi_connection)
            raise

    def do_close(self, dbapi_connection):
        # The driver raises ConnectionClosedError on close() of a closed
        # connection (DBAPI rule). After a disconnect (#186) the driver has
        # closed it already: SQLAlchemy would log that as an error on every
        # invalidation. Skip close() then.
        if getattr(dbapi_connection, "_sock", True) is None:
            return
        dbapi_connection.close()

    def get_isolation_level(self, connection):
        # Read the connection, not the engine setting: SQLAlchemy restores
        # this level when a connection returns to the pool.
        if self._raw(connection).autocommit:
            return "AUTOCOMMIT"
        return "SERIALIZABLE"

dialect = NetezzaDialect_smartwire
