# Modified by Smart Associates (2026) from IBM/nzpy — see README-SMART.md
# for the list of changes. Original work Copyright (c) 2020 IBM; licensed
# under the Apache License 2.0 (see LICENSE).

from smartwire.core import (ArrayContentNotHomogenousError,
                       ArrayContentNotSupportedError,
                       ArrayDimensionsNotConsistentError,
                       Binary, Connection, Cursor, DataError,
                       DatabaseError, Date, DateFromTicks, Error,
                       IntegrityError, InterfaceError, InternalError,
                       Interval, LogOptions, NotSupportedError,
                       OperationalError, PGEnum, QueryTimeoutError, PGJson, PGJsonb,
                       TransactionAbortedError, TransactionRolledBackError,
                       CommitOutcomeUnknownError, ClientFileError,
                       CharacterDecodeError, ClientReadError,
                       DateValueError,
                       PGText, PGTsvector, PGVarchar, ProgrammingError,
                       Time, TimeFromTicks, Timestamp, TimestampFromTicks,
                       Warning)

from ._version import get_versions
import logging as _logging
import collections as _collections

# #567: a library adds only a NullHandler and leaves levels and handlers to
# the application (Python logging HOWTO, "Configuring Logging for a
# Library").
_logging.getLogger("smartwire").addHandler(_logging.NullHandler())

__version__ = get_versions()['version']
del get_versions

# Copyright (c) 2007-2009, Mathieu Fenniak
# Copyright (c) The Contributors
# All rights reserved.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are
# met:
#
# * Redistributions of source code must retain the above copyright notice,
# this list of conditions and the following disclaimer.
# * Redistributions in binary form must reproduce the above copyright notice,
# this list of conditions and the following disclaimer in the documentation
# and/or other materials provided with the distribution.
# * The name of the author may not be used to endorse or promote products
# derived from this software without specific prior written permission.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
# AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
# IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
# ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
# LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
# CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
# POSSIBILITY OF SUCH DAMAGE.

__author__ = "Mathieu Fenniak"


# #750: the default port is the NPS port 5480. It was 5432 (the PostgreSQL
# port), so a call or a SQLAlchemy URL without a port got "Connection
# refused" on every appliance.
def connect(user, host='localhost', unix_sock=None, port=5480, database=None,
            password=None, ssl=None, securityLevel=0, timeout=None,
            application_name=None, max_prepared_statements=1000,
            datestyle='ISO', logLevel=-1, tcp_keepalive=True,
            char_varchar_encoding='latin9', logOptions=LogOptions.Inherit,
            pgOptions=None, kerberos=False, local_data_dir=None, session=None,
            require_forward_secrecy=False, tcp_keepalive_idle=60,
            tcp_keepalive_interval=15, tcp_keepalive_count=4,
            text_values=False, unload_overwrite=False,
            unload_timestamp=False, executemany_bulk_rows=20,
            json_encoding='auto', on_connect=None, drain_timeout=60.0):
    # logLevel (#567): -1 (the default) or None sets no level: the driver
    # logger follows the application's logging configuration (WARNING when
    # the application configures nothing). The default is an int, so that
    # the SQLAlchemy dialect still types ?logLevel= as int (#277). 0 = DEBUG, 1 = INFO, 2 = WARNING, or
    # a logging level, sets that level for the driver logger.
    # text_values (#342): False (the default) gives table results typed:
    # Decimal for NUMERIC, date, time and datetime for DATE, TIME and
    # TIMESTAMP, as a query with no table gives. True gives the str form of
    # smart.28 and older. A BC DATE or TIMESTAMP raises DataError when typed.
    # tcp_keepalive (#257): True (the default) turns TCP keepalive on, with
    # tcp_keepalive_idle seconds of idle time before the first probe,
    # tcp_keepalive_interval seconds between probes and tcp_keepalive_count
    # probes. The defaults (60, 15, 4) find a dead server of an idle
    # connection in about 2 minutes; the OS default is 2 hours on Linux.
    # Each value is an integer (idle and interval 1..32767, count 1..127).
    # tcp_keepalive=False turns keepalive off. Older Windows (before 10
    # version 1709) cannot set the count; the driver then logs a WARNING.
    # A unix_sock connection gets SO_KEEPALIVE only.
    # require_forward_secrecy (#134): False (the default) connects to a TLS
    # session without forward secrecy (TLS 1.2 with RSA key exchange, as
    # NPS 7.2 negotiates) and logs one WARNING for the connection. True
    # refuses such a session: the driver closes the socket before any login
    # byte (user name, password, Kerberos token) is sent. The option also
    # demands TLS: a cleartext session (the server declines TLS) is refused
    # before any login byte, and securityLevel 1 is refused before any
    # network I/O. At securityLevel 0 the option asks for TLS (as level 2). Strings 'true'/'false' (for example from a URL) are
    # accepted.
    # session (#102): {setting name: value}, the highest source of the
    # session settings in docs/session-settings.md.
    # unload_overwrite (#656): False (the default) refuses an unload to a
    # client file that exists: the file stays as it is, and execute raises
    # after the server answer. True replaces the file (never through a
    # link). A FIFO is always written. A log, bad-row or statistics file
    # never replaces a file that exists: it gets a fresh name (T.nzlog.2).
    # Strings 'true'/'false' are accepted.
    # drain_timeout (seconds, default 60): after a server error the driver
    # reads on to 'Z'. The server must send a frame at least this often, and
    # all frames within 5 times this value; else the driver closes the
    # connection and raises ConnectionClosedError.
    # unload_timestamp (#656): False (the default) keeps the refusal above.
    # True writes an unload whose file exists to NAME.YYYYMMDD-HHMMSS (local
    # time), then .2, .3, ..., with a WARNING and a cursor notice that name
    # the new file. unload_overwrite=True wins over it.
    # json_encoding (#1063): 'auto' (the default) decodes a JSON, JSONB or
    # JSONPATH value as UTF-8 and, when its bytes are not valid UTF-8, as
    # LATIN9. NPS 11.2 sends these types in either encoding with no marker.
    # 'utf8' or 'latin9' forces one decode.
    # executemany_bulk_rows (#842): executemany() of a plain
    # "INSERT INTO t [(all columns)] VALUES (?, ...)" batch with at least
    # this many sets, under autocommit, loads the rows through an external
    # table from a temporary client file (one statement, one commit). A bad
    # row rolls back every set, and the DataError names each failed set.
    # A value the text form cannot carry exactly (bytes, non-ASCII text,
    # NaN, an aware datetime) keeps the per-set path. 0 turns it off.
    # local_data_dir (#37): confine the client files that the server names in
    # external-table frames ('l' load, 'u' unload, 'e' log) to this
    # directory, by canonical path. None (the default) keeps the old
    # behaviour: every server-named path is accepted.
    # kerberos=True: authenticate from the caller's Kerberos ticket cache
    # (kinit) instead of a password — see smartwire/kerberos.py. password is
    # not required in this mode and is ignored if supplied. Kerberos
    # support is a RUNTIME capability only (ctypes against the system
    # libgssapi_krb5.so.2): it adds no new hard dependency to smartwire, and a
    # host with no Kerberos runtime at all still installs and runs
    # password-auth connections identically; only a kerberos=True connect
    # attempt on such a host fails, with a clear message.
    # char_varchar_encoding default changed from upstream's 'latin'
    # (= latin-1): Netezza stores CHAR/VARCHAR as LATIN9 (ISO 8859-15),
    # and decoding those bytes as latin-1 silently corrupts every
    # character where the two differ — verified live on NPS 7.2:
    # '€uro Š ž œ Ÿ' read back as '¤uro ¦ ¸ ½ ¾'. 'latin9' is the Python
    # codec alias for iso8859-15, matching what the server actually
    # stores. Pass char_varchar_encoding='latin' to restore the old
    # (wrong) behaviour if some consumer depended on it.
    # on_connect (CATALOG-AND-LOAD.md section 6): a callable that gets the
    # new connection after the login and before connect() returns, for
    # example to set the session up. If it raises, the driver closes the
    # connection and the error goes to the caller. It must not leave a
    # transaction open: with autocommit off, call commit() in it.

    # A wrong on_connect is refused before any network I/O.
    if on_connect is not None and not callable(on_connect):
        raise ProgrammingError(
            "on_connect must be a callable that takes the connection (got "
            "%r); no connection was opened" % (on_connect,))
    conn = Connection(user, host, unix_sock, port, database, password, ssl,
                      securityLevel, timeout, application_name,
                      max_prepared_statements, datestyle, logLevel,
                      tcp_keepalive, char_varchar_encoding,
                      logOptions, pgOptions, kerberos, local_data_dir,
                      session=session,
                      require_forward_secrecy=require_forward_secrecy,
                      tcp_keepalive_idle=tcp_keepalive_idle,
                      tcp_keepalive_interval=tcp_keepalive_interval,
                      tcp_keepalive_count=tcp_keepalive_count,
                      text_values=text_values,
                      unload_overwrite=unload_overwrite,
                      unload_timestamp=unload_timestamp,
                      executemany_bulk_rows=executemany_bulk_rows,
                      json_encoding=json_encoding,
                      drain_timeout=drain_timeout)
    if on_connect is not None:
        try:
            on_connect(conn)
            if conn.in_transaction or conn._tx_failed:
                # The first statement of the caller would join this
                # transaction, and a pool would roll back the setup.
                raise ProgrammingError(
                    "on_connect left a transaction open: call commit() or "
                    "rollback() in on_connect")
        except BaseException:
            # A half set-up session must not reach the caller.
            try:
                conn.close()
            except Exception as close_exc:
                _logging.getLogger("smartwire").warning(
                    "on_connect failed, and the close of the connection "
                    "failed too: %s", close_exc)
            raise
    return conn


# #258: the result of session_state().
SESSION_RUNNING = "running"
SESSION_GONE = "gone"
SESSION_UNKNOWN = "unknown"

SessionCheck = _collections.namedtuple(
    "SessionCheck", ["state", "status", "command", "reason"])
SessionCheck.__doc__ = """The result of session_state(). state is
'running', 'gone' or 'unknown'. status and command come from the one
_V_SESSION row when state is 'running' (status 'active' means a statement
still runs), else None. reason says why when state is 'unknown'."""


def session_state(session_id, **connect_options):
    """Tell whether a server session still runs (#258).

    Use it after a connection broke during a statement, for example after
    CommitOutcomeUnknownError (08007). Pass the old connection's
    `session_id` and the same options that you gave to connect() (the
    driver keeps no password, so you pass them again). The function opens a
    NEW connection, reads the one _V_SESSION row of that session id, closes
    the connection and returns a SessionCheck:

    - 'running': the row exists. A status of 'active' means that the
      server still runs a statement of the old session.
    - 'gone': no row, and the new connection can see its own row, so the
      view is readable. The old session ended on the server.
    - 'unknown': the helper could not tell. It could not connect, a query
      failed, or the user cannot read its own session row.

    It never raises for a server or network problem (the answer is
    'unknown', and a WARNING is logged). It cannot prove that a COMMIT
    landed. It reads one row by id (no scan of the view) and never stops
    a session. The server may reuse a session id after a long time.
    """
    if isinstance(session_id, bool) or not isinstance(session_id, int):
        raise ProgrammingError(
            "session_id must be an integer, the session_id of the lost "
            "connection (got %r)" % (session_id,))
    log = _logging.getLogger("smartwire")
    try:
        conn = connect(**connect_options)
    except Error as exc:
        log.warning("session_state(%s): cannot connect: %s", session_id, exc)
        return SessionCheck(SESSION_UNKNOWN, None, None,
                            "cannot connect: %s" % (exc,))
    try:
        conn.autocommit = True
        cur = conn.cursor()
        # The ids are integers (checked here and by the server), so they go
        # into the text and no value is bound.
        cur.execute("select status, command from _v_session where pid = %d"
                    % session_id)
        row = cur.fetchone()
        if row is not None:
            return SessionCheck(SESSION_RUNNING, row[0], row[1], None)
        # No row can also mean "this user may not see sessions". Read the
        # own row of the new connection: if it is missing, the view is
        # not readable, and "gone" would be a false answer.
        own = conn.session_id
        if own is None:
            return SessionCheck(SESSION_UNKNOWN, None, None,
                                "the server sent no session id at login")
        cur.execute("select count(*) from _v_session where pid = %d" % own)
        if cur.fetchone()[0] < 1:
            log.warning("session_state(%s): the user cannot read its own "
                        "_V_SESSION row", session_id)
            return SessionCheck(SESSION_UNKNOWN, None, None,
                                "the user cannot read its own _V_SESSION "
                                "row, so a missing row proves nothing")
        return SessionCheck(SESSION_GONE, None, None, None)
    except Error as exc:
        log.warning("session_state(%s): the check failed: %s",
                    session_id, exc)
        return SessionCheck(SESSION_UNKNOWN, None, None,
                            "the check failed: %s" % (exc,))
    finally:
        try:
            conn.close()
        except Exception as exc:
            log.warning("session_state(%s): close failed: %s",
                        session_id, exc)


apilevel = "2.0"
"""The DBAPI level supported, currently "2.0".
This property is part of the `DBAPI 2.0 specification
<http://www.python.org/dev/peps/pep-0249/>`_.
"""

threadsafety = 1
"""Integer constant stating the level of thread safety the DBAPI interface
supports. This DBAPI module supports sharing of the module only. Connections
and cursors my not be shared between threads. This gives smartwire a threadsafety
value of 1.
This property is part of the `DBAPI 2.0 specification
<http://www.python.org/dev/peps/pep-0249/>`_.
"""

paramstyle = 'qmark'

max_prepared_statements = 1000


class DBAPITypeObject(object):
    """#614: a PEP 249 type object. It compares equal to each description
    type code of its group, so `desc[1] == smartwire.NUMBER` works for every
    numeric column, not only NUMERIC."""

    def __init__(self, name, *codes):
        self.name = name
        self.values = frozenset(codes)

    def __eq__(self, other):
        if isinstance(other, DBAPITypeObject):
            return self.values == other.values
        return other in self.values

    def __ne__(self, other):
        return not self.__eq__(other)

    def __hash__(self):
        return hash(self.values)

    def __repr__(self):
        return "<smartwire type object %s %s>" % (self.name,
                                                  sorted(self.values))


# #614: the type codes that NPS 7.2 and NPS 11.2 report in
# cursor.description, measured live on both (2026-12-09). The old objects
# were single codes (STRING 1043, NUMBER 1700, DATETIME 1114) and BINARY was
# the class bytes: INT, DOUBLE, CHAR, NVARCHAR, DATE and TIMESTAMP (1184)
# matched no group. A new type code is a new member of its set here.
STRING = DBAPITypeObject(
    "STRING", 1042, 1043, 2522, 2530,  # CHAR, VARCHAR, NCHAR, NVARCHAR
    25, 705, 19)                       # text, unknown, name
"""Character types."""

NUMBER = DBAPITypeObject(
    "NUMBER", 2500, 21, 23, 20,        # BYTEINT, SMALLINT, INTEGER, BIGINT
    1700, 700, 701)                    # NUMERIC, REAL, DOUBLE PRECISION
"""Numeric types."""

DATETIME = DBAPITypeObject(
    "DATETIME", 1082, 1083, 1266,      # DATE, TIME, TIMETZ
    1114, 1184, 1186)                  # TIMESTAMP, TIMESTAMP (NPS), INTERVAL
"""Date, time and interval types."""

BINARY = DBAPITypeObject(
    "BINARY", 2568, 2569, 17)          # VARBINARY, hex literal, bytea
"""Binary types. Binary() (the constructor) gives bytes."""

ROWID = DBAPITypeObject("ROWID", 26)
"""ROWID type oid"""

# #977: the connection pool.
from smartwire.pool import (Pool, PooledConnection,  # noqa: E402
                            PoolTimeoutError, create_pool)
# CATALOG-AND-LOAD.md section 7: the bulk-load helper.
from smartwire._arrow import load_arrow, load_dataframe  # noqa: E402
from smartwire.load import (load_rows, load_csv, LoadResult,  # noqa: E402
                            BadRowsError)

# #614: __all__ must hold names (str). It held the objects, so
# `from smartwire import *` raised TypeError.
__all__ = [
    "Warning", "DataError", "DatabaseError", "connect", "InterfaceError",
    "ProgrammingError", "Error", "OperationalError", "IntegrityError",
    "InternalError", "NotSupportedError", "QueryTimeoutError",
    "CommitOutcomeUnknownError", "ClientFileError", "CharacterDecodeError",
    "ClientReadError", "DateValueError",
    "TransactionAbortedError",
    "session_state", "SessionCheck", "SESSION_RUNNING", "SESSION_GONE",
    "SESSION_UNKNOWN",
    "TransactionRolledBackError", "ArrayContentNotHomogenousError",
    "ArrayDimensionsNotConsistentError", "ArrayContentNotSupportedError",
    "Connection", "Cursor", "Binary", "Date", "DateFromTicks", "Time",
    "TimeFromTicks", "Timestamp", "TimestampFromTicks", "Interval",
    "PGEnum", "PGJson", "PGJsonb", "PGTsvector", "PGText", "PGVarchar",
    "LogOptions", "STRING", "NUMBER", "DATETIME", "BINARY", "ROWID",
    "apilevel", "threadsafety", "paramstyle",
    "Pool", "PooledConnection", "PoolTimeoutError", "create_pool",
    "load_rows", "load_csv", "LoadResult", "BadRowsError",
    "load_arrow", "load_dataframe"]

"""Version string for smartwire.
    .. versionadded:: 1.9.11
"""
