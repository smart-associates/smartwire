# Modified by Smart Associates (2026) from IBM/nzpy — see README-SMART.md
# for the list of changes. Original work Copyright (c) 2020 IBM; licensed
# under the Apache License 2.0 (see LICENSE).

import contextlib
import errno
import io
import os
import stat
import datetime
import enum
import getpass
import logging
import logging.handlers
import math
import codecs
import numbers
import platform
import re
import socket
import struct
import sys
import threading
import time
import weakref
from time import monotonic as _monotonic
from calendar import timegm
from collections import defaultdict, deque
from copy import deepcopy
from datetime import (date, datetime as Datetime,
                      time, timedelta as Timedelta)
from datetime import timezone as Timezone
from decimal import Decimal
from looseversion import LooseVersion
from ipaddress import (IPv4Address, IPv4Network, IPv6Address,
                       IPv6Network, ip_address, ip_network)
from itertools import chain, count, islice
from json import dumps, loads
from os import path
from struct import Struct
from time import localtime
from uuid import UUID
from warnings import warn

import smartwire

from . import handshake, numeric
from . import session as session_settings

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

ZERO = Timedelta(0)
BINARY = bytes


class LogOptions(enum.IntFlag):
    Disabled = 0
    Inherit = enum.auto()  # inherit the logging settings from the caller
    Logfile = enum.auto()  # add


class _ConnectionLog(object):
    """#563: the log of one connection. Before, each connection set the
    level and the propagate flag of the logger that all connections to one
    database share, and added a file handler to it that close() never
    removed: one leaked file descriptor per connection, each record written
    once per earlier connection, and the last connection's level applied
    to all. Now the level, the propagate flag and the handlers belong to
    this object; the shared logger only gives the name and, with
    LogOptions.Inherit, passes records to the application's handlers.
    close() closes the handlers of this connection."""

    def __init__(self, database, level, options):
        self.logger = logging.getLogger(
            "smartwire.Connection[" + database + "}]")
        self.name = self.logger.name
        self.level = logging.NOTSET if level is None else level
        self.propagate = bool(options & LogOptions.Inherit)
        self.handlers = []
        if options & LogOptions.Logfile:
            h = logging.handlers.RotatingFileHandler(
                'smartwire.log', maxBytes=1024 ** 3 * 10)
            h.setFormatter(logging.Formatter(
                '%(asctime)s (%(process)s) [%(name)s:%(filename)s:'
                '%(lineno)s] %(levelname)s: %(message)s',
                datefmt='%Y-%m-%d %H:%M:%S.000000 %Z'))
            self.handlers.append(h)

    def setLevel(self, level):
        self.level = level

    def addHandler(self, handler):
        if handler not in self.handlers:
            self.handlers.append(handler)

    def removeHandler(self, handler):
        if handler in self.handlers:
            self.handlers.remove(handler)

    def isEnabledFor(self, level):
        if self.level != logging.NOTSET:
            return level >= self.level
        # #567: no level of its own: the application's configuration.
        return self.logger.isEnabledFor(level)

    def log(self, level, msg, *args, exc_info=None, extra=None,
            stack_info=False, stacklevel=1):
        if not self.isEnabledFor(level):
            return
        if exc_info and not isinstance(exc_info, tuple):
            exc_info = (sys.exc_info() if not isinstance(exc_info,
                                                         BaseException)
                        else (type(exc_info), exc_info,
                              exc_info.__traceback__))
        try:
            fn, lno, func, sinfo = self.logger.findCaller(stack_info,
                                                         stacklevel + 1)
        except (TypeError, ValueError):
            fn, lno, func, sinfo = "(unknown file)", 0, "(unknown)", None
        record = self.logger.makeRecord(self.name, level, fn, lno, msg,
                                        args, exc_info, func, extra, sinfo)
        for h in list(self.handlers):
            if record.levelno >= h.level:
                h.handle(record)
        if self.propagate and not self.logger.disabled:
            # The shared logger's own handlers and the application's.
            self.logger.handle(record)

    def debug(self, msg, *args, **kw):
        self.log(logging.DEBUG, msg, *args, **kw)

    def info(self, msg, *args, **kw):
        self.log(logging.INFO, msg, *args, **kw)

    def warning(self, msg, *args, **kw):
        self.log(logging.WARNING, msg, *args, **kw)

    warn = warning

    def error(self, msg, *args, **kw):
        self.log(logging.ERROR, msg, *args, **kw)

    def exception(self, msg, *args, exc_info=True, **kw):
        self.log(logging.ERROR, msg, *args, exc_info=exc_info, **kw)

    def critical(self, msg, *args, **kw):
        self.log(logging.CRITICAL, msg, *args, **kw)

    def close(self):
        """Close and drop the handlers of this connection."""
        handlers, self.handlers = self.handlers, []
        for h in handlers:
            try:
                h.close()
            except Exception:
                pass


class Interval():
    """An Interval represents a measurement of time.  In PostgreSQL, an
    interval is defined in the measure of months, days, and microseconds; as
    such, the smartwire interval type represents the same information.
    Note that values of the :attr:`microseconds`, :attr:`days` and
    :attr:`months` properties are independently measured and cannot be
    converted to each other.  A month may be 28, 29, 30, or 31 days, and a day
    may occasionally be lengthened slightly by a leap second.
    .. attribute:: microseconds
        Measure of microseconds in the interval.
        The microseconds value is constrained to fit into a signed 64-bit
        integer.  Any attempt to set a value too large or too small will result
        in an OverflowError being raised.
    .. attribute:: days
        Measure of days in the interval.
        The days value is constrained to fit into a signed 32-bit integer.
        Any attempt to set a value too large or too small will result in an
        OverflowError being raised.
    .. attribute:: months
        Measure of months in the interval.
        The months value is constrained to fit into a signed 32-bit integer.
        Any attempt to set a value too large or too small will result in an
        OverflowError being raised.
    """

    def __init__(self, microseconds=0, days=0, months=0):
        self.microseconds = microseconds
        self.days = days
        self.months = months

    def _setMicroseconds(self, value):
        if not isinstance(value, int):
            raise TypeError("microseconds must be an integer type")
        elif not (min_int8 < value < max_int8):
            raise OverflowError(
                "microseconds must be representable as a 64-bit integer")
        else:
            self._microseconds = value

    def _setDays(self, value):
        if not isinstance(value, int):
            raise TypeError("days must be an integer type")
        elif not (min_int4 < value < max_int4):
            raise OverflowError(
                "days must be representable as a 32-bit integer")
        else:
            self._days = value

    def _setMonths(self, value):
        if not isinstance(value, int):
            raise TypeError("months must be an integer type")
        elif not (min_int4 < value < max_int4):
            raise OverflowError(
                "months must be representable as a 32-bit integer")
        else:
            self._months = value

    microseconds = property(lambda self: self._microseconds, _setMicroseconds)
    days = property(lambda self: self._days, _setDays)
    months = property(lambda self: self._months, _setMonths)

    def __repr__(self):
        return "<Interval %s months %s days %s microseconds>" % (
            self.months, self.days, self.microseconds)

    def __eq__(self, other):
        return other is not None and isinstance(other, Interval) and \
               self.months == other.months and self.days == other.days and \
               self.microseconds == other.microseconds

    def __neq__(self, other):
        return not self.__eq__(other)


class PGType():
    def __init__(self, value):
        self.value = value

    def encode(self, encoding):
        return str(self.value).encode(encoding)


class PGEnum(PGType):
    def __init__(self, value):
        if isinstance(value, str):
            self.value = value
        else:
            self.value = value.value


class PGJson(PGType):
    def encode(self, encoding):
        return dumps(self.value).encode(encoding)


class PGJsonb(PGType):
    def encode(self, encoding):
        return dumps(self.value).encode(encoding)


class PGTsvector(PGType):
    pass


class PGVarchar(str):
    pass


class PGText(str):
    pass


def pack_funcs(fmt):
    struc = Struct('!' + fmt)
    return struc.pack, struc.unpack_from


i_pack, i_unpack = pack_funcs('i')
h_pack, h_unpack = pack_funcs('h')
q_pack, q_unpack = pack_funcs('q')
d_pack, d_unpack = pack_funcs('d')
f_pack, f_unpack = pack_funcs('f')
iii_pack, iii_unpack = pack_funcs('iii')
ii_pack, ii_unpack = pack_funcs('ii')
qii_pack, qii_unpack = pack_funcs('qii')
dii_pack, dii_unpack = pack_funcs('dii')
ihic_pack, ihic_unpack = pack_funcs('ihic')
ci_pack, ci_unpack = pack_funcs('ci')
c_pack, c_unpack = pack_funcs('c')
bh_pack, bh_unpack = pack_funcs('bh')
cccc_pack, cccc_unpack = pack_funcs('cccc')

min_int2, max_int2 = -2 ** 15, 2 ** 15
min_int4, max_int4 = -2 ** 31, 2 ** 31
min_int8, max_int8 = -2 ** 63, 2 ** 63


class Warning(Exception):
    """Generic exception raised for important database warnings like data
    truncations.  This exception is not currently used by smartwire.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class Error(Exception):
    """Generic exception that is the base exception of all other error
    exceptions.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class InterfaceError(Error):
    """Generic exception raised for errors that are related to the database
    interface rather than the database itself.  For example, if the interface
    attempts to use an SSL connection but the server refuses, an InterfaceError
    will be raised.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class ConnectionClosedError(InterfaceError):
    """An interface error, which identifies error occurring due tothe underlying
    connection being already closed"""

    def __init__(self, msg=None):
        super().__init__(msg if msg is not None else "connection is closed")


class _ExactFile(object):
    """The socket file object, with a read that never returns short.

    On a blocking socket, or a socket with a timeout, a buffered socket file
    returns fewer bytes than requested only at end of file: the server (or
    the network) closed the connection. Stock nzpy did not check. Its
    response loops read ``b""``, matched no message type and read again with
    no pause, so one closed connection held one CPU core at 100% until the
    process stopped (smartwire issue #9). Every read now raises
    ConnectionClosedError in that case, in the handshake and after it.
    """

    #: #73: the largest message body the client accepts (as the .NET driver).
    MAX_READ = 1 << 30
    #: Bodies above this size are read in pieces, so memory grows only with
    #: the bytes that arrive (BufferedReader.read(n) allocates n bytes first).
    CHUNK = 1 << 20

    def __init__(self, raw):
        self._raw = raw

    def _malformed(self, msg):
        #  A length the server chose is out of range: the stream is out of
        #  sync, so close it; every later read then fails.
        try:
            self._raw.close()
        except Exception:
            pass
        raise ConnectionClosedError("malformed server message: " + msg)

    def read(self, n=-1):
        if n is None or n < 0:
            self._malformed("negative length %r" % (n,))
        if n > self.MAX_READ:
            self._malformed("length %d exceeds %d" % (n, self.MAX_READ))
        if n <= self.CHUNK:
            data = self._raw.read(n)
        else:
            parts, left = [], n
            while left:
                part = self._raw.read(min(left, self.CHUNK))
                if not part:
                    break
                parts.append(part)
                left -= len(part)
            data = b"".join(parts)
        if n > 0 and len(data) < n:
            raise ConnectionClosedError(
                "server closed the connection (wanted %d bytes, got %d)"
                % (n, len(data)))
        return data

    def __getattr__(self, name):
        if name == "_raw":
            #  Not set yet (for example during copy): do not recurse.
            raise AttributeError(name)
        return getattr(self._raw, name)


class _WatchedRaw(io.RawIOBase):
    """#1025: the raw socket stream under the buffered socket file.

    Every socket read of the connection goes through readinto. The
    connection (``owner``, set after the login) then knows when the reader
    must wait for the server, and when a byte is already here. A cancel
    request sent while the complete answer ('Z' included) is already here
    reaches an idle session, and NPS aborts an open transaction then. So a
    cancel waits until a read finds no byte (Connection._watched_recv)."""

    def __init__(self, sock):
        io.RawIOBase.__init__(self)
        # makefile(buffering=0) gives the plain SocketIO and counts the
        # file on the socket, as makefile("rwb") does.
        self._inner = sock.makefile(mode="rwb", buffering=0)
        self._sockobj = sock
        self._owner = None

    # #1181: owner is a weak reference. CPython's io.BufferedRWPair does not
    # show its reader and writer to the garbage collector. A strong
    # reference from here back to the connection made a cycle that the
    # collector could never free: an abandoned connection kept its session
    # open until the process ended. A dead reference reads as no owner.
    @property
    def owner(self):
        ref = self._owner
        return None if ref is None else ref()

    @owner.setter
    def owner(self, conn):
        self._owner = None if conn is None else weakref.ref(conn)

    def readable(self):
        return True

    def writable(self):
        return True

    def readinto(self, b):
        owner = self.owner
        if owner is None:
            return self._inner.readinto(b)
        return owner._watched_recv(self, b)

    def write(self, b):
        return self._inner.write(b)

    def close(self):
        try:
            self._inner.close()
        finally:
            io.RawIOBase.close(self)


# The socket class at import time (tests patch socket.socket).
_SOCKET_TYPE = socket.socket


def _socket_file(sock):
    """The buffered socket file of a connection (#1025): as
    makefile("rwb") of the socket, but its socket reads go through
    _WatchedRaw."""
    if not isinstance(sock, _SOCKET_TYPE):
        # A test double: a plain socket file, not watched.
        return _ExactFile(sock.makefile(mode="rwb"))
    raw = _WatchedRaw(sock)
    f = _ExactFile(io.BufferedRWPair(raw, raw, io.DEFAULT_BUFFER_SIZE))
    f._watch = raw
    return f


# #1181: the socket files of the open, watched connections. The garbage
# collector runs the finalizers of the objects of one cycle in no fixed
# order. Without this set the BufferedRWPair of an abandoned connection is
# in that cycle, and its finalizer can close the socket file before
# Connection.__del__ runs. close() then cannot send Terminate, and with an
# open result it cannot drain the answer: the socket closes in the middle
# of the answer (NPS 7.2 restarts then). This set keeps the file out of
# the cycle. It holds no reference to the connection (the owner of the
# file is a weak reference). Connection._release_socket_file removes the
# file when the connection closes or takes a new file.
_OPEN_SOCKET_FILES = set()


class DatabaseError(Error):
    """Generic exception raised for errors that are related to the database.
    This exception is currently never raised by smartwire.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class DataError(DatabaseError):
    """Generic exception raised for errors that are due to problems with the
    processed data. smartwire raises it (or a subclass) for a server data
    error (ServerDataError), for a row value that the client cannot read
    (ClientReadError) and for a failed executemany bulk set.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class OperationalError(DatabaseError):
    """
    Generic exception raised for errors that are related to the database's
    operation and not necessarily under the control of the programmer. This
    exception is currently never raised by smartwire.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class IntegrityError(DatabaseError):
    """
    Generic exception raised when the relational integrity of the database is
    affected.  This exception is not currently raised by smartwire.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class InternalError(DatabaseError):
    """Generic exception raised when the database encounters an internal error.
    This is currently only raised when unexpected state occurs in the smartwire
    interface itself, and is typically the result of a interface bug.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class ProgrammingError(DatabaseError):
    """Generic exception raised for programming errors.  For example, this
    exception is raised if more parameter fields are in a query string than
    there are available parameters.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class _ServerErrorMixin(object):
    """#337: the attributes of a server error. NPS sends no SQLSTATE, so
    sqlstate comes from the first active row of error-rules.json that
    matches the server text. sqlstate_source is "rule" then, and rule is
    the rule_order of that row. With no match, sqlstate, sqlstate_source
    and rule are None."""
    sqlstate = None
    sqlstate_source = None
    rule = None


class ServerProgrammingError(_ServerErrorMixin, ProgrammingError):
    """#337: a server error that no rule maps to another class."""


class ServerIntegrityError(_ServerErrorMixin, IntegrityError,
                           ProgrammingError):
    """#337: a constraint error (for example NOT NULL). It also inherits
    from ProgrammingError for one release, so that an old
    `except ProgrammingError` still catches it."""


class ServerDataError(_ServerErrorMixin, DataError, ProgrammingError):
    """#337: a data error (division by zero, value too long, out of
    range). Also a ProgrammingError for one release."""


class ServerOperationalError(_ServerErrorMixin, OperationalError,
                             ProgrammingError):
    """#337: an operational error (for example a failed login). Also a
    ProgrammingError for one release."""


_SERVER_ERROR_CLASSES = {
    "ProgrammingError": ServerProgrammingError,
    "IntegrityError": ServerIntegrityError,
    "DataError": ServerDataError,
    "OperationalError": ServerOperationalError,
}


def _load_error_rules():
    """#337: the rows of error-rules.json (package data), active rows only,
    in rule_order. A missing or broken file is an import error: a silent
    empty table would make every error a ProgrammingError."""
    import json
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "error-rules.json")
    with open(path, encoding="utf8") as f:
        rows = json.load(f)["rules"]
    for row in rows:
        if row["class"] not in _SERVER_ERROR_CLASSES:
            raise ValueError("error-rules.json: rule %s has an unknown class "
                             "%r" % (row["rule_order"], row["class"]))
    return sorted(rows, key=lambda r: r["rule_order"])


# The table that _server_error reads. A caller can add a row at run time.
ERROR_RULES = _load_error_rules()


def server_error_text(text):
    """#337: the server text without the trailing newline and NUL byte."""
    return str(text).rstrip("\x00").rstrip()


# #572: the server texts of a cancelled statement. NPS 7.2 sends the first,
# NPS 11.2 the second (measured live). The second also ends a failed
# external-table load, so a caller must also know that a cancel was sent.
CANCEL_TEXT_72 = "Query was cancelled"
ROLLED_BY_CLIENT = "Transaction rolled back by client"


def _is_cancel_text(text):
    text = str(text)
    return CANCEL_TEXT_72 in text or ROLLED_BY_CLIENT in text


def _server_error(text, default="ProgrammingError", prefix=""):
    """#337: the exception for a server error text. The first active rule
    whose match is in the text gives the class and the SQLSTATE."""
    text = server_error_text(text)
    low = text.lower()
    for row in ERROR_RULES:
        if row.get("is_active") and row["match"].lower() in low:
            exc = _SERVER_ERROR_CLASSES[row["class"]](prefix + text)
            exc.sqlstate = row["sqlstate"]
            exc.sqlstate_source = "rule"
            exc.rule = row["rule_order"]
            return exc
    return _SERVER_ERROR_CLASSES[default](prefix + text)


class NotSupportedError(DatabaseError):
    """Generic exception raised in case a method or database API was used which
    is not supported by the database.
    This exception is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    pass


class QueryTimeoutError(OperationalError):
    """The query timeout (session setting query_timeout, #102) expired and
    the driver cancelled the statement. The connection stays usable."""
    pass


class TransactionAbortedError(InternalError):
    """A statement failed inside the open transaction (#154). NPS ignores
    every later statement of the transaction (tag *ABORT STATE*), so the
    driver refuses them. Call rollback() to end the transaction."""
    sqlstate = "25P02"


class TransactionRolledBackError(OperationalError):
    """commit() did not commit (#154): a statement of the transaction failed,
    or the server answered COMMIT with an error or with ROLLBACK, and the
    transaction is rolled back. COMMIT as SQL text in a failed transaction
    raises it too. A lost connection during COMMIT raises
    CommitOutcomeUnknownError instead (#242): the outcome is not known."""
    sqlstate = "40000"


class CommitOutcomeUnknownError(OperationalError):
    """#242: the connection was lost during the COMMIT round trip (EOF, a
    reset, a broken pipe, a timeout inside the answer). The server may
    have committed before the link went down, and the answer was lost with
    it, so nobody can know the outcome. Read the data again before you run
    the transaction again. sqlstate 08007 (connection failure during
    transaction resolution), as in JDBC."""
    sqlstate = "08007"


class ClientFileError(OperationalError, ProgrammingError):
    """#676: a client-side file of an external-table load or unload could
    not be opened, read, written or closed (an OS error on this machine).
    Before, a load raised ProgrammingError with sqlstate None and an
    unload raised another class, so one handler could not catch both. It
    is an OperationalError; it is also a ProgrammingError, so that code
    that caught the old load error still catches it. sqlstate is 58P01
    (undefined_file) for a missing file or directory and 58030 (io_error)
    for every other OS error; sqlstate_source is "client". os_error is the
    OSError. A local_data_dir refusal is not an OS error and stays a
    ProgrammingError."""
    sqlstate_source = "client"

    def __init__(self, message, os_error):
        super().__init__(message)
        self.os_error = os_error
        self.sqlstate = ("58P01" if isinstance(os_error, FileNotFoundError)
                         else "58030")


class ClientReadError(DataError):
    """#972: the client cannot read a value of a complete row. The server
    statement ran well, so the driver reads the answer to its end (no
    cancel) and raises this error there. It does not fail the open
    transaction: the next statement, commit() and rollback() work.
    sqlstate_source is "client". Only this class is read on to 'Z'; any
    other error of a row takes the rule F recovery."""
    sqlstate_source = "client"


class CharacterDecodeError(ClientReadError):
    """#972: the bytes of a text value in a row cannot be decoded: a CHAR,
    VARCHAR or JSON value under char_varchar_encoding, or an NCHAR,
    NVARCHAR or text-format value that is not valid in the client encoding
    (UTF-8). sqlstate 22021 (character_not_in_repertoire)."""
    sqlstate = "22021"


class DateValueError(ClientReadError):
    """#972: a BC DATE or TIMESTAMP value that Python datetime cannot hold
    (#340, #342). sqlstate 22008 (datetime_field_overflow)."""
    sqlstate = "22008"


# Review NOTE1: errno values that come from a socket, not from a file.
_SOCKET_ERRNOS = frozenset(
    getattr(errno, n) for n in (
        "ECONNRESET", "ECONNABORTED", "ECONNREFUSED", "EPIPE", "ENOTCONN",
        "ETIMEDOUT", "EHOSTUNREACH", "ENETUNREACH", "ENETDOWN",
        "ENETRESET", "EHOSTDOWN", "ESHUTDOWN", "EBADF")
    if hasattr(errno, n))


def _socket_error(exc):
    """True for an OSError that comes from the socket (a reset, a broken
    pipe, a timeout, a TLS error); False for a local file error such as
    ENOSPC or EACCES."""
    import ssl
    if isinstance(exc, (ConnectionError, socket.timeout, ssl.SSLError)):
        return True
    return getattr(exc, "errno", None) in _SOCKET_ERRNOS


class _StreamAbandoned(Exception):
    """#408: close() stops an open result. The rule F recovery cancels the
    query and drains the answer to ReadyForQuery."""


def _check_query_timeout(value, source):
    """#448: query_timeout must be a finite number of seconds in the range
    of the query_timeout row of the session-settings catalog (the same
    limits as the session-setting path). 0 means no limit."""
    row = session_settings.load_catalog().get("query_timeout") or {}
    low = row.get("min", 0)
    high = row.get("max")
    if (isinstance(value, bool) or not isinstance(value, numbers.Real)
            or not math.isfinite(value) or value < low
            or (high is not None and value > high)):
        raise ProgrammingError(
            "query_timeout (from %s) must be a number of seconds from %s to "
            "%s (0 means no limit), not %r; the statement was not sent"
            % (source, low, high, value))


def _as_operational(exc, conn=None):
    """#446: a socket timeout or a lost link during a statement, as a DB-API
    error. The caller chains the original exception. When the driver closed
    the connection (the link is dead, or the drain failed), the error is
    ConnectionClosedError, so that a pool (SQLAlchemy is_disconnect) drops
    the connection. Otherwise the connection stays usable: OperationalError."""
    if conn is not None and getattr(conn, "_sock", 1) is None:
        return ConnectionClosedError(
            "the connection was lost and is closed: %s: %s"
            % (type(exc).__name__, exc))
    if isinstance(exc, socket.timeout):
        what = "the server did not answer within the socket timeout"
    else:
        what = "the connection to the server failed"
    return OperationalError("%s: %s: %s" % (what, type(exc).__name__, exc))


def _link_lost(exc):
    """#242: True for an exception that means the link to the server is
    lost or out of step: EOF, a socket error or a socket timeout."""
    return isinstance(exc, (ConnectionClosedError, EOFError, OSError))


class ArrayContentNotSupportedError(NotSupportedError):
    """
    Raised when attempting to transmit an array where the base type is not
    supported for binary data transfer by the interface.
    """
    pass


class ArrayContentNotHomogenousError(ProgrammingError):
    """
    Raised when attempting to transmit an array that doesn't contain only a
    single type of object.
    """
    pass


class ArrayDimensionsNotConsistentError(ProgrammingError):
    """
    Raised when attempting to transmit an array that has inconsistent
    multi-dimension sizes.
    """
    pass


def Date(year, month, day):
    """Constuct an object holding a date value.
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    :rtype: :class:`datetime.date`
    """
    return date(year, month, day)


def Time(hour, minute, second):
    """Construct an object holding a time value.
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    :rtype: :class:`datetime.time`
    """
    return time(hour, minute, second)


def Timestamp(year, month, day, hour, minute, second):
    """Construct an object holding a timestamp value.
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    :rtype: :class:`datetime.datetime`
    """
    return Datetime(year, month, day, hour, minute, second)


def DateFromTicks(ticks):
    """Construct an object holding a date value from the given ticks value
    (number of seconds since the epoch).
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    :rtype: :class:`datetime.date`
    """
    return Date(*localtime(ticks)[:3])


def TimeFromTicks(ticks):
    """Construct an objet holding a time value from the given ticks value
    (number of seconds since the epoch).
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    :rtype: :class:`datetime.time`
    """
    return Time(*localtime(ticks)[3:6])


def TimestampFromTicks(ticks):
    """Construct an object holding a timestamp value from the given ticks value
    (number of seconds since the epoch).
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    :rtype: :class:`datetime.datetime`
    """
    return Timestamp(*localtime(ticks)[:6])


def Binary(value):
    """Construct an object holding binary data.
    This function is part of the `DBAPI 2.0 specification
    <http://www.python.org/dev/peps/pep-0249/>`_.
    """
    return value


FC_TEXT = 0
FC_BINARY = 1


def _placeholder_positions(query):
    """Return the indexes of each '?' placeholder outside SQL literals,
    quoted identifiers and comments (#80). An unterminated literal,
    identifier or block comment raises ProgrammingError."""
    return [i for i in _code_positions(query) if query[i] == '?']


def _is_statement_list(query):
    """True when the SQL text holds more than one statement: a ';'
    outside literals, quoted identifiers and comments with more code
    after it (#154). A final ';' alone does not count."""
    code = _code_positions(query)
    semis = [i for i in code if query[i] == ';']
    return any(query[i] != ';' and i > semis[0] for i in code) \
        if semis else False


def _block_comment_end(text, i):
    """The index after the end of the block comment that starts at text[i]
    ('/*'), or -1 when it does not end. NPS nests block comments, as
    PostgreSQL does (live on NPS 7.2 and 11.2, review of PR #1110, N6):
    'SELECT 1 /* a /* b */ c */' gives one row, and 'SELECT 2 /* a /* b */'
    gives "Unterminated /* comment"."""
    depth, j, n = 1, i + 2, len(text)
    while j < n:
        if text.startswith("/*", j):
            depth += 1
            j += 2
        elif text.startswith("*/", j):
            depth -= 1
            j += 2
            if depth == 0:
                return j
        else:
            j += 1
    return -1


def _line_comment_end(text, start):
    """The index of the character that ends a '--' comment that starts at
    start: the first CR or LF, or -1 when the comment runs to the end of the
    text. NPS ends the comment at a bare CR as well as at LF (proven live on
    NPS 7.2 and 11.2: 'SELECT 1 AS a --x\\r, 2 AS b' gives two columns). A
    scanner that waits for LF alone reads code as comment, and a ';' after a
    bare CR would pass the check for a fragment of one statement."""
    cr, lf = text.find("\r", start), text.find("\n", start)
    if cr < 0 or (0 <= lf < cr):
        return lf
    return cr


def _code_positions(query):
    """Return the indexes of the code characters of the SQL text: every
    non-blank character outside comments. A literal or quoted identifier
    counts once, at its opening quote. An unterminated literal,
    identifier or block comment raises ProgrammingError."""
    positions = []
    i = 0
    n = len(query)
    while i < n:
        c = query[i]
        if c == "'" or c == '"':
            j = i + 1
            while True:
                k = query.find(c, j)
                if k < 0:
                    raise ProgrammingError(
                        "unterminated %s at offset %d in statement"
                        % ("string literal" if c == "'" else
                           "quoted identifier", i))
                if k + 1 < n and query[k + 1] == c:
                    j = k + 2
                    continue
                positions.append(i)
                i = k + 1
                break
        elif c == '-' and query.startswith('--', i):
            k = _line_comment_end(query, i)
            i = n if k < 0 else k + 1
        elif c == '/' and query.startswith('/*', i):
            # Block comments nest, as on the server (N6 of the PR #1110
            # review). Before, a nested comment was refused here.
            k = _block_comment_end(query, i)
            if k < 0:
                raise ProgrammingError(
                    "unterminated /* comment at offset %d in statement" % i)
            i = k
        else:
            if not c.isspace():
                positions.append(i)
            i += 1
    return positions


def convert_paramstyle(style, query):
    # I don't see any way to avoid scanning the query string char by char,
    # so we might as well take that careful approach and create a
    # state-based scanner.  We'll use int variables for the state.
    OUTSIDE = 0  # outside quoted string
    INSIDE_SQ = 1  # inside single-quote string '...'
    INSIDE_QI = 2  # inside quoted identifier   "..."
    INSIDE_ES = 3  # inside escaped single-quote string, E'...'
    INSIDE_PN = 4  # inside parameter name eg. :name
    INSIDE_CO = 5  # inside inline comment eg. --

    in_quote_escape = False
    in_param_escape = False
    placeholders = []
    output_query = []
    param_idx = map(lambda x: "$" + str(x), count(1))
    state = OUTSIDE
    prev_c = None
    for i, c in enumerate(query):
        if i + 1 < len(query):
            next_c = query[i + 1]
        else:
            next_c = None

        if state == OUTSIDE:
            if c == "'":
                output_query.append(c)
                if prev_c == 'E':
                    state = INSIDE_ES
                else:
                    state = INSIDE_SQ
            elif c == '"':
                output_query.append(c)
                state = INSIDE_QI
            elif c == '-':
                output_query.append(c)
                if prev_c == '-':
                    state = INSIDE_CO
            elif style == "qmark" and c == "?":
                output_query.append("NULL")
            elif style == "numeric" and c == ":" and next_c not in ':=' \
                    and prev_c != ':':
                # Treat : as beginning of parameter name if and only
                # if it's the only : around
                # Needed to properly process type conversions
                # i.e. sum(x)::float
                output_query.append("$")
            elif style == "named" and c == ":" and next_c not in ':=' \
                    and prev_c != ':':
                # Same logic for : as in numeric parameters
                state = INSIDE_PN
                placeholders.append('')
            elif style == "pyformat" and c == '%' and next_c == "(":
                state = INSIDE_PN
                placeholders.append('')
            elif style in ("format", "pyformat") and c == "%":
                style = "format"
                if in_param_escape:
                    in_param_escape = False
                    output_query.append(c)
                else:
                    if next_c == "%":
                        in_param_escape = True
                    elif next_c == "s":
                        state = INSIDE_PN
                        output_query.append(next(param_idx))
                    else:
                        raise InterfaceError(
                            "Only %s and %% are supported in the query.")
            else:
                output_query.append(c)

        elif state == INSIDE_SQ:
            if c == "'":
                if in_quote_escape:
                    in_quote_escape = False
                else:
                    if next_c == "'":
                        in_quote_escape = True
                    else:
                        state = OUTSIDE
            output_query.append(c)

        elif state == INSIDE_QI:
            if c == '"':
                state = OUTSIDE
            output_query.append(c)

        elif state == INSIDE_ES:
            if c == "'" and prev_c != "\\":
                # check for escaped single-quote
                state = OUTSIDE
            output_query.append(c)

        elif state == INSIDE_PN:
            if style == 'named':
                placeholders[-1] += c
                if next_c is None or (not next_c.isalnum() and next_c != '_'):
                    state = OUTSIDE
                    try:
                        pidx = placeholders.index(placeholders[-1], 0, -1)
                        output_query.append("$" + str(pidx + 1))
                        del placeholders[-1]
                    except ValueError:
                        output_query.append("$" + str(len(placeholders)))
            elif style == 'pyformat':
                if prev_c == ')' and c == "s":
                    state = OUTSIDE
                    try:
                        pidx = placeholders.index(placeholders[-1], 0, -1)
                        output_query.append("$" + str(pidx + 1))
                        del placeholders[-1]
                    except ValueError:
                        output_query.append("$" + str(len(placeholders)))
                elif c in "()":
                    pass
                else:
                    placeholders[-1] += c
            elif style == 'format':
                state = OUTSIDE

        elif state == INSIDE_CO:
            output_query.append(c)
            # NPS ends a -- comment at CR as well as at LF (proven live on
            # 7.2 and 11.2); the driver must end it at the same place.
            if c == '\n' or c == '\r':
                state = OUTSIDE

        prev_c = c

    def make_args(vals):
        return vals

    return ''.join(output_query), make_args


EPOCH = Datetime(2000, 1, 1)
EPOCH_TZ = EPOCH.replace(tzinfo=Timezone.utc)
EPOCH_SECONDS = timegm(EPOCH.timetuple())
INFINITY_MICROSECONDS = 2 ** 63 - 1
MINUS_INFINITY_MICROSECONDS = -1 * INFINITY_MICROSECONDS - 1


# data is 64-bit integer representing microseconds since 2000-01-01
def timestamp_recv_integer(data, offset, length):
    micros = q_unpack(data, offset)[0]
    try:
        return EPOCH + Timedelta(microseconds=micros)
    except OverflowError:
        if micros == INFINITY_MICROSECONDS:
            return 'infinity'
        elif micros == MINUS_INFINITY_MICROSECONDS:
            return '-infinity'
        else:
            return micros


# data is double-precision float representing seconds since 2000-01-01
def timestamp_recv_float(data, offset, length):
    return Datetime.utcfromtimestamp(EPOCH_SECONDS + d_unpack(data, offset)[0])


# data is 64-bit integer representing microseconds since 2000-01-01
def timestamp_send_integer(v):
    return q_pack(
        int((timegm(v.timetuple()) - EPOCH_SECONDS) * 1e6) + v.microsecond)


# data is double-precision float representing seconds since 2000-01-01
def timestamp_send_float(v):
    return d_pack(timegm(v.timetuple()) + v.microsecond / 1e6 - EPOCH_SECONDS)


def timestamptz_send_integer(v):
    # timestamps should be sent as UTC.  If they have zone info,
    # convert them.
    return timestamp_send_integer(
        v.astimezone(Timezone.utc).replace(tzinfo=None))


def timestamptz_send_float(v):
    # timestamps should be sent as UTC.  If they have zone info,
    # convert them.
    return timestamp_send_float(
        v.astimezone(Timezone.utc).replace(tzinfo=None))


# return a timezone-aware datetime instance if we're reading from a
# "timestamp with timezone" type.  The timezone returned will always be
# UTC, but providing that additional information can permit conversion
# to local.
def timestamptz_recv_integer(data, offset, length):
    return (data[offset:offset + length]).decode("utf-8")


def timestamptz_recv_float(data, offset, length):
    return (data[offset:offset + length]).decode("utf-8")


def interval_send_integer(v):
    microseconds = v.microseconds
    try:
        microseconds += int(v.seconds * 1e6)
    except AttributeError:
        pass

    try:
        months = v.months
    except AttributeError:
        months = 0

    return qii_pack(microseconds, v.days, months)


def interval_send_float(v):
    seconds = v.microseconds / 1000.0 / 1000.0
    try:
        seconds += v.seconds
    except AttributeError:
        pass

    try:
        months = v.months
    except AttributeError:
        months = 0

    return dii_pack(seconds, v.days, months)


def interval_recv_integer(data, offset, length):
    return (data[offset:offset + length]).decode("utf-8")


def interval_recv_float(data, offset, length):
    return (data[offset:offset + length]).decode("utf-8")


def int8_recv(data, offset, length):
    return int(data[offset:offset + length])


def int2_recv(data, offset, length):
    return int(data[offset:offset + length])


def int4_recv(data, offset, length):
    return int(data[offset:offset + length])


def float4_recv(data, offset, length):
    return float(data[offset:offset + length])


def float8_recv(data, offset, length):
    return float(data[offset:offset + length])


def bytea_send(v):
    return v


# bytea
def bytea_recv(data, offset, length):
    return data[offset:offset + length]


def varbinary_text_in(data, offset, length):
    # #490: on the text-row path (a query with no FROM) NPS sends VARBINARY
    # as the text X'00FF27'. Give bytes, as the table path does (#341). A
    # text in another form raises: wrong bytes must never look like data.
    text = bytes(data[offset:offset + length])
    if len(text) < 3 or text[:2] not in (b"X'", b"x'") or text[-1:] != b"'":
        raise InterfaceError("VARBINARY text is not X'..': %r" % text[:40])
    try:
        return bytes.fromhex(text[2:-1].decode("ascii"))
    except ValueError:
        raise InterfaceError("VARBINARY text is not X'..': %r" % text[:40])


def uuid_send(v):
    return v.bytes


def uuid_recv(data, offset, length):
    return UUID(bytes=data[offset:offset + length])


def bool_send(v):
    return b"\x01" if v else b"\x00"


NULL = i_pack(-1)

NULL_BYTE = b'\x00'


def null_send(v):
    return NULL


def int_in(data, offset, length):
    return int(data[offset: offset + length])


# ---------------------------------------------------------------------------
# REMOTESOURCE auto-adaptation (Smart Associates internal patch)
#
# The set of literals the server accepts for the external-table
# REMOTESOURCE option is compiled into the NPS backend
# (et::ETOptions::setRemoteSource in /nz/kit/sbin/postgres) and differs by
# server generation — verified live July 2026 on NPS 7.2.1.11 (devnz,
# Striper) and NPS 11.2.1.10 (devcp4d):
#
#   * NPS 7.x predates the 'python' client type: REMOTESOURCE 'python'
#     fails to parse ("invalid value for option ..."), BUT the server runs
#     the client-side data channel for an smartwire session when the SQL says
#     REMOTESOURCE 'odbc' or 'jdbc' — its option/client-type cross-check
#     only knows odbc/jdbc/oledb/dotnet/nzsql, so smartwire's client type (13)
#     matches no restriction and passes.
#   * NPS 11.x knows 'python' and ENFORCES the cross-check: 'odbc'/'jdbc'
#     from an smartwire session fail with "Remotesource option of external
#     table was not defined to load/unload using a python client".
#
# No single literal works on both generations, so Cursor.execute rewrites
# REMOTESOURCE 'python'/'odbc'/'jdbc' to whichever value the connected
# server accepts from the client type of the session. The data-channel
# wire protocol is identical either way — the backend-driven 'u'/'U'/'l'
# message handlers below don't depend on the literal. Set
# REMOTESOURCE_AUTOADAPT = False to get stock smartwire behaviour.
#
# The python/odbc split above applies only while the driver announces PYTHON
# (NZPY_CLIENT_TYPE=python). By default it announces ODBC (issue #10,
# see handshake.ANNOUNCED_CLIENT_TYPE), and 'odbc' is then what both
# generations accept. NPS 11 refuses 'python' from an ODBC session.
REMOTESOURCE_AUTOADAPT = True

#  Group 2 is the opening quote. NPS also accepts the value with no quotes
#  (REMOTESOURCE ODBC), so the quote is optional here. The keyword must be a
#  word of its own, and a value with no quotes must be followed by white
#  space, a comma, a bracket or the end: an identifier such as
#  my_remotesource, remotesource.odbc or odbc_table is not the option.
_REMOTESOURCE_RE = re.compile(
    r"(?<![\w$.])(remotesource(?:\s*(?=')|\s+))(')?(python|odbc|jdbc)"
    r"(?(2)'|(?![\w$.'-]))", re.IGNORECASE)
#  REMOTESOURCE is an option of an external table. A statement with no
#  EXTERNAL keyword is never rewritten, so that the text "remotesource python"
#  inside an ordinary string value, a comment or an alias stays as it is.
_EXTERNAL_RE = re.compile(r"\bexternal\b", re.IGNORECASE)
_NPS_VERSION_RE = re.compile(r"(\d+)")
# CATALOG-AND-LOAD.md section 6: the procedure name of callproc(), NAME or
# SCHEMA.NAME. A part is an unquoted identifier or a quoted one with each
# " doubled. Nothing else may reach the SQL text.
_PROC_NAME_PART = r'(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"\x00]|"")+")'
_PROC_NAME_RE = re.compile(
    r"\A" + _PROC_NAME_PART + r"(?:\." + _PROC_NAME_PART + r")?\Z")


def _external_in_code(sql):
    """#344: True when the keyword EXTERNAL is SQL code, not text inside a
    string literal, a quoted identifier or a comment."""
    matches = list(_EXTERNAL_RE.finditer(sql))
    if not matches:
        return False
    try:
        code = set(_code_positions(sql))
    except ProgrammingError:
        return False
    return any(m.start() in code for m in matches)


class Cursor():
    """A cursor object is returned by the :meth:`~Connection.cursor` method of
    a connection. It has the following attributes and methods:
    .. attribute:: arraysize
        This read/write attribute specifies the number of rows to fetch at a
        time with :meth:`fetchmany`.  It defaults to 1.
    .. attribute:: connection
        This read-only attribute contains a reference to the connection object
        (an instance of :class:`Connection`) on which the cursor was
        created.
        This attribute is part of a DBAPI 2.0 extension.  Accessing this
        attribute will generate the following warning: ``DB-API extension
        cursor.connection used``.
    .. attribute:: rowcount
        This read-only attribute contains the number of rows that the last
        ``execute()`` or ``executemany()`` method produced (for query
        statements like ``SELECT``) or affected (for modification statements
        like ``UPDATE``). For a text with several statements it is, after
        ``execute()``, the total of its INSERT, UPDATE and DELETE statements
        (#635); ``nextset()`` gives the count of each later statement.
        The value is -1 if:
        - No ``execute()`` or ``executemany()`` method has been performed yet
          on the cursor.
        - There was no rowcount associated with the last ``execute()``.
        - At least one of the statements executed as part of an
          ``executemany()`` had no row count associated with it.
        - Using a ``SELECT`` query statement on PostgreSQL server older than
          version 9.
        - Using a ``COPY`` query statement on PostgreSQL server version 8.1 or
          older.
        This attribute is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
    .. attribute:: description
        This read-only attribute is a sequence of 7-item sequences.  Each value
        contains information describing one result column.  The 7 items
        returned for each column are (name, type_code, display_size,
        internal_size, precision, scale, null_ok).  Only the first two values
        are provided by the current implementation.
        This attribute is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
    """

    def __init__(self, connection):
        self._c = connection
        self.arraysize = 1
        self.ps = None
        self._row_count = -1
        self._cached_rows = deque()
        # #154: the result sets after the current one, of the last
        # execute(): (ps, rows, rowcount) for each statement, in order.
        self._pending_sets = deque()
        self.notices = deque()
        # Seconds, per statement of this cursor (#102). None uses the
        # connection's query_timeout; 0 means no limit.
        self.query_timeout = None
        # #408: rows for each read of an open result (see FETCH_SIZE).
        self.fetch_size = FETCH_SIZE

        # #408: an error of this cursor's result that came while the driver
        # read the rest for another statement. The next fetch raises it.
        self._stream_error = None
        # #661: the error of a later statement k of a multi-statement text
        # that came while the caller read an earlier, complete set. It
        # belongs to statement k, not to the set the caller reads. It
        # raises after the last complete set ends (see __next__, nextset).
        self._deferred_error = None
        self._deferred_armed = False
        # #661: set by the reader when a statement failed after at least
        # one complete set of the same execute().
        self._sets_before_error = False
        # CATALOG-AND-LOAD.md section 6: the rows that the caller has
        # fetched from the current result set, and the last command tag.
        self._rownumber = 0
        self._status_message = None

    @property
    def rownumber(self):
        """The 0-based index of the next row of the current result set, or
        None when the last statement gave no result set (PEP 249
        extension). nextset() starts the count again at 0."""
        if self.ps is None or len(self.ps.get("row_desc") or ()) == 0:
            return None
        return self._rownumber

    @property
    def statusmessage(self):
        """The command tag of the last statement of the last execute()
        that completed, for example 'INSERT 0 5', or None. NPS sends the
        tag of a query after its rows, and the tag is 'SELECT' with no
        count. When the whole result came in execute() (no more rows than
        cursor.fetch_size), the tag is there at once. A result that
        streams gives its tag when the caller has read the last row; until
        then the value is None. When a later statement of a SQL text
        fails, the value keeps the tag of the last statement that
        completed before it. When the first statement fails, it is None
        (review of PR #1110, N4; checked live on NPS 7.2 and 11.2)."""
        return self._status_message

    def callproc(self, procname, parameters=None):
        """Run the stored procedure procname with CALL procname(?, ...) and
        the parameters as bound values (PEP 249). procname is an identifier
        with an optional schema: NAME, SCHEMA.NAME, or a quoted part such
        as "My Proc". NPS has no OUT parameters, so the return value is a
        copy of the parameters. The value that the procedure returns is
        the result set of the cursor."""
        # The name goes into the SQL text, so it must be a name and
        # nothing more: a check here stops "p(); DROP TABLE t" before the
        # send. The values never go into the text by this code: they are
        # bound as for execute().
        if not isinstance(procname, str) or not _PROC_NAME_RE.match(procname):
            raise ProgrammingError(
                "callproc: %r is not a procedure name (NAME or SCHEMA.NAME; "
                "a quoted part may hold any character except NUL)"
                % (procname,))
        if parameters is None:
            parameters = ()
        if not isinstance(parameters, (list, tuple)):
            raise ProgrammingError(
                "callproc: the parameters must be a list or a tuple, not %s"
                % type(parameters).__name__)
        params = tuple(parameters)
        sql = "CALL %s(%s)" % (procname, ", ".join("?" * len(params)))
        self.execute(sql, params if params else None)
        return params

    @property
    def fetch_size(self):
        """#408: rows for each read of an open result; 0 reads it all."""
        return self._fetch_size

    @fetch_size.setter
    def fetch_size(self, value):
        # #615: the answer reader compared the row count with this value in
        # the middle of an answer: '1000' raised TypeError there and lost
        # the result, -1 and True worked as 1. Check at the assignment.
        if (not isinstance(value, numbers.Integral) or isinstance(value, bool)
                or value < 0):
            raise ProgrammingError(
                "fetch_size must be an integer of 0 or more (got %r)"
                % (value,))
        self._fetch_size = int(value)

    def _end_own_stream(self):
        # #408: see Connection._end_stream. A stand-in connection of a test
        # may have no streams.
        end = getattr(self._c, "_end_stream", None)
        if end is not None:
            end(self)

    def cancel(self):
        """Cancel the statement that this cursor runs now (s.9.6.4).
        Returns False, and sends nothing, when no statement of this cursor
        runs."""
        return self._c._cancel_run(self)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        self.close()

    @property
    def connection(self):
        warn("DB-API extension cursor.connection used", stacklevel=3)
        return self._c

    @property
    def rowcount(self):
        return self._row_count

    description = property(lambda self: self._getDescription())

    def _getDescription(self):
        if self.ps is None:
            return None
        row_desc = self.ps['row_desc']
        if len(row_desc) == 0:
            return None
        columns = []
        for col in row_desc:
            # Column names arrive in the session's client encoding, not
            # necessarily UTF-8 (IBM/nzpy issue #32 maintainer guidance) —
            # a latin-encoded identifier breaks a bare .decode().
            # #342: PEP 249 asks for 7 items: name, type_code,
            # display_size, internal_size, precision, scale, null_ok. NPS
            # sends no reliable size, precision or nullability here (the
            # type modifiers differ between NPS 7.2 and 11.2), so those
            # items are None, as PEP 249 allows.
            columns.append(
                (col["name"].decode(self._c._client_encoding
                                    if self._c else 'utf8'),
                 col["type_oid"], None, None, None, None, None))
        return tuple(columns)

    ##
    # Executes a database operation.  Parameters may be provided as a sequence
    # or mapping and will be bound to variables in the operation.
    # <p>
    # Stability: Part of the DBAPI 2.0 specification.
    def execute(self, operation, args=None, stream=None):
        """Executes a database operation.  Parameters may be provided as a
        sequence, or as a mapping, depending upon the value of
        :data:`smartwire.paramstyle`.
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        :param operation:
            The SQL statement to execute.
        :param args:
            If :data:`paramstyle` is ``qmark``, ``numeric``, or ``format``,
            this argument should be an array of parameters to bind into the
            statement.  If :data:`paramstyle` is ``named``, the argument should
            be a dict mapping of parameters.  If the :data:`paramstyle` is
            ``pyformat``, the argument value may be either an array or a
            mapping.
        :param stream: This is a smartwire extension for use with the PostgreSQL
            `COPY
            <http://www.postgresql.org/docs/current/static/sql-copy.html>`_
            command. For a COPY FROM the parameter must be a readable file-like
            object, and for COPY TO it must be writable.
            .. versionadded:: 1.9.11
        """
        try:
            # #408: the connection reads one result at a time. A result that
            # is still open on the socket must end before a new statement is
            # sent: the rows of this cursor are discarded, the rows of
            # another cursor are kept in memory.
            if self._c is not None:
                self._end_own_stream()
            self.stream = stream
            # clear() also empties the notices of the earlier call, also
            # when this call is refused before the send (rule F).
            self.clear()

            # #187: empty or blank SQL is refused here and nothing is sent.
            # NPS answers it with EmptyQueryResponse, which gave a fake
            # empty row. Comment-only SQL still goes to the server.
            if operation is None or (isinstance(operation, (str, bytes))
                                     and not operation.strip()):
                raise ProgrammingError("the SQL text is empty")

            # #488: refuse SET DATESTYLE before the send. The driver sets
            # DateStyle ISO at connect and parses ISO text only.
            if _sets_datestyle(operation):
                raise NotSupportedError(_DATESTYLE_REFUSED)

            # CATALOG-AND-LOAD.md section 6: inside conn.transaction() the
            # block ends the transaction. A COMMIT or ROLLBACK in the SQL
            # text would end it in the middle, and the rest of the block
            # would run in a new transaction that the caller did not ask
            # for.
            if (getattr(self._c, "_tx_block", False)
                    and _tx_end_statements(
                        operation, rollback_fast_path=True) != (0, 0)):
                raise ProgrammingError(
                    "COMMIT or ROLLBACK in the SQL text inside "
                    "conn.transaction(): the block commits or rolls back "
                    "at its end")

            # #154: the server ignores every statement of a failed
            # transaction except ROLLBACK. Refuse them here, before the
            # REMOTESOURCE version probe can run. COMMIT as SQL text acts
            # as commit(): it rolls back and raises.
            if getattr(self._c, "_tx_failed", False):
                keyword = _first_keyword(operation)
                if keyword == "COMMIT":
                    self._c.commit()
                    raise InternalError("commit() of a failed transaction "
                                        "returned")  # commit() raises
                if keyword != "ROLLBACK":
                    raise TransactionAbortedError(_ABORTED_TEXT)

            # External-table portability: adapt the REMOTESOURCE literal to
            # what this server generation accepts from the announced client
            # type (see the REMOTESOURCE_AUTOADAPT comment above for the why).
            if (REMOTESOURCE_AUTOADAPT and isinstance(operation, str)
                    and _external_in_code(operation)
                    and _REMOTESOURCE_RE.search(operation)):
                operation = self._adapt_remotesource(operation)

            # #146: the state follows the server's command tags, so after
            # commit() or rollback() the next statement opens a new
            # transaction.
            if not self._c.in_transaction and not self._c.autocommit:
                self._probe_before_begin()
                self._c.execute(self, "begin", None)
                if not self._c.in_transaction:
                    raise OperationalError(
                        "BEGIN did not open a transaction (last transaction "
                        "tag %r); the statement was not sent"
                        % self._c._last_tx_tag)
                # statusmessage belongs to the caller's statement, not to
                # the BEGIN that the driver sent before it.
                self._status_message = None
            ends = _tx_end_statements(operation)
            if ends[0]:
                self._execute_text_commit(operation, args, ends)
            else:
                # #408: only the user's own statement streams its rows.
                self._c.execute(self, operation, args,
                                stream_rows=self.fetch_size)
        except AttributeError as e:
            if self._c is None:
                raise InterfaceError("Cursor closed")
            elif self._c._sock is None:
                raise ConnectionClosedError()
            else:
                raise e
        except (OSError, EOFError) as e:
            raise _as_operational(e, self._c) from e
        return self

    def _execute_text_commit(self, operation, args, ends):
        """#243: SQL text with a COMMIT statement gets the checks of
        commit(). ends is (COMMIT statements, ROLLBACK statements).

        The rule, also for multi-statement text: the server answers each
        COMMIT or ROLLBACK statement with one tag COMMIT or ROLLBACK. When
        the answer has more ROLLBACK tags than the text has ROLLBACK
        statements, a COMMIT was answered with ROLLBACK: the server rolled
        the transaction back (for example after an abort that the driver
        did not see). Then TransactionRolledBackError is raised after the
        text ran. Statements after that COMMIT ran in auto-commit.

        A lost connection before every transaction end of the text was
        answered raises CommitOutcomeUnknownError (#242): the server may
        have committed."""
        commits, rollbacks = ends
        c = self._c
        try:
            c.execute(self, operation, args)
        except Exception as exc:
            tags = getattr(c, "_tx_end_tags", None) or {}
            if c._interrupt_rolled_back:
                # Review NOTE2: the ROLLBACK tag is the driver's own.
                raise TransactionRolledBackError(
                    "COMMIT in the SQL text was interrupted (%s) and the "
                    "driver rolled the transaction back: it is not "
                    "committed" % _server_text(exc)) from exc
            if c._commit_ignored:
                raise _commit_ignored_error(c._commit_ignored, exc) from exc
            if (commits == 1 and rollbacks == 0
                    and tags.get(b"COMMIT", 0) == 1
                    and tags.get(b"ROLLBACK", 0) == 0
                    and not _is_statement_list_safe(operation)):
                # Review SHOULD2: one COMMIT statement, and its COMMIT tag
                # arrived: the server committed. A timeout (drained) or a
                # lost link after the tag does not change that; report the
                # commit as commit() does. A dead link raises at its next
                # use. Multi-statement text keeps the raise: statements
                # after the COMMIT may not have run.
                c.log.warning("COMMIT in the SQL text was committed, then "
                              "the statement failed (%r)", exc)
                return
            if tags.get(b"ROLLBACK", 0) > rollbacks:
                raise TransactionRolledBackError(
                    "COMMIT in the SQL text was answered with ROLLBACK, "
                    "then the text failed (%s): the transaction is rolled "
                    "back, not committed" % _server_text(exc)) from exc
            answered = tags.get(b"COMMIT", 0) + tags.get(b"ROLLBACK", 0)
            if ((c._sock is None or _link_lost(exc))
                    and answered < commits + rollbacks):
                c.log.warning("the connection was lost during COMMIT in "
                              "SQL text (%r): the commit outcome is "
                              "unknown", exc)
                raise CommitOutcomeUnknownError(
                    "the connection was lost during COMMIT in the SQL text "
                    "(%s): the commit outcome is unknown; the server may "
                    "have committed the transaction. Read the data again "
                    "before you retry" % _server_text(exc)) from exc
            raise
        if c._commit_ignored:
            raise _commit_ignored_error(c._commit_ignored)
        tags = getattr(c, "_tx_end_tags", None) or {}
        if tags.get(b"ROLLBACK", 0) > rollbacks:
            raise TransactionRolledBackError(
                "COMMIT in the SQL text was answered with ROLLBACK: the "
                "transaction is rolled back, not committed")

    def _nps_major_version(self):
        """Probe the server's major NPS release once per connection and
        cache it there. Returns 0 when the probe fails, which callers treat
        as "unknown — leave the SQL untouched" so a broken probe degrades to
        stock smartwire behaviour instead of masking the real error.
        A failed probe is not cached: the next call probes again (#12)."""
        cached = getattr(self._c, '_nps_major_version', None)
        if cached is not None:
            return cached
        major = 0
        # #154: never inside a transaction. A failed probe there would abort
        # the user's transaction with no visible cause. The probe runs
        # before BEGIN (_probe_before_begin); inside, the version is unknown.
        if getattr(self._c, "in_transaction", False):
            self._c.log.warning(
                "NPS version probe skipped inside a transaction; the "
                "version is unknown")
            return major
        try:
            probe = self._c.cursor()
            # Bypass the public execute() so the probe can never recurse
            # through the REMOTESOURCE rewrite path.
            self._c.execute(
                probe, "select system_software_version from _v_system_info",
                None)
            row = probe.fetchone()
            match = _NPS_VERSION_RE.search(row[0] or '') if row else None
            if match:
                major = int(match.group(1))
        except Exception as exc:
            self._c.log.warning(
                "REMOTESOURCE auto-adapt: NPS version probe failed (%s); "
                "external-table SQL left untouched", exc)
            return major
        self._c._nps_major_version = major
        return major

    def _probe_before_begin(self):
        """#154: a session that announces a client type other than ODBC
        needs the NPS version (REMOTESOURCE, ANALYZE). Probe it once per
        connection before the first BEGIN, so that the probe never runs
        inside the user's transaction."""
        c = self._c
        announced = getattr(c, "_announced_client_type",
                            handshake.ANNOUNCED_CLIENT_TYPE)
        if (announced == handshake.NPSCLIENT_TYPE_ODBC
                or getattr(c, "_nps_major_version", None) is not None
                or getattr(c, "_probed_before_begin", False)):
            return
        c._probed_before_begin = True
        self._nps_major_version()

    def _adapt_remotesource(self, operation):
        """Rewrite REMOTESOURCE 'python'/'odbc'/'jdbc' to the literal the
        connected server accepts from the announced client type: 'python'
        on NPS 11+ (which enforces option == session client type), 'odbc'
        on older releases (which don't know 'python' but serve unknown
        client types under the odbc literal).

        The driver announces ODBC by default (issue #10). 'odbc' is then
        the only value that both generations accept: NPS 7 and NPS 11
        refuse 'python' and 'jdbc' from an ODBC session. The value can have
        quotes or no quotes; the rewrite keeps the form that the SQL has."""
        #  The type that THIS connection announced, not the module value of
        #  the moment: code can change the module value after the connect.
        announced = getattr(self._c, "_announced_client_type",
                            handshake.ANNOUNCED_CLIENT_TYPE)
        if announced == handshake.NPSCLIENT_TYPE_ODBC:
            #  No version probe is necessary.
            target, major = 'odbc', 'any'
        else:
            major = self._nps_major_version()
            if not major:
                return operation
            target = 'python' if major >= 11 else 'odbc'

        # #344: the regex alone also matched text inside string literals,
        # quoted identifiers and comments, so a stored value such as
        # 'set remotesource python' became 'set remotesource odbc'. Rewrite
        # a match only when the keyword REMOTESOURCE is SQL code (the #80
        # lexer). execute() checks that EXTERNAL is SQL code too.
        try:
            code = set(_code_positions(operation))
        except ProgrammingError:
            # The lexer refuses the text (an unterminated literal). Send it
            # as it is: the server reports the syntax error.
            return operation

        def _is_code(pos):
            return pos in code and operation[pos] not in "'\""

        def _replace(m):
            if not _is_code(m.start()):
                return m.group(0)
            quote = m.group(2) or ''
            return m.group(1) + quote + target + quote

        rewritten = _REMOTESOURCE_RE.sub(_replace, operation)
        if rewritten != operation:
            self._c.log.info(
                "REMOTESOURCE auto-adapt: rewrote external-table "
                "remotesource to '%s' for NPS %s server", target, major)
        return rewritten

    def executemany(self, operation, param_sets):
        """Prepare a database operation, and then execute it against all
        parameter sequences or mappings provided.
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        :param operation:
            The SQL statement to execute
        :param parameter_sets:
            A sequence of parameters to execute the statement with. The values
            in the sequence should be sequences or mappings of parameters, the
            same as the args argument of the :meth:`execute` method.
        """
        self.clear()
        rowcounts = []
        sets = iter(param_sets)
        c = self._c
        # #842: the bulk threshold (0 = off); read ahead that many sets.
        bulk_min = getattr(c, "executemany_bulk_rows", 0) or 0
        first = []
        try:
            for item in islice(sets, max(2, bulk_min)):
                first.append(item)
        except Exception as exc:
            # The read-ahead must not move an error of the caller's
            # iterator before the sets that came first (#835): raise it
            # where the per-set path reaches it.
            def _raise_later(err=exc):
                raise err
                yield
            sets = _raise_later()
            bulk_min = 0
        sets = chain(first, sets)
        # #835: under autocommit NPS commits after every statement, and a
        # commit per row made 1000 rows take 143 s on NPS 7.2. For a DML
        # batch of two or more sets the driver opens ONE transaction and
        # commits once. The price: a failure at set k rolls back all sets,
        # so none is committed (the error text says so). One set keeps
        # the plain autocommit path.
        batch_tx = (len(first) > 1 and c is not None
                    and getattr(c, "autocommit", False)
                    and not getattr(c, "in_transaction", False)
                    and _first_keyword(operation) in _BATCH_TX_KEYWORDS
                    # SQL text with its own COMMIT or ROLLBACK would end
                    # the batch transaction in the middle: old path.
                    and _tx_end_statements(operation) == (0, 0))
        self._batch_fail = None
        # #842: a large plain INSERT batch goes through the bulk path. It
        # runs only inside the #835 batch transaction, so a bad row rolls
        # back every set (all-or-nothing).
        bulk = None
        if (batch_tx and bulk_min > 0 and len(first) >= bulk_min
                and isinstance(operation, str)
                and getattr(smartwire, "paramstyle", "qmark") in
                ("qmark", "format")):
            m = _BULK_INSERT_RES[smartwire.paramstyle].match(operation)
            if m is not None:
                bulk = m
        if batch_tx:
            c._autocommit = False
            self._batch_tx = True
        try:
            if bulk is not None:
                # The bulk path loads the sets it can; the sets from the
                # first one it cannot take run one by one after it, in the
                # same transaction.
                done, sets = self._executemany_bulk(c, bulk, sets)
                rowcounts.extend([1] * done)
            if sets is not None:
                self._executemany_sets(operation, sets, rowcounts)
            if batch_tx:
                try:
                    c.commit()
                except Exception as exc:
                    # #835: no set is committed, or (08007) the outcome
                    # is unknown. Never report the rows as done.
                    self._row_count = -1 if isinstance(
                        exc, CommitOutcomeUnknownError) else 0
                    exc.executemany_rowcount = self._row_count
                    raise
        except BaseException as exc:
            if batch_tx:
                self._batch_rb_ok = self._batch_rollback(c)
                # No row is done; only an unknown COMMIT outcome (08007)
                # leaves the row count unknown.
                self._row_count = (-1 if isinstance(
                    exc, CommitOutcomeUnknownError) else 0)
                if self._batch_fail is not None:
                    # The set error text is written only now, after the
                    # ROLLBACK, so that it states the observed outcome.
                    self._executemany_error(*self._batch_fail)
                elif getattr(exc, "executemany_failed_sets", None):
                    # #842: the bulk path names every bad set.
                    exc.executemany_rowcount = 0
                    exc.args = ("%s; %s" % (exc.args[0], (
                        "all sets are rolled back: executemany ran them in "
                        "one transaction, none is committed"
                        if self._batch_rb_ok else
                        "the ROLLBACK was not confirmed, so the driver "
                        "closed the connection; the server rolls back the "
                        "transaction of a closed session")),) + exc.args[1:]
            raise
        finally:
            if batch_tx:
                c._autocommit = True
                self._batch_tx = False

        self._row_count = -1 if -1 in rowcounts else sum(rowcounts)
        return self

    def _executemany_bulk(self, c, m, sets):
        """#842: load the sets of an INSERT batch through an external table
        from a temporary client file. Returns (number of sets loaded,
        iterator of the sets still to run one by one, or None).

        The sets stream into the file (no full copy in memory). At the
        first set that the text form cannot carry exactly (_NotBulk), the
        file ends; the sets before it load in bulk, and that set and the
        rest run one by one in the same transaction. A file setup error
        (local_data_dir missing, full or read-only) logs a WARNING and
        keeps the per-set path. Runs inside the #835 batch transaction;
        the caller commits, or rolls back on an exception."""
        import shutil
        import tempfile
        table, cols = m.group(1), m.group(2)
        width = 1 + m.group(4).count(",")
        # SAMEAS needs the file columns in the table order: the INSERT
        # must name all columns in that order, or none. NPS folds an
        # unquoted name to upper case; a quoted mixed-case column does not
        # match an unquoted name.
        probe = c.cursor()
        probe.execute("SELECT * FROM %s LIMIT 0" % table)
        names = [d[0] for d in (probe.description or ())]
        coltypes = _bulk_columns(probe.ps["row_desc"] if probe.ps else (),
                                 getattr(c, "_varlena64", None))
        probe.close()
        if len(names) != width or (cols is not None and [
                x.strip().upper() for x in cols.split(",")] != names):
            return 0, sets
        root = getattr(c, "_local_data_dir", None)
        try:
            # A private directory (mode 0700), inside local_data_dir when
            # it is set; the data file is created with O_EXCL (#656).
            work = tempfile.mkdtemp(
                prefix="smartwire-bulk-",
                dir=_realpath(root) if root else None)
        except OSError as exc:
            c.log.warning("executemany: the bulk path cannot create its "
                          "temporary directory (%s); the sets run one by "
                          "one (#842)", exc)
            return 0, sets
        try:
            data = os.path.join(work, "rows.txt")
            try:
                fd = os.open(data, os.O_WRONLY | os.O_CREAT | os.O_EXCL |
                             getattr(os, "O_NOFOLLOW", 0) |
                             getattr(os, "O_CLOEXEC", 0) |
                             getattr(os, "O_BINARY", 0), 0o600)
            except OSError as exc:
                c.log.warning("executemany: the bulk path cannot create its "
                              "data file (%s); the sets run one by one "
                              "(#842)", exc)
                return 0, sets
            kept = []          # for a rerun; None past _BULK_RERUN_MAX
            n = 0
            stop = None        # the first set the bulk path cannot take
            with os.fdopen(fd, "w", encoding="ascii", newline="\n") as f:
                for r in sets:
                    try:
                        if not isinstance(r, (list, tuple)) or \
                                len(r) != width:
                            raise _NotBulk("set shape")
                        line = "|".join(_bulk_text(v, coltypes[k])
                                        for k, v in enumerate(r))
                    except _NotBulk as why:
                        c.log.debug("executemany: set %d and later run one "
                                    "by one (%s)", n + 1, why)
                        stop = r
                        break
                    try:
                        f.write(line + "\n")
                    except OSError as exc:
                        if kept is None:
                            raise
                        c.log.warning("executemany: the bulk data file "
                                      "cannot be written (%s); the sets run "
                                      "one by one (#842)", exc)
                        return 0, chain(kept, [r], sets)
                    n += 1
                    if kept is not None:
                        kept.append(r)
                        if len(kept) > _BULK_RERUN_MAX:
                            kept = None
            rest = None if stop is None else chain([stop], sets)
            if n == 0:
                return 0, rest
            sql = ("INSERT INTO %s SELECT * FROM EXTERNAL '%s' SAMEAS %s "
                   "USING (REMOTESOURCE 'odbc' DELIMITER '|' "
                   "ESCAPECHAR '\\' NULLVALUE '\\N' ENCODING 'internal' "
                   "DATESTYLE 'YMD' DATEDELIM '-' CTRLCHARS TRUE "
                   "CRINSTRING TRUE MAXERRORS %d LOGDIR '%s')"
                   % (table, _sql_literal_path(data), table, n,
                      _sql_literal_path(work)))
            # Review of PR #1110 (N2): the guard of the load helper. The
            # server may read only this data file and write its log files
            # only into the work directory; any other file is refused.
            c._ext_expect(data)
            try:
                try:
                    self.execute(sql)
                finally:
                    c._ext_expect_end()
            except Error as exc:
                # A statement error (for example a NUMERIC overflow in the
                # INSERT) names no set. Roll back and run the sets one by
                # one: that error then names the exact set.
                if kept is None or getattr(c, "_sock", None) is None:
                    if kept is None and exc.args and \
                            isinstance(exc.args[0], str):
                        exc.args = ("%s [executemany: the bulk load of %d "
                                    "sets failed; the batch is too large to "
                                    "run again one by one, so the failed "
                                    "set is not known]" % (exc.args[0], n),
                                    ) + exc.args[1:]
                    raise
                c.log.warning("executemany: the bulk load failed (%s); the "
                              "driver rolls back and runs the sets one by "
                              "one (#842)", exc)
                if not self._batch_rollback(c):
                    raise
                return 0, (iter(kept) if rest is None else chain(kept, rest))
            loaded = self._row_count
            c.log.info("executemany: %d sets loaded through an external "
                       "table (#842)", loaded)
            if loaded == n:
                return n, rest
            raise self._bulk_bad_rows(work, n, loaded)
        finally:
            try:
                shutil.rmtree(work)
            except OSError as exc:
                c.log.warning("executemany: cannot remove the temporary "
                              "directory %r: %s", work, exc)

    def _bulk_bad_rows(self, work, n, loaded):
        """#842: the error for a bulk load that skipped rows. The set
        numbers come from the "Found bad records" list of the .nzlog file;
        its input row number is the set number."""
        bad = []
        for name in sorted(os.listdir(work)):
            if not name.endswith(".nzlog") and ".nzlog." not in name:
                continue
            with open(os.path.join(work, name), encoding="utf-8",
                      errors="replace") as f:
                for line in f:
                    hit = _BULK_BAD_RE.match(line)
                    if hit:
                        bad.append((int(hit.group(1)), int(hit.group(2)),
                                    hit.group(3).strip(),
                                    hit.group(4).strip()))
        missing = n - (loaded if loaded >= 0 else 0)
        if bad and len(bad) == missing:
            # EXCEPTION PRIVACY (review of jdbc #1117): the server reason
            # can quote the field content; the message holds its error
            # class only. The full reason is in exc.bad_rows.
            shown = "; ".join(
                "set %d (column %d, %s) refused by the server" % (
                    b[0], b[1], b[2])
                for b in bad[:10])
            more = "" if len(bad) <= 10 else "; and %d more" % (len(bad) - 10)
            text = ("executemany: %d of %d parameter sets failed: %s%s"
                    % (len(bad), n, shown, more))
            sets = [b[0] for b in bad]
        else:
            text = ("executemany: the server loaded %d of %d parameter "
                    "sets, and the driver cannot name the failed sets "
                    "(the load log lists %d)" % (loaded, n, len(bad)))
            sets = [b[0] for b in bad] or [0]
        exc = DataError(text)
        exc.bad_rows = [{"row": b[0], "column": b[1], "type": b[2],
                         "reason": b[3]} for b in bad]
        exc.executemany_failed_sets = sets
        exc.executemany_failed_set = sets[0]
        exc.executemany_rowcount = 0
        return exc

    def _batch_rollback(self, c):
        """#835: end the batch transaction after a failure. Returns True
        when no transaction is open afterwards (the ROLLBACK is confirmed,
        or none was needed). When the ROLLBACK is not confirmed on a live
        socket, the connection is closed: otherwise later autocommit
        statements would run inside the old transaction and never commit.
        The server rolls back the transaction of a closed session."""
        if getattr(c, "_sock", None) is None:
            return False
        if not c.in_transaction:
            return True
        try:
            c._send_rollback()
        except Exception as rb_exc:
            c.log.error("executemany: ROLLBACK of the batch transaction "
                        "failed, the driver closes the connection: %s",
                        rb_exc)
            try:
                c.close()
            except Exception as close_exc:
                c.log.warning("executemany: close after the failed "
                              "ROLLBACK failed: %s", close_exc)
                c._sock = None
            return False
        # Only a confirmed ROLLBACK ends the failed state.
        c._tx_failed = False
        return True

    def _executemany_sets(self, operation, sets, rowcounts):
        for parameters in sets:
            try:
                self.execute(operation, parameters)
            except Exception as exc:
                # #671: the sets before the failed one ran, and under
                # autocommit they are committed. Before, rowcount was -1
                # and the error said nothing of them, so a retry of the
                # whole batch inserted duplicates. Now rowcount is the total
                # of the sets that ran, and the error says which set failed
                # and what happened to the sets before it.
                done = -1 if -1 in rowcounts else sum(rowcounts)
                self._row_count = done
                if isinstance(exc, Error):
                    if getattr(self, "_batch_tx", False):
                        # #835: the text waits for the ROLLBACK outcome.
                        self._batch_fail = (exc, len(rowcounts), done)
                    else:
                        self._executemany_error(exc, len(rowcounts), done)
                raise
            rowcounts.append(self._row_count)

    def _executemany_error(self, exc, ran, rows):
        """#671: add to exc the index of the failed parameter set
        (executemany_failed_set, 1-based) and the row total of the sets
        before it (executemany_rowcount), and say both in its text."""
        exc.executemany_failed_set = ran + 1
        exc.executemany_rowcount = rows
        if ran == 0:
            done = "no set ran before it"
        else:
            c = self._c
            what = "%d rows" % rows if rows != -1 else "row count unknown"
            if getattr(self, "_batch_tx", False):
                # #835: the batch ran in one transaction, and executemany
                # rolls it back before the error reaches the caller.
                exc.executemany_rowcount = 0
                self._row_count = 0
                if getattr(self, "_batch_rb_ok", False):
                    state = ("they are rolled back: executemany ran all "
                             "sets in one transaction, none is committed")
                else:
                    state = ("the ROLLBACK of the batch transaction was not "
                             "confirmed, so the driver closed the "
                             "connection; executemany ran all sets in one "
                             "transaction, and the server rolls back the "
                             "transaction of a closed session")
            elif c is None or getattr(c, "_sock", None) is None:
                state = ("the connection is closed; under autocommit they "
                         "are committed, in a transaction they are rolled "
                         "back")
            elif getattr(c, "autocommit", False):
                state = "they are committed (autocommit)"
            elif getattr(c, "_tx_failed", False):
                state = ("they are not committed: the error aborted the "
                         "transaction, call rollback()")
            else:
                state = ("they are not committed: they are in the open "
                         "transaction, call commit() or rollback()")
            done = "sets 1 to %d ran (%s); %s" % (ran, what, state)
        note = "executemany: parameter set %d failed; %s" % (ran + 1, done)
        if exc.args and isinstance(exc.args[0], str):
            exc.args = ("%s [%s]" % (exc.args[0], note),) + exc.args[1:]
        else:
            exc.args = exc.args + (note,)

    def fetchone(self):
        """Fetch the next row of a query result set.
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        :returns:
            A row as a sequence of field values, or ``None`` if no more rows
            are available.
        """
        try:
            return next(self)
        except StopIteration:
            return None
        except (TypeError, AttributeError) as e:
            self._unexecuted(e)

    def fetchmany(self, num=None):
        """Fetches the next set of rows of a query result.
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        :param size:
            The number of rows to fetch when called.  If not provided, the
            :attr:`arraysize` attribute value is used instead.
        :returns:
            A sequence, each entry of which is a sequence of field values
            making up a row.  If no more rows are available, an empty sequence
            will be returned.
        """
        size = self.arraysize if num is None else num
        # #407: islice raises a bare ValueError for a negative size. Raise
        # the DB-API error instead.
        if isinstance(size, int) and not isinstance(size, bool) and size < 0:
            raise ProgrammingError(
                "fetchmany size must not be negative: %r" % (size,))
        try:
            return tuple(islice(self, size))
        except TypeError as e:
            self._unexecuted(e)

    def fetchall(self):
        """Fetches all remaining rows of a query result.
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        :returns:
            A sequence, each entry of which is a sequence of field values
            making up a row.
        """
        try:
            return tuple(self)
        except TypeError as e:
            self._unexecuted(e)

    def fetch_arrow(self):
        """The rest of the result set as a pyarrow Table (typed columns).
        Needs pip install 'smartwire[arrow]'."""
        from smartwire import _arrow
        return _arrow.fetch_arrow(self)

    def fetch_dataframe(self):
        """The rest of the result set as a pandas DataFrame with
        Arrow-backed dtypes. Needs pip install 'smartwire[pandas]'."""
        from smartwire import _arrow
        return _arrow.fetch_dataframe(self)

    def _unexecuted(self, exc):
        """#408: a TypeError or AttributeError means "not executed" only
        when no statement ran. A streamed fetch decodes rows, and a decode
        error there must reach the caller as itself."""
        if self.ps is None:
            raise ProgrammingError(
                "attempting to use unexecuted cursor") from exc
        raise exc

    def nextset(self):
        """Go to the next result set of the last execute() (#154).
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        A SQL text with more than one statement gives one result set for
        each statement, in order, also for a statement without rows (its
        description is None and its rowcount is the update count).
        execute() makes the first set current. nextset() discards the
        unread rows of the current set and returns True, or returns None
        when no set follows (the current set stays). cursor.notices holds
        the notices of all statements of the execute().
        """
        if self._c is None:
            raise InterfaceError("Cursor closed")
        if self.ps is None:
            raise ProgrammingError("A query hasn't been issued.")
        # #408: read the rest of a streamed set (its rows are discarded),
        # so that the sets after it are known.
        self._end_own_stream()
        if not self._pending_sets:
            # #661: no complete set follows, so the deferred error of the
            # failed statement is the answer: raise it here, once.
            if self._deferred_error is not None:
                exc, self._deferred_error = self._deferred_error, None
                self._deferred_armed = False
                self._cached_rows.clear()
                raise exc
            return None
        self.ps, self._cached_rows, self._row_count = \
            self._pending_sets.popleft()
        self._deferred_armed = False
        self._rownumber = 0
        return True

    def close(self):
        """Closes the cursor.
        This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        """
        if self._c is not None:
            # #408: read the rest of an open result, so that the connection
            # stays in step. A socket close under a running query restarts
            # NPS 7.2 (#188), so the driver never stops a result that way.
            try:
                self._end_own_stream()
            finally:
                self._c = None
        # #407: a closed cursor must not hand out the rows it still holds.
        self._cached_rows.clear()
        self._pending_sets = deque()

    def __iter__(self):
        """A cursor object is iterable to retrieve the rows from a query.
        This is a DBAPI 2.0 extension.
        """
        return self

    def setinputsizes(self, sizes):
        """This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_, however, it is not
        implemented by smartwire.
        """
        pass

    def setoutputsize(self, size, column=None):
        """This method is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_, however, it is not
        implemented by smartwire.
        """
        pass

    def __next__(self):
        # #407: PEP 249 says every operation on a closed cursor raises an
        # Error. execute() already does; fetch must as well.
        if self._c is None:
            raise InterfaceError("Cursor closed")
        while True:
            try:
                row = self._cached_rows.popleft()
            except IndexError:
                pass
            else:
                self._rownumber += 1
                return row
            if self._stream_error is not None:
                exc, self._stream_error = self._stream_error, None
                raise exc
            if self._deferred_error is not None and not self._pending_sets:
                # #661: the last complete set has ended. The first empty
                # fetch ends normally, so that fetchall() returns every row
                # it read. The fetch after it raises the error of the
                # failed statement. Before, the error raised inside the
                # fetchall() of set 1 and the rows it had read were lost.
                if self._deferred_armed:
                    exc, self._deferred_error = self._deferred_error, None
                    self._deferred_armed = False
                    raise exc
                self._deferred_armed = True
                break
            # #408: the buffer is empty. When this cursor's result is still
            # open on the socket, read the next batch; an error that the
            # server sent after the rows raises here.
            more = getattr(self._c, "_stream_more", None)
            try:
                if more is None or not more(self):
                    break
            except (OSError, EOFError) as e:
                raise _as_operational(e, self._c) from e
            except DatabaseError as e:
                # #661: a later statement failed after the set of this
                # fetch was complete. The rows of the complete sets are
                # now in the cursor; deliver them first.
                if not self._sets_before_error:
                    raise
                self._sets_before_error = False
                self._deferred_error = e
                self._deferred_armed = False
        if self.ps is None:
            raise ProgrammingError("A query hasn't been issued.")
        elif len(self.ps['row_desc']) == 0:
            raise ProgrammingError("no result set")
        raise StopIteration()

    def clear(self):
        # #407: arraysize is a setting of the application (PEP 249). It
        # survives execute(); only __init__ sets the default of 1.
        self.ps = None
        self._row_count = -1
        self._cached_rows.clear()
        self._pending_sets = deque()
        self._stream_error = None
        self._deferred_error = None
        self._deferred_armed = False
        self._sets_before_error = False
        self.notices.clear()
        self._rownumber = 0
        self._status_message = None


# Message codes
NOTICE_RESPONSE = b"N"
AUTHENTICATION_REQUEST = b"R"
PARAMETER_STATUS = b"S"
BACKEND_KEY_DATA = b"K"
READY_FOR_QUERY = b"Z"
ROW_DESCRIPTION = b"T"
ERROR_RESPONSE = b"E"
DATA_ROW = b"D"
COMMAND_COMPLETE = b"C"
PARSE_COMPLETE = b"1"
BIND_COMPLETE = b"2"
CLOSE_COMPLETE = b"3"
PORTAL_SUSPENDED = b"s"
NO_DATA = b"n"
PARAMETER_DESCRIPTION = b"t"
NOTIFICATION_RESPONSE = b"A"
COPY_DONE = b"c"
COPY_DATA = b"d"
COPY_IN_RESPONSE = b"G"
COPY_OUT_RESPONSE = b"H"
EMPTY_QUERY_RESPONSE = b"I"

BIND = b"B"
PARSE = b"P"
EXECUTE = b"E"
FLUSH = b'H'
SYNC = b'S'
PASSWORD = b'p'
DESCRIBE = b'D'
TERMINATE = b'X'
CLOSE = b'C'


MAX_NOTICES = 100
MAX_NOTICE_BYTES = 1 << 20
# Rule F2: the longest time to drain an interrupted answer to ReadyForQuery.
DRAIN_SECONDS = 10
# After a server error: the idle limit is drain_timeout (60 s by default);
# all frames together must end within this many times it.
_DRAIN_TOTAL_FACTOR = 5

# A context manager that does nothing (a connection with no cancel lock).
_NO_LOCK = contextlib.nullcontext()
# #408: the rows that the driver reads from the socket at one time for a
# result. execute() returns after the first batch, and each fetch reads the
# next batch when it needs one, so the memory does not grow with the result.
# Cursor.fetch_size changes it for one cursor; 0 reads the whole result in
# execute() (the behaviour before #408).
FETCH_SIZE = 1000
# #1181: an RLock, not a Lock. _cancel_cv() and _exec_lock() held this lock
# while they made a new lock object. The garbage collector can run at that
# allocation and call Connection.__del__ of ANOTHER, abandoned connection on
# the same thread. Its close() needs this lock again. A plain Lock made the
# thread wait for itself forever. The objects are now made before the lock;
# the RLock stays as a second guard. The two connections are different
# objects, so a re-entry changes nothing twice.
_EXEC_LOCK_INIT = threading.RLock()


_ABORTED_TEXT = ("the transaction is aborted because a statement in it "
                 "failed; call rollback() before the next statement")


# #835: the statements that executemany() batches in one transaction under
# autocommit. Other statements (DDL, GROOM, ...) keep one commit each.
_BATCH_TX_KEYWORDS = frozenset(("INSERT", "UPDATE", "DELETE"))


def _first_keyword(sql):
    """#154: the first keyword of the SQL text (str or bytes), after blanks
    and comments, in upper case; "" when there is none."""
    if isinstance(sql, (bytes, bytearray)):
        sql = bytes(sql).decode("utf8", "replace")
    if not isinstance(sql, str):
        return ""
    i, n = 0, len(sql)
    while i < n:
        if sql[i].isspace():
            i += 1
        elif sql.startswith("--", i):
            e = _line_comment_end(sql, i)
            i = n if e < 0 else e + 1
        elif sql.startswith("/*", i):
            e = _block_comment_end(sql, i)
            if e < 0:
                return ""
            i = e
        else:
            break
    j = i
    while j < n and (sql[j].isalnum() or sql[j] == "_"):
        j += 1
    return sql[i:j].upper()


# #977: the first keywords of a statement that leaves the session as it
# was, so that a pool can give the session to the next caller. Every other
# keyword (SET, RESET, CALL, EXEC, EXECUTE, LOCK, ...) changes the session
# or can change it: fail closed (the rule of the .NET pool, PR #1036).
_SESSION_CLEAN_KEYWORDS = frozenset((
    "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "BEGIN",
    "START", "COMMIT", "END", "ROLLBACK", "ABORT", "SHOW", "EXPLAIN", "DROP",
    "GRANT", "REVOKE", "COMMENT", "GROOM", "GENERATE", "CREATE", "ALTER"))
# A temporary table lives as long as the session.
_TEMP_WORDS = frozenset(("TEMP", "TEMPORARY", "GLOBAL", "LOCAL"))


def _quoted_name_at(sql, i):
    """The content of the double-quoted identifier that starts at index i,
    with "" read as one quote. _code_positions has already checked that it
    is terminated."""
    out, j = [], i + 1
    while True:
        k = sql.find('"', j)
        out.append(sql[j:k])
        if k + 1 < len(sql) and sql[k + 1] == '"':
            out.append('"')
            j = k + 2
            continue
        return "".join(out)


def _statement_words(sql, quoted_names=False):
    """#977: the words (upper case) of each statement of the SQL text,
    outside literals and comments. A literal or quoted identifier is the
    word "'" or '"'. Raises ProgrammingError when the text cannot be split
    (an unterminated literal or block comment).

    quoted_names=True: a quoted identifier is the word of its content in
    upper case ("" is one quote), so that "DATESTYLE" and "datestyle" read
    as DATESTYLE. NPS reads a quoted parameter name of SET that way (review
    S2 of #1126)."""
    statements, words, word, last = [], [], [], -2
    for i in _code_positions(sql):
        c = sql[i]
        if c.isalnum() or c == "_":
            if word and i != last + 1:
                words.append("".join(word).upper())
                word = []
            word.append(c)
            last = i
            continue
        if word:
            words.append("".join(word).upper())
            word = []
        if c == ";":
            if words:
                statements.append(words)
            words = []
        elif c == '"' and quoted_names:
            words.append(_quoted_name_at(sql, i).upper())
        elif c in "'\"":
            words.append(c)
    if word:
        words.append("".join(word).upper())
    if words:
        statements.append(words)
    return statements


def _changes_session(sql):
    """#977: True when the SQL text can change the session beyond the
    transaction (session settings, temporary tables, procedures). Fail
    closed: an unknown keyword or a text that cannot be split counts as a
    change."""
    if isinstance(sql, (bytes, bytearray)):
        sql = bytes(sql).decode("utf8", "replace")
    if not isinstance(sql, str):
        return True
    try:
        statements = _statement_words(sql)
    except ProgrammingError:
        return True
    for words in statements:
        first = words[0]
        if first not in _SESSION_CLEAN_KEYWORDS:
            return True
        second = words[1] if len(words) > 1 else ""
        if first in ("CREATE", "ALTER") and not second:
            # Review N1: a bare CREATE or ALTER says nothing about what it
            # changes: fail closed (as the .NET pool).
            return True
        if first == "CREATE" and second in _TEMP_WORDS:
            return True
        if first == "ALTER" and second == "SESSION":
            return True
        if first in ("SELECT", "WITH"):
            # SELECT ... INTO TEMP t makes a temporary table (measured on
            # NPS 7.2 and 11.2 by the .NET pool work, PR #1036).
            for k in range(len(words) - 1):
                if words[k] == "INTO" and words[k + 1] in _TEMP_WORDS:
                    return True
    return False


_TX_END_WORD_RE = re.compile(r"\b(commit|end)\b", re.IGNORECASE)
_TX_ROLLBACK_WORD_RE = re.compile(r"\b(rollback|abort)\b", re.IGNORECASE)


def _commit_ignored_error(notices, exc=None):
    """#282: the error for a COMMIT that the server answered with the
    notice "COMMIT ignored": it rolled back."""
    text = "COMMIT was ignored by the server: the transaction is rolled " \
        "back, not committed (server notice: %s)" % "; ".join(notices)
    if exc is not None:
        text += "; then the statement failed (%s)" % _server_text(exc)
    return TransactionRolledBackError(text)


def _is_statement_list_safe(sql):
    """_is_statement_list for str or bytes; True (a list) when the text
    cannot be split, so that a caller never treats it as one statement."""
    if isinstance(sql, (bytes, bytearray)):
        sql = bytes(sql).decode("utf8", "replace")
    try:
        return _is_statement_list(sql)
    except ProgrammingError:
        return True


# #842: executemany of a large INSERT batch loads the rows through an
# external table (REMOTESOURCE) from a temporary client file: one
# statement instead of one round trip per row (1000 rows on NPS 11.2:
# 0.7 s instead of 12 s). Only a plain "INSERT INTO t [(all columns)]
# VALUES (?, ..., ?)" with positional sets qualifies.
def _bulk_insert_re(ph):
    """#842: the plain INSERT that the bulk path takes, with only the
    placeholder ph of the active paramstyle: a statement that fails on the
    per-set path must not pass on the bulk path."""
    ph = re.escape(ph)
    return re.compile(
        r"^\s*INSERT\s+INTO\s+([A-Za-z_][A-Za-z0-9_$]*"
        r"(?:\.[A-Za-z_][A-Za-z0-9_$]*){0,2})\s*"
        r"(?:\(\s*([A-Za-z_][A-Za-z0-9_$]*(?:\s*,\s*[A-Za-z_][A-Za-z0-9_$]*)*)"
        r"\s*\))?\s*VALUES\s*\(\s*(" + ph + r")((?:\s*,\s*" + ph +
        r")*)\s*\)\s*;?\s*$", re.IGNORECASE)


_BULK_INSERT_RES = {"qmark": _bulk_insert_re("?"),
                    "format": _bulk_insert_re("%s")}
# #842: the sets that the bulk path keeps in memory, so that a statement
# error can run them again one by one (the error then names the set).
# A larger batch streams with no copy; its statement error names no set.
_BULK_RERUN_MAX = 50000
# A line of the "Found bad records" list of an .nzlog file:
#   1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]
_BULK_BAD_RE = re.compile(
    r"^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$")


class _NotBulk(Exception):
    """#842: a value or a statement that the bulk path does not take; the
    batch runs on the per-set path."""


# #842: the column types (type OID) that the bulk path loads, and the
# Python types it takes for each. Any other column or value type keeps the
# per-set path, so that the server sees the same value as a bound one.
_BULK_INT_OIDS = frozenset((2500, 21, 23, 20))        # BYTEINT .. BIGINT
_BULK_TEXT_OIDS = frozenset((1042, 1043, 2522, 2530))  # (N)CHAR, (N)VARCHAR


def _bulk_columns(row_desc, varlena64):
    """#842: [(type OID, NUMERIC scale or None)] of the probe result. The
    scale decoding is the measured one of python-async #577: the typmod
    has a header of 12 (NPS 7.2) or 16 (64-bit varlena, NPS 11.2)."""
    cols = []
    for f in row_desc:
        oid, scale = f["type_oid"], None
        tm = f.get("type_modifier", -1)
        if oid == 1700 and varlena64 is not None and tm is not None:
            off = 16 if varlena64 else 12
            if tm >= off:
                sc = (tm & 0xFFFF) - off
                if 0 <= sc <= (tm >> 16):
                    scale = sc
        cols.append((oid, scale))
    return cols


def _bulk_number(v):
    """#842: the positional text of an int, float or Decimal, and its
    number of digits after the point. The external-table parser refuses
    an exponent (measured: "1e-07" in a NUMERIC column)."""
    if isinstance(v, bool):
        raise _NotBulk("bool for a number column")
    if isinstance(v, int):
        return str(v), 0
    if isinstance(v, float):
        if v != v or v in (float("inf"), float("-inf")):
            raise _NotBulk("float %r" % v)
        v = Decimal(repr(v))
    if not isinstance(v, Decimal) or not v.is_finite():
        raise _NotBulk("value %r" % (v,))
    if not -30 <= v.adjusted() <= 38:
        raise _NotBulk("Decimal %r" % v)
    text = format(v, "f")
    return text, (len(text) - text.index(".") - 1) if "." in text else 0


def _bulk_text(v, col=None):
    """#842: the external-table text of one bound value for a column
    (type OID, NUMERIC scale). The file uses DELIMITER '|', ESCAPECHAR
    '\\' and NULLVALUE '\\N': a NULL is the unescaped two characters \\N,
    and every backslash, '|', CR and LF of a value is escaped, so a value
    never reads as NULL or as a delimiter. Raises _NotBulk when the value
    and the column type do not pair exactly as on the bound path: for
    example a NUMERIC value with more digits after the point than the
    scale (the bound path rounds it, the external table refuses it)."""
    if v is None:
        return "\\N"
    oid, scale = col if col is not None else (None, None)
    if oid is None:
        pass
    elif oid in _BULK_INT_OIDS:
        if isinstance(v, bool) or not isinstance(v, int):
            raise _NotBulk("%s for an integer column" % type(v).__name__)
    elif oid == 1700:
        text, places = _bulk_number(v)
        if places and (scale is None or places > scale):
            raise _NotBulk("more digits after the point than the scale")
        return text
    elif oid in (700, 701):
        return _bulk_number(v)[0]
    elif oid == 16:
        if not isinstance(v, bool):
            raise _NotBulk("%s for a BOOLEAN column" % type(v).__name__)
    elif oid == 1082:
        if type(v) is not date:
            raise _NotBulk("%s for a DATE column" % type(v).__name__)
    elif oid in (1114, 1184):
        if not isinstance(v, Datetime):
            raise _NotBulk("%s for a TIMESTAMP column" % type(v).__name__)
    elif oid == 1083:
        if not isinstance(v, datetime.time):
            raise _NotBulk("%s for a TIME column" % type(v).__name__)
    elif oid in _BULK_TEXT_OIDS:
        if not isinstance(v, str):
            raise _NotBulk("%s for a text column" % type(v).__name__)
    else:
        raise _NotBulk("column type %d" % oid)
    if isinstance(v, bool):
        return "1" if v else "0"
    if isinstance(v, (int, float, Decimal)):
        return _bulk_number(v)[0]
    if isinstance(v, Datetime):
        if v.tzinfo is not None:
            raise _NotBulk("aware datetime")
        # A pandas.Timestamp with nanoseconds writes 9 digits; the bound
        # path keeps microseconds: per-set path.
        if getattr(v, "nanosecond", 0):
            raise _NotBulk("nanoseconds")
        return v.isoformat(sep=" ")
    if isinstance(v, date):
        return v.isoformat()
    if isinstance(v, datetime.time):
        if v.tzinfo is not None:
            raise _NotBulk("aware time")
        return v.isoformat()
    if isinstance(v, str):
        # Non-ASCII text depends on the column type (LATIN9 CHAR/VARCHAR,
        # UTF-8 NCHAR/NVARCHAR) and a NUL cannot travel: per-set path.
        if not v.isascii() or "\0" in v:
            raise _NotBulk("text")
        return (v.replace("\\", "\\\\").replace("|", "\\|")
                .replace("\r", "\\\r").replace("\n", "\\\n"))
    raise _NotBulk(type(v).__name__)


def _no_verbatim_prefix(p):
    """A Windows path without the verbatim prefix \\\\?\\ (or \\\\?\\UNC\\).
    On Windows os.path.realpath can give a path with this prefix, for
    example a long path or a path under a prefixed local_data_dir. The
    driver puts the path into SQL, NPS sends it back in its file request,
    and the driver compares the two. The prefix is for the Win32 API only:
    it must not go into SQL, and both sides of a compare must have the
    same form (review of the Rust port #1118). A POSIX path never starts
    with a backslash, so this is the same on every platform."""
    if p.startswith("\\\\?\\UNC\\"):
        return "\\\\" + p[8:]
    if p.startswith("\\\\?\\"):
        return p[4:]
    return p


def _realpath(p):
    """os.path.realpath without the Windows verbatim prefix. The driver
    compares a path that it resolves with the path in the SQL and with
    the path that NPS sends back, and those never have the prefix. Every
    containment and file check resolves its paths here, so both sides of
    each compare have one form. Found live on Windows: with local_data_dir
    \\\\?\\D:\\data the load's own file D:\\data\\...\\rows.txt was "outside
    local_data_dir".

    The prefix goes BEFORE the resolve too (review S1 of #1126). On Python
    3.9 and 3.10, ntpath.normpath leaves a \\\\?\\ path as it is, '..'
    included. So the server path \\\\?\\D:\\data\\..\\..\\x resolved to
    itself, and the strip after it gave D:\\data\\..\\..\\x: it starts with
    the root D:\\data\\ and passed the inside-root check. Without the prefix
    realpath removes the '..' first. The strip after the resolve stays,
    because realpath can add the prefix (a long path)."""
    return _no_verbatim_prefix(os.path.realpath(_no_verbatim_prefix(p)))


def _sql_literal_path(p):
    """#842: a client path as an SQL string literal body, without the
    Windows verbatim prefix (_no_verbatim_prefix)."""
    return _no_verbatim_prefix(p).replace("'", "''")


def _tx_end_statements(sql, rollback_fast_path=False):
    """#243: (number of COMMIT statements, number of ROLLBACK statements)
    of the SQL text. COMMIT, COMMIT WORK and END count as COMMIT; ROLLBACK
    and ABORT as ROLLBACK. Statements are split at the ';' outside
    literals, quoted identifiers and comments. When the text cannot be
    split (an unterminated literal or comment), the COMMIT count is
    the first keyword and the ROLLBACK count is every ROLLBACK or ABORT
    word, so that the check can only miss a case.

    rollback_fast_path=True (CATALOG-AND-LOAD.md section 6): the fast path
    also looks for a ROLLBACK or ABORT word, so that a text with only a
    ROLLBACK is counted too. The #243 callers need only the COMMIT count."""
    if isinstance(sql, (bytes, bytearray)):
        sql = bytes(sql).decode("utf8", "replace")
    if not isinstance(sql, str):
        return (0, 0)
    # Fast path: most SQL has no COMMIT or END word, and a full scan of a
    # large statement (a long INSERT ... VALUES) costs time on every call.
    if not _TX_END_WORD_RE.search(sql) and not (
            rollback_fast_path and _TX_ROLLBACK_WORD_RE.search(sql)):
        return (0, 0)
    try:
        code = _code_positions(sql)
    except ProgrammingError:
        code = None
    if code is None:
        # The text cannot be split (for example an unterminated literal;
        # nested comments split as on NPS since PR #1110). Review SHOULD1: the count
        # may only miss a case, never invent a 40000. So the COMMIT count
        # is the first keyword only, and the ROLLBACK count is every
        # ROLLBACK or ABORT word, also in comments and literals.
        first = _first_keyword(sql)
        commits = 1 if first in ("COMMIT", "END") else 0
        return (commits, len(_TX_ROLLBACK_WORD_RE.findall(sql)))
    else:
        keywords, start = [], True
        for i in code:
            if sql[i] == ";":
                start = True
            elif start:
                keywords.append(_first_keyword(sql[i:]))
                start = False
    commits = sum(1 for k in keywords if k in ("COMMIT", "END"))
    rollbacks = sum(1 for k in keywords if k in ("ROLLBACK", "ABORT"))
    return (commits, rollbacks)


_DATESTYLE_REFUSED = (
    "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in "
    "the ISO style only, and another DateStyle makes it decode dates wrongly "
    "or return them as text (#488). Format a date in SQL with TO_CHAR.")
_DATESTYLE_QUALIFIERS = frozenset(("SESSION", "LOCAL"))


def _sets_datestyle(sql):
    """#488: True when a statement of the SQL text is SET DATESTYLE. After
    it the server sends dates in another text form, and the driver would
    return a str or a wrong value.

    The words come from _statement_words, the comment-aware scanner of the
    other checks. NPS reads a comment as a blank, so 'SET /* c */
    DATESTYLE', 'SET --c<CR>DATESTYLE' and 'SET --c<LF>DATESTYLE' all set
    the DateStyle. Before, a regular expression wanted blanks only between
    the words, and these texts reached the server. Block comments nest and
    a '--' comment ends at CR or LF, as on the server. When the text cannot
    be split, a text with the words SET and DATESTYLE counts, so the check
    can only refuse too much, never too little."""
    if isinstance(sql, (bytes, bytearray)):
        sql = bytes(sql).decode("utf8", "replace")
    if not isinstance(sql, str) or "DATESTYLE" not in sql.upper():
        return False
    try:
        # Review S2 of #1126: NPS accepts SET "DATESTYLE" TO 'SQL' and SET
        # "datestyle" TO 'SQL' (proven live on 7.2 and 11.2); the dates then
        # came back as text. A quoted name is read by its content, case-
        # insensitive, as the server reads it.
        statements = _statement_words(sql, quoted_names=True)
    except ProgrammingError:
        return re.search(r"\bSET\b", sql, re.IGNORECASE) is not None
    for words in statements:
        if words[0] != "SET":
            continue
        k = 2 if len(words) > 2 and words[1] in _DATESTYLE_QUALIFIERS else 1
        if len(words) > k and words[k] == "DATESTYLE":
            return True
    return False


def _is_rollback(sql):
    """#154: True when the first keyword is ROLLBACK. It is the only
    statement that a failed transaction accepts."""
    return _first_keyword(sql) == "ROLLBACK"


def _add_notice(cursor, notice):
    # s.9.7: keep the last 100 notices of one statement. cursor.notices
    # stays a list, as before.
    # Rule F: also at most MAX_NOTICE_BYTES characters per statement; the
    # oldest notices are dropped first. A single notice above the cap is cut.
    notices = cursor.notices
    notices.append(notice[-MAX_NOTICE_BYTES:])
    if len(notices) > MAX_NOTICES:
        del notices[:len(notices) - MAX_NOTICES]
    total = sum(len(n) for n in notices)
    while total > MAX_NOTICE_BYTES and len(notices) > 1:
        total -= len(notices.pop(0))


_LOG_NAME_TRIES = 1000


def _open_overwrite_fd(target):
    """#656 review: the open of unload_overwrite=True without
    local_data_dir. O_WRONLY|O_CREAT|O_NONBLOCK|O_NOFOLLOW, no O_TRUNC; the
    decision is on the fstat of the handle: a regular file is truncated, a
    FIFO is written, any other type (a device) is refused. O_NONBLOCK makes
    a FIFO with no reader fail at once (ENXIO); it is cleared after."""
    try:
        fd = os.open(target, os.O_WRONLY | os.O_CREAT
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_CLOEXEC", 0)
                     | getattr(os, "O_BINARY", 0), 0o666)
    except OSError as exc:
        if exc.errno == errno.ENXIO:
            raise OSError(errno.ENXIO, "the FIFO has no reader; start the "
                          "reader before the unload", target)
        raise
    try:
        mode = os.fstat(fd).st_mode
        if stat.S_ISREG(mode):
            os.ftruncate(fd, 0)
        elif not stat.S_ISFIFO(mode):
            raise OSError(errno.EINVAL, "it is neither a regular file nor "
                          "a FIFO; the driver does not write to it", target)
        if hasattr(os, "set_blocking"):
            os.set_blocking(fd, True)
    except BaseException:
        os.close(fd)
        raise
    return fd


def _open_fifo_fd(target):
    """#656 review: open an existing FIFO for write with no create, no
    truncate, no link follow and O_NONBLOCK. A FIFO with no reader raises
    an OSError (ENXIO) with a clear text instead of a hang."""
    try:
        return os.open(target, os.O_WRONLY | getattr(os, "O_NONBLOCK", 0)
                       | getattr(os, "O_NOFOLLOW", 0)
                       | getattr(os, "O_CLOEXEC", 0)
                       | getattr(os, "O_BINARY", 0))
    except OSError as exc:
        if exc.errno == errno.ENXIO:
            raise OSError(errno.ENXIO, "the FIFO has no reader; start the "
                          "reader before the unload", target)
        raise


def _open_unique(path, opener):
    """#656 (owner decision): open a server-named log, bad-row or
    statistics file exclusively. When the name exists (a file, a link or a
    directory), try path.2, path.3 and so on. The old file is never
    appended to, replaced or followed, and no log is lost. Returns
    (file object or None, name used). Raises the last FileExistsError when
    every name is taken."""
    last = None
    for n in range(1, _LOG_NAME_TRIES + 1):
        name = path if n == 1 else "%s.%d" % (path, n)
        try:
            return opener(name), name
        except FileExistsError as exc:
            last = exc
    raise last


def _log_open_flags():
    # #656: exclusive create, never follow a link at the final component.
    return (os.O_CREAT | os.O_EXCL | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_BINARY", 0))


def _unload_unlink(path, **kw):
    # #862: a test replaces this to make the removal fail.
    os.unlink(path, **kw)


def _same_file(a, b):
    """WINDOWS SAME FILE (7.5 rule 13): True only when two stat results
    name one file. The device of the two names is always compared. An inode
    (file index) of 0 proves nothing, so it never counts as the same file:
    the caller then refuses the file instead of trusting it."""
    if a.st_ino == 0 or b.st_ino == 0:
        return False
    return (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino)


def _created_unload(name, fh, st):
    """#862: the record of an unload file that this statement created:
    (name, file, fstat, parent directory fd or None). The parent fd is
    opened now and checked to hold the same file, so that the removal later
    cannot be redirected by a swapped directory component. Where the
    platform has no dir_fd (Windows), or the check fails, the fd is None
    and the removal uses the name."""
    dfd = None
    if os.stat in os.supports_dir_fd and os.unlink in os.supports_dir_fd:
        try:
            dfd = os.open(os.path.dirname(name) or ".",
                          os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
                          | getattr(os, "O_CLOEXEC", 0))
            now = os.stat(os.path.basename(name), dir_fd=dfd,
                          follow_symlinks=False)
            if not _same_file(now, st):
                os.close(dfd)
                dfd = None
        except OSError:
            if dfd is not None:
                os.close(dfd)
            dfd = None
    return (name, fh, st, dfd)


def _forget_unloads(created):
    """#862: drop the records (a statement ended well, or the cleanup
    ran) and close their directory fds."""
    for rec in created:
        if rec[3] is not None:
            try:
                os.close(rec[3])
            except OSError:
                pass
    del created[:]


class _DiscardFile(object):
    """#195: the sink of an unload whose file could not be opened. It reads
    nothing back and keeps no byte; the statement fails after 'Z'."""

    def write(self, data):
        return len(data)

    def close(self):
        pass


def _is_tls_socket(sock):
    import ssl
    return isinstance(sock, ssl.SSLSocket)


def _server_text(exc):
    """The server error text, without the 'ERROR:' prefix and the NUL."""
    text = str(exc.args[0] if isinstance(exc, Exception) and exc.args
               else exc)
    text = text.strip().rstrip("\x00").strip()
    if text.startswith("ERROR:"):
        text = text[len("ERROR:"):].strip()
    return text


# #257: TCP keepalive tuning. NPS sends no signal when a connection dies.
# SO_KEEPALIVE alone waits for the OS default before the first probe (7200 s
# on Linux and macOS), so a dead peer of an idle connection stayed unknown
# for more than 2 hours. idle 60 s + 4 probes 15 s apart find it in about
# 2 minutes. The bounds are the Linux limits; a value outside them would
# fail in setsockopt after the connect.
TCP_KEEPALIVE_DEFAULTS = (("tcp_keepalive_idle", 60, 32767),
                          ("tcp_keepalive_interval", 15, 32767),
                          ("tcp_keepalive_count", 4, 127))
_MACOS_TCP_KEEPALIVE = 0x10   # <netinet/tcp.h>; Python < 3.10 lacks the name


# #944: spellings of the other drivers that the Python codec registry does
# not know (codecs.lookup("latin-9") raises LookupError).
_ENCODING_SPELLINGS = {"latin-9": "latin9"}


def _check_encoding(name):
    """#615: the codec name of char_varchar_encoding, or InterfaceError.

    #944: case and blanks around the name do not matter, and 'latin-9' is
    LATIN9, as in the other drivers. Every other Python codec name still
    works."""
    if isinstance(name, str) and name.strip():
        try:
            key = name.strip().lower()
            return codecs.lookup(_ENCODING_SPELLINGS.get(key, key)).name
        except LookupError:
            pass
    raise InterfaceError(
        "char_varchar_encoding must be the name of a Python text encoding, "
        "for example 'latin9' or 'utf8' (got %r); no connection was opened"
        % (name,))


# #1063 (contract 9.11): the codec of each json_encoding value. 'auto' is
# UTF-8 first and LATIN9 when the bytes are not valid UTF-8.
_JSON_ENCODINGS = {"utf-8": "utf8", "iso8859-15": "latin9"}
# The type OIDs of JSON, JSONB and JSONPATH in a text row (the path with no
# table), measured on NPS 11.2.1.10. NPS 7.2 has no JSON types.
_JSON_TEXT_OIDS = frozenset((2652, 2653, 2654))


def _check_json_encoding(value):
    """#1063: 'auto', 'utf8' or 'latin9' for json_encoding, or
    InterfaceError before any network I/O. None means the default. Only
    these three: the server stores a JSON value in LATIN9 or in UTF-8, so
    another codec could only give wrong text."""
    if value is None:
        return "auto"
    if isinstance(value, str) and value.strip():
        key = value.strip().lower()
        if key == "auto":
            return "auto"
        try:
            codec = codecs.lookup(_ENCODING_SPELLINGS.get(key, key)).name
        except LookupError:
            codec = None
        if codec in _JSON_ENCODINGS:
            return _JSON_ENCODINGS[codec]
    raise InterfaceError(
        "json_encoding must be 'auto', 'utf8' or 'latin9' (got %r); "
        "no connection was opened" % (value,))


def _check_keepalive_options(values):
    """#257: each option is an integer 1..max (bool and str refused), checked
    before any network I/O."""
    out = []
    for (name, _default, top), value in zip(TCP_KEEPALIVE_DEFAULTS, values):
        if (not isinstance(value, numbers.Integral) or isinstance(value, bool)
                or not 1 <= int(value) <= top):
            raise ProgrammingError(
                "%s must be an integer from 1 to %d (got %r); no connection "
                "was opened" % (name, top, value))
        out.append(int(value))
    return out


def _set_tcp_keepalive(sock, idle, interval, count, log,
                       platform=sys.platform, sockmod=socket):
    """#257: set idle (s), interval (s) and probe count on a TCP socket with
    the platform calls. Returns the option names that the platform cannot
    set (they keep the OS default) and logs them at WARNING.

    - Linux: TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT.
    - macOS: TCP_KEEPALIVE is the idle time; TCP_KEEPINTVL and TCP_KEEPCNT
      (macOS 10.8+).
    - Windows 10 1709+ (Python 3.7+): the three socket options. Older
      Windows: SIO_KEEPALIVE_VALS sets idle and interval (in ms); the probe
      count is fixed by Windows (10) and cannot be set."""
    tcp = sockmod.IPPROTO_TCP
    idle_opt = getattr(sockmod, "TCP_KEEPIDLE", None)
    if idle_opt is None and platform == "darwin":
        idle_opt = getattr(sockmod, "TCP_KEEPALIVE", _MACOS_TCP_KEEPALIVE)
    wanted = (("tcp_keepalive_idle", idle_opt, idle),
              ("tcp_keepalive_interval",
               getattr(sockmod, "TCP_KEEPINTVL", None), interval),
              ("tcp_keepalive_count",
               getattr(sockmod, "TCP_KEEPCNT", None), count))
    missing = [name for name, opt, _v in wanted if opt is None]
    vals = getattr(sockmod, "SIO_KEEPALIVE_VALS", None)
    if (platform == "win32" and vals is not None
            and ("tcp_keepalive_idle" in missing
                 or "tcp_keepalive_interval" in missing)):
        # Older Windows: one ioctl for on/idle/interval.
        sock.ioctl(vals, (1, idle * 1000, interval * 1000))
        missing = [m for m in missing if m == "tcp_keepalive_count"]
        wanted = [w for w in wanted if w[0] == "tcp_keepalive_count"]
    for name, opt, value in wanted:
        if opt is not None:
            sock.setsockopt(tcp, opt, value)
    if missing:
        log.warning("TCP keepalive: this platform (%s) cannot set %s; the "
                    "OS default applies", platform, ", ".join(missing))
    return missing


def create_message(code, data=b''):
    return code + i_pack(len(data) + 4) + data


FLUSH_MSG = create_message(FLUSH)
SYNC_MSG = create_message(SYNC)
TERMINATE_MSG = create_message(TERMINATE)
COPY_DONE_MSG = create_message(COPY_DONE)
EXECUTE_MSG = create_message(EXECUTE, NULL_BYTE + i_pack(0))

# DESCRIBE constants
STATEMENT = b'S'
PORTAL = b'P'

# ErrorResponse codes
RESPONSE_SEVERITY = "S"  # always present
RESPONSE_SEVERITY = "V"  # always present
RESPONSE_CODE = "C"  # always present
RESPONSE_MSG = "M"  # always present
RESPONSE_DETAIL = "D"
RESPONSE_HINT = "H"
RESPONSE_POSITION = "P"
RESPONSE__POSITION = "p"
RESPONSE__QUERY = "q"
RESPONSE_WHERE = "W"
RESPONSE_FILE = "F"
RESPONSE_LINE = "L"
RESPONSE_ROUTINE = "R"

IDLE = b"I"
IDLE_IN_TRANSACTION = b"T"
IDLE_IN_FAILED_TRANSACTION = b"E"


class DbosTupleDesc():

    def __init__(self):
        self.version = None
        self.nullsAllowed = None
        self.sizeWord = None
        self.sizeWordSize = None
        self.numFixedFields = None
        self.numVaryingFields = None
        self.fixedFieldsSize = None
        self.maxRecordSize = None
        self.numFields = None
        self.field_type = []
        self.field_size = []
        self.field_trueSize = []
        self.field_offset = []
        self.field_physField = []
        self.field_logField = []
        self.field_nullAllowed = []
        self.field_fixedSize = []
        self.field_springField = []
        self.DateStyle = None
        self.EuroDates = None
        self.DBcharset = None
        self.EnableTime24 = None


# Connection status
CONN_NOT_CONNECTED = 0
CONN_CONNECTED = 1
CONN_EXECUTING = 2
CONN_FETCHING = 3
CONN_CANCELLED = 4

# External table stuff (copied from nde/client/exttable.h)

EXTAB_SOCK_DATA = 1  # block of records
EXTAB_SOCK_ERROR = 2  # error message
_MAX_EXT_BLOCK = 16 << 20  # #83: load block size 1..16 MiB, as async #71
# #739: the message types that the answer reader knows. Any other type
# has a body of unknown length.
_ANSWER_CODES = frozenset((b"C", b"Z", b"L", b"0", b"A", b"P", b"E", b"T",
                           b"D", b"X", b"Y", b"u", b"U", b"l", b"x", b"e",
                           b"N", b"I"))
_MAX_EXT_NAME = 65536      # #123: external-table file name and log dir cap, as #95/#115
EXTAB_SOCK_DONE = 3  # normal wrap-up
EXTAB_SOCK_FLUSH = 4  # Flush the current buffer/data

# #292: the client's answer to a load that it cannot finish. NPS reads
# exactly 8 bytes after the int32 status, whatever the int16 lengths in
# them say. A longer frame (status + message + file name, as before) made
# the server read byte 13 as a new command: "FATAL 1:  Socket command type
# g unknown", and the session ended. 12 zero bytes or a 10-byte frame made
# the server wait (live raw probes, NPS 11.2). This frame (status, int16 2
# "ER", int16 2 "OR") gets 'x', 'e', 'E' "Transaction rolled back by
# client", 'Z', and the session stays usable (live, NPS 11.2 and 7.2). The
# server never shows the two strings: the local reason stays in the local
# error only (#51). IBM nzpy sends the 4-byte status alone.
_EXTAB_ERROR_FRAME = b"\x00\x00\x00\x02\x00\x02ER\x00\x02OR"

# NZ datatype
NzTypeRecAddr = 1
NzTypeDouble = 2
NzTypeInt = 3
NzTypeFloat = 4
NzTypeMoney = 5
NzTypeDate = 6
NzTypeNumeric = 7
NzTypeTime = 8
NzTypeTimestamp = 9
NzTypeInterval = 10
NzTypeTimeTz = 11
NzTypeBool = 12
NzTypeInt1 = 13
NzTypeBinary = 14
NzTypeChar = 15
NzTypeVarChar = 16
NzDEPR_Text = 17
#  OBSOLETE 3.0: BLAST Era Large 'text' Object
NzTypeUnknown = 18
#  corresponds to PG UNKNOWNOID data type - an untyped string literal
NzTypeInt2 = 19
NzTypeInt8 = 20
NzTypeVarFixedChar = 21
NzTypeGeometry = 22
NzTypeVarBinary = 23
NzDEPR_Blob = 24
#  OBSOLETE 3.0: BLAST Era Large 'binary' Object
NzTypeNChar = 25
NzTypeNVarChar = 26
NzDEPR_NText = 27
#  OBSOLETE 3.0: BLAST Era Large 'nchar text' Object
#  skip 28
#  skip 29
NzTypeJson = 30
NzTypeJsonb = 31
NzTypeJsonpath = 32
NzTypeVector = 33
NzTypeLastEntry = 34
#  KEEP THIS ENTRY LAST - used internally to size an array

#  this is version of smartwire driver
# #1024 (owner decision): the CLIENT_VERSION that the driver announces.
smartwire_client_version = "Release 12.0.5.0"

# #972: the type name in a decode error of the char_varchar_encoding path.
_CHAR_VALUE_NAMES = {
    NzTypeJson: "a JSON value", NzTypeJsonb: "a JSONB value",
    NzTypeJsonpath: "a JSONPATH value", NzTypeVector: "a VECTOR value"}

dataType = {
    NzTypeChar: "NzTypeChar",
    NzTypeVarChar: "NzTypeVarChar",
    NzTypeVarFixedChar: "NzTypeVarFixedChar",
    NzTypeGeometry: "NzTypeGeometry",
    NzTypeVarBinary: "NzTypeVarBinary",
    NzTypeNChar: "NzTypeNChar",
    NzTypeNVarChar: "NzTypeNVarChar",
    NzTypeJson: "NzTypeJson",
    NzTypeJsonb: "NzTypeJsonb",
    NzTypeJsonpath: "NzTypeJsonpath",
    NzTypeVector: "NzTypeVector"

}

arr_trans = dict(zip(map(ord, "[] 'u"), list('{}') + [None] * 3))


class _TransactionBlock(object):
    """The context manager of Connection.transaction()."""

    def __init__(self, conn, handle=None):
        self._c = conn
        # What `with ... as x` gives: the connection, or the pooled lease
        # that wraps it (review of PR #1110, N3), so that the cursors of the
        # block are tracked by the lease and end with it.
        self._handle = conn if handle is None else handle
        self._autocommit = None

    def __enter__(self):
        c = self._c
        c._check_open()
        if c._tx_block:
            raise ProgrammingError(
                "nested conn.transaction(): NPS has no savepoints, so a "
                "block cannot hold another block")
        if c.in_transaction or c._tx_failed:
            # With autocommit off, a statement before the block opened a
            # transaction. The commit at the end of the block would commit
            # that work too.
            raise ProgrammingError(
                "conn.transaction(): a transaction is already open; call "
                "commit() or rollback() before the block")
        self._autocommit = c._autocommit
        # The block owns the transaction: the next statement sends BEGIN.
        c._autocommit = False
        c._tx_block = True
        return self._handle

    def __exit__(self, exc_type, exc_value, traceback):
        c = self._c
        c._tx_block = False
        try:
            if exc_type is None:
                # commit() rolls back a failed transaction and raises
                # TransactionRolledBackError: never a false success.
                c.commit()
            elif c._sock is not None and (c.in_transaction or c._tx_failed):
                try:
                    c.rollback()
                except Exception as rb_exc:
                    # The error of the block is the one the caller needs.
                    # A failed ROLLBACK closes or breaks the connection;
                    # the server rolls back the transaction of a closed
                    # session.
                    c.log.warning("conn.transaction(): the ROLLBACK after "
                                  "%s failed: %s", exc_type.__name__, rb_exc)
        finally:
            c._autocommit = self._autocommit
        return False


class Connection():
    # Class defaults for the #37 containment state, so that a Connection
    # built without __init__ (offline tests) has the unrestricted behaviour.
    _local_data_dir = None
    _extab_refused = None
    # #739: the server sent an external-table parser abort ('x').
    _extab_parser_abort = False
    _extab_file_error = None
    # CATALOG-AND-LOAD.md section 7: during a load statement of
    # smartwire.load (or of the executemany bulk path), the canonical path
    # of its own temporary file and of the private directory that holds
    # it. The server may then read that file and no other, and write only
    # its log files into that directory (review of PR #1110, N1).
    _ext_expected_load = None
    _ext_expected_dir = None
    _ext_expected_served = False
    # #342: the typed table results; connect(text_values=True) sets it.
    _text_values = False
    # #656: False (the default) refuses an unload to a file that exists;
    # connect(unload_overwrite=True) replaces the file.
    # #1063: the decode of JSON, JSONB and JSONPATH values (contract 9.11).
    _json_encoding = "auto"
    _unload_overwrite = False
    # #656: True writes an unload whose file exists to a new name with a
    # time stamp; unload_overwrite=True wins over it.
    _unload_timestamp = False
    # #842: executemany of a plain INSERT batch with at least this many
    # sets loads through an external table; 0 turns the bulk path off.
    executemany_bulk_rows = 20
    # #842: True for a 64-bit varlena session; None when unknown.
    _varlena64 = None
    # #292: the local reason of a failed load and the guard of its answer.
    _extab_load_error = None
    _extab_load_path = None
    _load_guard = None
    _timed_out = None
    # #572: the run (statement seq) that cancel() sent a cancel for.
    _user_cancelled = None
    _cancel_tls_warned = False
    _running_cursor = None
    _backend_key_data = None
    _query_timeout_source = None
    # Transaction state (#146, #154), from the server's command tags, never
    # from ReadyForQuery: NPS sends it with an empty body.
    in_transaction = False
    _tx_failed = False
    _autocommit = True
    # CATALOG-AND-LOAD.md section 6: True inside conn.transaction().
    _tx_block = False
    _last_tx_tag = None
    _interrupt_rolled_back = False
    _commit_ignored = ()
    _commit_ignored_pending = None
    _tags_after_tx = 0
    _saw_abort_state = False
    _sent = False
    _client_refused = False
    # #972: the first row read error (DataError) of the running answer,
    # and the number of complete result sets before it.
    _row_read_error = None
    _row_read_error_sets = None
    # #972: the command tags that came after the row read error (the tag
    # of the failed statement, then one for each later statement).
    _row_read_error_tags = 0
    _probed_before_begin = False
    # Rule F: the last query reached its Z; the stream is at a message
    # boundary.
    _at_z = True
    _pos_known = True

    # DBAPI Extension: supply exceptions as attributes on the connection
    Warning = property(lambda self: self._getError(Warning))
    Error = property(lambda self: self._getError(Error))
    InterfaceError = property(lambda self: self._getError(InterfaceError))
    ConnectionClosedError = property(lambda self:
                                     self._getError(ConnectionClosedError))
    DatabaseError = property(lambda self: self._getError(DatabaseError))
    OperationalError = property(lambda self: self._getError(OperationalError))
    IntegrityError = property(lambda self: self._getError(IntegrityError))
    InternalError = property(lambda self: self._getError(InternalError))
    ProgrammingError = property(lambda self: self._getError(ProgrammingError))
    NotSupportedError = property(
        lambda self: self._getError(NotSupportedError))
    CommitOutcomeUnknownError = property(
        lambda self: self._getError(CommitOutcomeUnknownError))

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        try:
            self.close()
        except ConnectionClosedError:
            pass

    def __del__(self):
        # __init__ can raise before the socket exists: nothing to close.
        if getattr(self, "_usock", None) is None:
            return
        try:
            self.close()
        except ConnectionClosedError:
            pass

    def _getError(self, error):
        warn(
            "DB-API extension connection.%s used" %
            error.__name__, stacklevel=3)
        return error

    def _init(
            self, user, host, unix_sock, port, database, password, ssl,
            securityLevel, timeout, application_name,
            max_prepared_statements, datestyle, logLevel, tcp_keepalive,
            char_varchar_encoding, logOptions=LogOptions.Inherit,
            pgOptions=None, kerberos=False, local_data_dir=None,
            session=None, require_forward_secrecy=False,
            tcp_keepalive_idle=60, tcp_keepalive_interval=15,
            tcp_keepalive_count=4, text_values=False,
            unload_overwrite=False, unload_timestamp=False,
            executemany_bulk_rows=20, json_encoding="auto",
            drain_timeout=60.0):
        if (isinstance(drain_timeout, bool)
                or not isinstance(drain_timeout, (int, float))
                or not drain_timeout > 0):
            raise InterfaceError("drain_timeout must be a number of seconds "
                                 "above 0: %r" % (drain_timeout,))
        self._drain_timeout = float(drain_timeout)
        # #1063: checked before any network I/O, as char_varchar_encoding.
        self._json_encoding = _check_json_encoding(json_encoding)
        # #656: the server names the unload file. Without local_data_dir it
        # can name any client file, so the driver must not replace an
        # existing file unless the caller asks for it.
        self._unload_overwrite = handshake.parse_bool_option(
            "unload_overwrite", unload_overwrite)
        self._unload_timestamp = handshake.parse_bool_option(
            "unload_timestamp", unload_timestamp)
        # #842: see the class attribute.
        if isinstance(executemany_bulk_rows, str):
            executemany_bulk_rows = executemany_bulk_rows.strip()
        try:
            bulk_rows = int(executemany_bulk_rows)
        except (TypeError, ValueError):
            raise InterfaceError("executemany_bulk_rows must be an integer "
                                 "(0 turns the bulk path off): %r"
                                 % (executemany_bulk_rows,))
        if isinstance(executemany_bulk_rows, bool) or bulk_rows < 0:
            raise InterfaceError("executemany_bulk_rows must be 0 or more: "
                                 "%r" % (executemany_bulk_rows,))
        self.executemany_bulk_rows = bulk_rows
        # #342: text_values=True gives table results as str (DATE, TIME,
        # TIMESTAMP, NUMERIC), the form before smart.29.
        self._text_values = handshake.parse_bool_option("text_values",
                                                        text_values)
        # #231: a security option must fail closed. NPS accepts any level
        # that the client sends: -1 gave a CLEARTEXT session with no error
        # on 7.2 and 11.2, True meant 1 (cleartext only), 4 gave an opaque
        # handshake error and '2' a struct.error. So only the integers 0 to
        # 3 pass, checked before any network I/O. bool is an int subclass
        # and is refused by name. Review SHOULD3: only numbers.Integral
        # counts as an integer (numpy.int64 is one); numpy.bool_ has
        # __index__ but is a boolean, so __index__ alone is not enough.
        level = None
        if (isinstance(securityLevel, numbers.Integral)
                and not isinstance(securityLevel, bool)):
            level = int(securityLevel)
        if level not in (0, 1, 2, 3):
            raise ProgrammingError(
                "securityLevel must be the integer 0, 1, 2 or 3 (got %r); "
                "no connection was opened" % (securityLevel,))
        securityLevel = int(level)
        # #257: checked before any network I/O.
        # #450: a plain truth test made any non-empty string ("no", "off")
        # turn keepalive ON. Parse it as every boolean option, and refuse an
        # unknown value before any network I/O.
        tcp_keepalive = handshake.parse_bool_option("tcp_keepalive",
                                                    tcp_keepalive)
        keepalive_tuning = _check_keepalive_options(
            (tcp_keepalive_idle, tcp_keepalive_interval, tcp_keepalive_count))
        # #615: the driver first used the encoding to decode a CHAR or
        # VARCHAR row, after the server ran the statement, so a bad name
        # (LookupError) or None (TypeError) lost the result. Check it here,
        # before any network I/O, as securityLevel (#231).
        char_varchar_encoding = _check_encoding(char_varchar_encoding)
        # #134: checked before any network I/O, as the session settings.
        self._require_forward_secrecy = handshake.parse_bool_option(
            "require_forward_secrecy", require_forward_secrecy)
        # securityLevel 1 ("only unsecured") never attempts TLS.
        if self._require_forward_secrecy and securityLevel == 1:
            raise InterfaceError(handshake.CLEARTEXT_REFUSAL)
        # Amendment 2: at "prefer unsecured" (0) the server answers 'N', so
        # the option would refuse a server that offers TLS. Ask for TLS as
        # "prefer secured" (2) does; a server without TLS is still refused.
        if self._require_forward_secrecy and securityLevel == 0:
            securityLevel = 2
        # #868 (the sync twin of #752): a TLS request (ssl=True, an ssl
        # dict, or a certificate check by ssl_verify or ca_certs) needs a
        # TLS session. Before, level 0 told the server to prefer cleartext:
        # with a certificate check the server answered 'N' and the error
        # blamed an on-path attacker, and ssl=True gave cleartext in
        # silence. Level 1 contradicts the request: refuse it before any
        # network I/O. Level 0 asks for TLS, as level 2 does (the rule of
        # #134 above and of python-async #772). The 'N' guard of the
        # handshake still refuses cleartext for a certificate check.
        if ssl is not None and ssl is not False:
            params = ssl if isinstance(ssl, dict) else {}
            verify = str(params.get('ssl_verify') or 'none').strip().lower()
            if verify == 'none' and params.get('ca_certs'):
                verify = 'ca'
            if securityLevel == 1:
                what = ("ssl_verify=%s%s" % (
                    verify, " with ca_certs" if params.get('ca_certs')
                    else "") if verify != 'none' else "ssl=%r" % (ssl,))
                raise InterfaceError(
                    "%s needs TLS, but securityLevel=1 allows only "
                    "cleartext; use securityLevel 2 or 3, or remove the "
                    "TLS options. No connection was opened." % what)
            if securityLevel == 0:
                logging.getLogger("smartwire").info(
                    "ssl is set: securityLevel 0 is raised to 2 "
                    "(prefer TLS) (#868)")
                securityLevel = 2
        # Session settings (#102, docs/session-settings.md). Resolved and
        # checked before any network I/O: a bad name, value or file fails
        # here, and no socket is opened.
        try:
            self._session_settings = session_settings.resolve(
                host, port, database, session,
                log=logging.getLogger("smartwire.session"))
        except session_settings.SettingError as exc:
            raise ProgrammingError(str(exc)) from None
        # The setup queries of the handshake run with no limit; the session
        # value applies from the first session setting on.
        self.query_timeout = 0
        self._session_query_timeout = 0
        self._query_timeout_source = None
        for row, checked, _lit, source in self._session_settings:
            if row["apply"] == "client" and \
                    session_settings.normalise(row["name"]) == "query_timeout":
                self._session_query_timeout = checked
                self._query_timeout_source = source
        # Cancel state (s.7). _cancel_lock guards _running; the cancel
        # thread never touches self._sock.
        self._cancel_lock = threading.Lock()
        self._running = None
        self._statement_seq = 0
        self._cancel_target = (unix_sock,) if unix_sock is not None \
            else (host, port)
        self._cancel_timeout = timeout
        # host doubles as the SPN's host component (netezza/<host>@<REALM>)
        # for a Kerberos connection, so it must survive past socket connect
        # for the handshake to use — plain password auth never needed it
        # stored before Kerberos support was added.
        self.host = host
        # Explicit opt-in, matching every other Smart Associates driver:
        # a caller who did not ask for Kerberos gets a clear error rather
        # than a silent GSSAPI attempt if the server happens to offer it,
        # and a caller who did ask gets a clear error if the server does
        # not offer it (e.g. this user is not Kerberos-mapped).
        self._kerberos = kerberos
        self._char_varchar_encoding = char_varchar_encoding
        self._client_encoding = "utf8"
        # A load from a client file that failed to open (#29): set by
        # xferTable, raised by execute once the server has answered.
        self._extab_load_error = None
        # External-table path containment (#37), the same check as
        # smartwire_async (GH #5). None = unrestricted. A refusal is kept in
        # _extab_refused and raised by execute after 'Z', so that the
        # connection stays in sync.
        self._local_data_dir = local_data_dir
        self._extab_refused = None
        self._commands_with_count = (
            b"INSERT", b"DELETE", b"UPDATE"
        )
        self.notifications = deque(maxlen=100)
        self.parameter_statuses = deque(maxlen=100)
        self.max_prepared_statements = int(max_prepared_statements)

        # honor logging.* log level constants if specified
        # #567: the SQLAlchemy dialect types URL options by the default in
        # the connect() signature; with the default None, ?logLevel=40
        # arrives as the str '40'. Accept a decimal str, refuse other text.
        if isinstance(logLevel, str):
            if not logLevel.strip().isdigit():
                raise ProgrammingError(
                    "logLevel must be None, 0, 1, 2 or a logging level, not "
                    "%r; no connection was opened" % (logLevel,))
            logLevel = int(logLevel.strip())
        if logLevel is None or logLevel == -1:
            logLevel = None     # #567: no level set; see below
        elif logLevel not in (logging.DEBUG, logging.ERROR,
                            logging.CRITICAL, logging.FATAL,
                            logging.WARN, logging.WARNING):
            if logLevel == 0:
                logLevel = logging.DEBUG
            elif logLevel == 1:
                logLevel = logging.INFO
            elif logLevel == 2:
                logLevel = logging.WARNING
            else:  # else default to INFO
                logLevel = logging.INFO

        # if no logging has been setup by the caller,
        # and no filename is specified
        # then come up with a file name
        # #446: database=None (the signature default) raised TypeError
        # here, and the handshake then sent no database and waited without
        # end. An empty name lets the server give its reason.
        if database is None:
            database = ""
        # #567: before, the default logLevel=0 set DEBUG, and every SQL
        # text reached the application's handlers even when the
        # application logged at WARNING. Only an explicit logLevel sets a
        # level now. #563: the level, the propagate flag and the log file
        # belong to this connection (_ConnectionLog), not to the logger
        # that all connections to the database share.
        self.log = _ConnectionLog(database, logLevel, logOptions)

        if user is None:
            raise InterfaceError(
                "The 'user' connection parameter cannot be None")

        if isinstance(user, str):
            self.user = user.encode('utf8')
        else:
            self.user = user

        # #511: the password is not kept on the connection. Before,
        # Connection.password held it for the life of the object, also
        # after close(), and nothing read it after the login. The handshake
        # gets it as an argument only.

        self.autocommit = True

        self._caches = {}
        self.commandNumber = -1
        self.status = None

        # timeout=0 makes the socket non-blocking, and the buffered socket
        # file cannot read from a non-blocking socket (#12).
        if timeout is not None and not timeout > 0:  # also refuses NaN
            raise ProgrammingError(
                "timeout must be None or a positive number of seconds, "
                "not %r" % (timeout,))
        # #446: an infinite timeout raised OverflowError in settimeout().
        if timeout is not None and not math.isfinite(timeout):
            raise ProgrammingError(
                "timeout must be a finite number of seconds, not %r; use "
                "None for no timeout" % (timeout,))
        # #446: a port of the wrong type or range raised TypeError or
        # OverflowError from the socket, not a DB-API error.
        if unix_sock is None and (not isinstance(port, int)
                                  or isinstance(port, bool)
                                  or not 0 < port <= 65535):
            raise ProgrammingError(
                "port must be an integer from 1 to 65535, not %r; no "
                "connection was opened" % (port,))

        try:
            if unix_sock is None and host is not None:
                self._usock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            elif unix_sock is not None:
                if not hasattr(socket, "AF_UNIX"):
                    raise InterfaceError(
                        "attempt to connect to unix socket on unsupported "
                        "platform")
                self._usock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            else:
                raise ProgrammingError(
                    "one of host or unix_sock must be provided")
            if timeout is not None:
                self._usock.settimeout(timeout)

            if unix_sock is None and host is not None:
                self._usock.connect((host, port))
                # #188: the cancel dials the address of this socket, not a
                # new DNS lookup of the host name (unbounded, and
                # round-robin DNS can reach another server).
                self._cancel_target = tuple(self._usock.getpeername()[:2])
            elif unix_sock is not None:
                self._usock.connect(unix_sock)

            self._sock = _socket_file(self._usock)
            if tcp_keepalive:
                self._usock.setsockopt(
                    socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                if unix_sock is None:
                    # #257: without the tuning the OS default applies
                    # (7200 s idle on Linux): a dead NPS of an idle
                    # connection stays unknown for over 2 hours.
                    _set_tcp_keepalive(self._usock, *keepalive_tuning,
                                       log=self.log)
        except socket.error as e:
            self._usock.close()
            raise InterfaceError("communication error", e)
        self._flush = self._sock.flush
        self._read = self._sock.read
        self._write = self._sock.write
        self._backend_key_data = None

        def text_out(v):
            return v.encode(self._client_encoding)

        def enum_out(v):
            return str(v.value).encode(self._client_encoding)

        def time_out(v):
            return v.isoformat().encode(self._client_encoding)

        def date_out(v):
            return v.isoformat().encode(self._client_encoding)

        def unknown_out(v):
            return str(v).encode(self._client_encoding)

        # NOTE: NUMERIC[] (OID 1231) is NOT supported by IBM Netezza
        # Netezza returns error: "parser_typecast_expression: error reading type '_NUMERIC'"
        # The array_in() function and OID 1231 mapping have been intentionally removed
        # as they are PostgreSQL-only features. All Netezza array types use binary
        # format with array_recv() instead: BOOL[], INT2[], INT4[], INT8[], FLOAT4[],
        # FLOAT8[], TEXT[], cstring[]

        def array_recv(data, idx, length):
            final_idx = idx + length
            dim, hasnull, typeoid = iii_unpack(data, idx)
            idx += 12

            # get type conversion method for typeoid
            conversion = self.pg_types[typeoid][1]

            # Read dimension info
            dim_lengths = []
            for i in range(dim):
                dim_lengths.append(ii_unpack(data, idx)[0])
                idx += 8

            # Read all array values
            values = []
            while idx < final_idx:
                element_len, = i_unpack(data, idx)
                idx += 4
                if element_len == -1:
                    values.append(None)
                else:
                    values.append(conversion(data, idx, element_len))
                    idx += element_len

            # at this point, {{1,2,3},{4,5,6}}::int[][] looks like
            # [1,2,3,4,5,6]. go through the dimensions and fix up the array
            # contents to match expected dimensions
            for length in reversed(dim_lengths[1:]):
                values = list(map(list, zip(*[iter(values)] * length)))
            return values

        def vector_in(data, idx, length):
            text = data[idx:idx + length].decode(self._client_encoding).strip()
            if not text:
                return []
            try:
                return [int(x) for x in text.split()]
            except ValueError as e:
                # Truncate preview to avoid exposing full attacker-controlled payload in logs
                preview = text[:200] + ("..." if len(text) > 200 else "")
                raise ValueError(f"Invalid integer vector format: {preview!r}") from e

        def text_recv(data, offset, length):
            return str(data[offset: offset + length], self._client_encoding)

        def bool_recv(data, offset, length):
            return data[offset] == 116  # ascii for t

        def json_in(data, offset, length):
            return loads(
                str(data[offset: offset + length], self._client_encoding))

        def time_in(data, offset, length):
            hour = int(data[offset:offset + 2])
            minute = int(data[offset + 3:offset + 5])
            sec = Decimal(
                data[offset + 6:offset + length].decode(self._client_encoding))
            return time(
                hour, minute, int(sec), int((sec - int(sec)) * 1000000))

        def date_in(data, offset, length):
            return _date_text_in(
                data[offset:offset + length].decode(self._client_encoding))

        def numeric_in(data, offset, length):
            return Decimal(
                data[offset: offset + length].decode(self._client_encoding))

        def numeric_out(d):
            return str(d).encode(self._client_encoding)

        self.pg_types = defaultdict(
            lambda: (FC_TEXT, text_recv), {
                16: (FC_BINARY, bool_recv),  # boolean
                17: (FC_BINARY, bytea_recv),  # bytea
                19: (FC_BINARY, text_recv),  # name type
                20: (FC_BINARY, int8_recv),  # int8
                21: (FC_BINARY, int2_recv),  # int2
                22: (FC_TEXT, vector_in),  # int2vector
                23: (FC_BINARY, int4_recv),  # int4
                25: (FC_BINARY, text_recv),  # TEXT type
                26: (FC_TEXT, int_in),  # oid
                28: (FC_TEXT, int_in),  # xid
                114: (FC_TEXT, json_in),  # json
                700: (FC_BINARY, float4_recv),  # float4
                701: (FC_BINARY, float8_recv),  # float8
                705: (FC_BINARY, text_recv),  # unknown
                829: (FC_TEXT, text_recv),  # MACADDR type
                1000: (FC_BINARY, array_recv),  # BOOL[]
                1003: (FC_BINARY, array_recv),  # NAME[]
                1005: (FC_BINARY, array_recv),  # INT2[]
                1007: (FC_BINARY, array_recv),  # INT4[]
                1009: (FC_BINARY, array_recv),  # TEXT[]
                1014: (FC_BINARY, array_recv),  # CHAR[]
                1015: (FC_BINARY, array_recv),  # VARCHAR[]
                1016: (FC_BINARY, array_recv),  # INT8[]
                1021: (FC_BINARY, array_recv),  # FLOAT4[]
                1022: (FC_BINARY, array_recv),  # FLOAT8[]
                1042: (FC_BINARY, text_recv),  # CHAR type
                1043: (FC_BINARY, text_recv),  # VARCHAR type
                1082: (FC_TEXT, date_in),  # date
                1083: (FC_TEXT, time_in),
                1114: (FC_BINARY, timestamp_recv_float),  # timestamp w/ tz
                1184: (FC_BINARY, timestamptz_recv_float),
                1186: (FC_BINARY, interval_recv_integer),
                1263: (FC_BINARY, array_recv),  # cstring[]
                1700: (FC_TEXT, numeric_in),  # NUMERIC
                2275: (FC_BINARY, text_recv),  # cstring
                2950: (FC_BINARY, uuid_recv),  # uuid
                3802: (FC_TEXT, json_in),  # jsonb
                # #490: NPS BYTEINT and VARBINARY. Without a row the default
                # text_recv gave '5' and "X'00FF27'" as str on the path with
                # no FROM; the table path gives int and bytes.
                2500: (FC_TEXT, int2_recv),  # BYTEINT
                2568: (FC_TEXT, varbinary_text_in),  # VARBINARY
                # The type of a hex literal (SELECT x'01' and SELECT ? with
                # bytes). Live on 7.2 and 11.2 it equals a VARBINARY value.
                2569: (FC_TEXT, varbinary_text_in),  # hex literal
            })

        self.py_types = {
            type(None): (-1, FC_BINARY, null_send),  # null
            bool: (16, FC_BINARY, bool_send),
            bytearray: (17, FC_BINARY, bytea_send),  # bytea
            20: (20, FC_BINARY, q_pack),  # int8
            21: (21, FC_BINARY, h_pack),  # int2
            23: (23, FC_BINARY, i_pack),  # int4
            PGText: (25, FC_TEXT, text_out),  # text
            float: (701, FC_BINARY, d_pack),  # float8
            PGEnum: (705, FC_TEXT, enum_out),
            date: (1082, FC_TEXT, date_out),  # date
            time: (1083, FC_TEXT, time_out),  # time
            1114: (1114, FC_BINARY, timestamp_send_integer),  # timestamp
            # timestamp w/ tz
            PGVarchar: (1043, FC_TEXT, text_out),  # varchar
            1184: (1184, FC_BINARY, timestamptz_send_integer),
            PGJson: (114, FC_TEXT, text_out),
            PGJsonb: (3802, FC_TEXT, text_out),
            Timedelta: (1186, FC_BINARY, interval_send_integer),
            Interval: (1186, FC_BINARY, interval_send_integer),
            Decimal: (1700, FC_TEXT, numeric_out),  # Decimal
            PGTsvector: (3614, FC_TEXT, text_out),
            UUID: (2950, FC_BINARY, uuid_send)}  # uuid

        self.inspect_funcs = {
            Datetime: self.inspect_datetime,
            list: self.array_inspect,
            tuple: self.array_inspect,
            int: self.inspect_int}

        self.py_types[bytes] = (17, FC_BINARY, bytea_send)  # bytea
        self.py_types[str] = (705, FC_TEXT, text_out)  # unknown
        self.py_types[enum.Enum] = (705, FC_TEXT, enum_out)

        def inet_out(v):
            return str(v).encode(self._client_encoding)

        def inet_in(data, offset, length):
            inet_str = data[offset: offset + length].decode(
                self._client_encoding)
            if '/' in inet_str:
                return ip_network(inet_str, False)
            else:
                return ip_address(inet_str)

        self.py_types[IPv4Address] = (869, FC_TEXT, inet_out)  # inet
        self.py_types[IPv6Address] = (869, FC_TEXT, inet_out)  # inet
        self.py_types[IPv4Network] = (869, FC_TEXT, inet_out)  # inet
        self.py_types[IPv6Network] = (869, FC_TEXT, inet_out)  # inet
        self.pg_types[869] = (FC_TEXT, inet_in)  # inet

        def conn_send_query():

            # #1024 (owner decision): SET CLIENT_VERSION is the first
            # statement of the session. NPS decides from it which data
            # types the client gets (NPS 11.2 refuses JSON to an old
            # client version), so no statement may run before it.
            if not self.execute(self._cursor, "SET CLIENT_VERSION = '%s'"
                                % smartwire_client_version, None):
                return False

            if not self.execute(self._cursor, "set nz_encoding to "
                                              "'utf8'", None):
                return False

            # Set the Datestyle to the format the driver expects it to be in */
            if datestyle == 'MDY':
                query = "set DateStyle to 'US'"
            elif datestyle == 'DMY':
                query = "set DateStyle to 'EUROPEAN'"
            else:
                query = "set DateStyle to 'ISO'"

            if not self.execute(self._cursor, query, None):
                return False

            client_info = "select version(), 'Netezza Python " \
                          "Client Version: {}', " \
                          "'{}', 'OS Platform: {}', 'OS Username: {}'"

            # Same arbitrary-UID guard as handshake.py (IBM/nzpy issue #67):
            # getuser() raises KeyError with no passwd entry, and this value
            # is only client-info telemetry.
            try:
                os_user = getpass.getuser()
            except Exception:
                os_user = (os.environ.get('USER')
                           or os.environ.get('LOGNAME') or 'unknown')

            query = client_info.format(smartwire_client_version,
                                       platform.uname().machine,
                                       platform.system(),
                                       os_user)

            if not self.execute(self._cursor, query, None):
                return False
            else:
                results = self._cursor.fetchall()
                for c1, c2, c3, c4, c5 in results:
                    self.log.debug("c1 = %s, c2 = %s, c3 = %s, c4 = %s, "
                                   "c5 = %s" % (c1, c2, c3, c4, c5))

            if not self.execute(self._cursor, "select ascii(' ') as space, "
                                              "encoding as ccsid "
                                              "from _v_database "
                                              "where objid = current_db",
                                None):
                return False
            else:
                results = self._cursor.fetchall()
                for c1, c2 in results:
                    self.log.debug("c1 = %s, c2 = %s" % (c1, c2))

            if not self.execute(self._cursor, "select feature from "
                                              "_v_odbc_feature "
                                              "where spec_level = '3.5'",
                                None):
                return False
            else:
                results = self._cursor.fetchall()
                for c1 in results:
                    self.log.debug("c1 = %s" % (c1))

            if not self.execute(self._cursor, "select identifier_case, "
                                              "current_catalog, "
                                              "current_user", None):
                return False
            else:
                results = self._cursor.fetchall()
                for c1, c2, c3 in results:
                    self.log.debug("c1 = %s, c2 = %s, c3 = %s" % (c1, c2, c3))
                    # CATALOG-AND-LOAD.md 5.1: the login already asks the
                    # server for identifier_case. Keep the value as the
                    # catalog keeps its own read (catalog._CASE_ATTR), so
                    # that neither a catalog function nor the bulk load
                    # sends the same query again. A value that no
                    # identifier_folds row knows still fails in
                    # catalog.fold_name when a plain name needs it.
                    if isinstance(c1, str) and c1.strip():
                        self._catalog_identifier_case = c1.strip()

            return True

        self.message_types = {
            PARAMETER_STATUS: self.handle_PARAMETER_STATUS,
            READY_FOR_QUERY: self.handle_READY_FOR_QUERY,
            ROW_DESCRIPTION: self.handle_ROW_DESCRIPTION,
            ERROR_RESPONSE: self.handle_ERROR_RESPONSE,
            EMPTY_QUERY_RESPONSE: self.handle_EMPTY_QUERY_RESPONSE,
            DATA_ROW: self.handle_DATA_ROW,
            COMMAND_COMPLETE: self.handle_COMMAND_COMPLETE,
            PARSE_COMPLETE: self.handle_PARSE_COMPLETE,
            BIND_COMPLETE: self.handle_BIND_COMPLETE,
            CLOSE_COMPLETE: self.handle_CLOSE_COMPLETE,
            PORTAL_SUSPENDED: self.handle_PORTAL_SUSPENDED,
            NO_DATA: self.handle_NO_DATA,
            PARAMETER_DESCRIPTION: self.handle_PARAMETER_DESCRIPTION,
            NOTIFICATION_RESPONSE: self.handle_NOTIFICATION_RESPONSE,
            COPY_DONE: self.handle_COPY_DONE,
            COPY_DATA: self.handle_COPY_DATA,
            COPY_IN_RESPONSE: self.handle_COPY_IN_RESPONSE,
            COPY_OUT_RESPONSE: self.handle_COPY_OUT_RESPONSE}

        self._announced_client_type = handshake.ANNOUNCED_CLIENT_TYPE
        hs = handshake.Handshake(
            self._usock, self._sock, ssl, self.log, host=self.host,
            kerberos=self._kerberos,
            require_forward_secrecy=self._require_forward_secrecy)
        try:
            response = hs.startup(database, securityLevel,
                                  user, password, pgOptions)
        except BaseException as exc:
            # #134 review: close the TCP session at once on a failed login.
            hs.close_hard()
            if not isinstance(exc, (OSError, EOFError,
                                    handshake._kerberos.KerberosError,
                                    handshake._kerberos.KerberosUnavailable)):
                raise
            # #446: a read timeout, a reset or a Kerberos failure in the
            # login phase is an OperationalError (PEP 249), so that code
            # that catches smartwire.Error (and SQLAlchemy) sees it. The
            # original exception is the cause.
            raise OperationalError("login failed: %s: %s"
                                   % (type(exc).__name__, exc)) from exc

        if response is not False:
            # After a TLS upgrade the handshake holds a new socket and a new
            # socket file. Keep both, so that close() closes the TLS ones
            # (#12).
            self._usock = hs._usock
            self._sock = response
            self._flush = response.flush
            self._read = response.read
            self._write = response.write
            self._backend_key_data = getattr(hs, "backend_key_data", None)
            # #1025: from now on the connection watches its socket reads.
            self._watch_socket_file()
            # #1181: the login is complete. A later failure in __init__
            # closes the session with close() (see __init__).
            self.__dict__["_login_done"] = True
            # #842: a 64-bit varlena session (CP_VERSION 5 and 6) adds a
            # header of 16, not 12, to the typmod of a column.
            self._varlena64 = getattr(hs, "_hsVersion", None) in (
                handshake.CP_VERSION_5, handshake.CP_VERSION_6)
        else:
            why = hs.server_error
            hs.close_hard()
            # #337: a failed login is an OperationalError (and still a
            # ProgrammingError for one release).
            raise _server_error(why or "", default="OperationalError",
                                prefix="Error in handshake" +
                                (": " if why else ""))

        self._cursor = self.cursor()
        #  code = self.error = None
        self.error = None

        if not conn_send_query():
            self.log.warning("Error sending initial setup queries")

        self.commandNumber = 0

        if self.error is not None:
            raise _server_error(self.error)

        self.in_transaction = False
        self.query_timeout = self._session_query_timeout
        self._apply_session_settings()

    def __init__(self, *args, **kwargs):
        try:
            self._init(*args, **kwargs)
        except BaseException:
            # #1181: a failure after the login (an error of a setup query,
            # for example) left the session open until the garbage
            # collector ran Connection.__del__. Close it now: close() sends
            # Terminate and keeps the drain rules, so it never closes in
            # the middle of an answer.
            if (self.__dict__.get("_login_done")
                    and self.__dict__.get("_sock") is not None):
                try:
                    self.close()
                except Exception as exc:
                    self.log.warning("the failed connect could not close "
                                     "its session: %r", exc)
            # #563: a failed connect must not leave its log file open.
            log = self.__dict__.get("log")
            if isinstance(log, _ConnectionLog):
                log.close()
            raise
    # The signature of _init, for inspect.signature(Connection.__init__).
    __init__.__wrapped__ = _init

    @property
    def session_id(self):
        """The server session id of this connection: the backend pid that
        the server sent at login, the value of _V_SESSION.PID (#258). None
        when the server sent none. It stays readable after the connection
        is lost or closed, so that a caller can ask smartwire.session_state()
        whether the old session still runs. The cancel key is not exposed."""
        key_data = self._backend_key_data
        return None if key_data is None else key_data[0]

    def _apply_session_settings(self):
        """Run the active 'set' rows in rule_order (s.6). A failure closes
        the connection; a failed statement is never skipped."""
        for row, sql, checked, source in \
                session_settings.statements(self._session_settings):
            try:
                self.execute(self._cursor, sql, None)
            except Exception as exc:
                self._close_quietly()
                raise ProgrammingError(
                    "session setting '%s' failed: %s (from %s)"
                    % (row["name"], _server_text(exc), source)) from None
            self.log.debug("session setting %s = %r applied (from %s)",
                           row["name"], checked, source)

    def _close_quietly(self):
        for part in (self._sock, self._usock):
            try:
                part.close()
            except Exception:
                pass
        self._release_socket_file()     # #1181
        self._sock = None

        def _closed(*args):
            raise ConnectionClosedError()
        self._read = self._write = self._flush = _closed

    def cancel(self):
        """Cancel the statement that this connection runs now (#102, s.7,
        s.9.6).

        Sends a CancelRequest (int32 16, int32 80877102, pid, key) on a new
        socket to the same server. Safe to call from another thread: it never
        writes to the socket of this connection. Returns True when a request
        was sent, False when no statement of this connection runs."""
        return self._cancel_run(None)

    # #188: the number of cancel sends that are in flight. The end of each
    # statement waits until it is 0 (as Go's finish()), so a cancel that
    # comes late cannot hit the next statement.
    _cancel_inflight = 0
    _pending_interrupt = None

    def _cancel_cv(self):
        """The Condition on _cancel_lock (made on first use, and again when
        a test replaces _cancel_lock)."""
        lock = self._cancel_lock
        cv = self.__dict__.get("_cancel_cv_pair")
        if cv is None or cv[0] is not lock:
            # #1181: make the new objects BEFORE the lock. The garbage
            # collector can run at an allocation and close an abandoned
            # connection on this thread; with an open result that close
            # drains for up to drain_timeout. Inside the lock it stalled
            # the first statement of every other connection. The block
            # below only reads and stores.
            new = (lock, threading.Condition(lock))
            with _EXEC_LOCK_INIT:
                cv = self.__dict__.get("_cancel_cv_pair")
                if cv is None or cv[0] is not lock:
                    cv = new
                    self.__dict__["_cancel_cv_pair"] = cv
        return cv[1]

    def _cancel_done(self, cv):
        with cv:
            self._cancel_inflight -= 1
            cv.notify_all()

    def _wait_cancels(self, cv):
        """Caller holds cv: wait until no cancel send is in flight, for
        CANCEL_CONNECT_TIMEOUT at most."""
        end = _monotonic() + self.CANCEL_CONNECT_TIMEOUT
        while self._cancel_inflight > 0:
            left = end - _monotonic()
            if left <= 0:
                self.log.warning("a cancel request is still in flight after "
                                 "%s s: the next statement can get it",
                                 self.CANCEL_CONNECT_TIMEOUT)
                return
            cv.wait(left)

    def _cancel_run(self, cursor):
        # cursor None: any run of this connection; else only a run of that
        # cursor (s.9.6.4).
        cv = self._cancel_cv()
        with cv:
            if self._running is None or (
                    cursor is not None and self._running_cursor is not cursor):
                return False        # s.9.9.4: nothing runs, key or not
            self._require_cancel_key("cancel()")
            run = self._running
            wake = self._late_cancel_wait()
        if wake is not None:
            # #1025: the answer can be complete already. A helper thread
            # sends the cancel only when the reader must wait for the
            # server, so that this call never blocks on a paused stream.
            t = threading.Thread(target=self._cancel_after_wake,
                                 args=(run, wake, "cancel"), daemon=True)
            t.start()
            return True
        return self._cancel_send_for(run, "cancel")

    def _cancel_if_running(self, seq):
        # The timer thread: cancel only the run that started it (s.9.6.2).
        cv = self._cancel_cv()
        with cv:
            if self._running != seq:
                return
            wake = self._late_cancel_wait()
        if wake is not None:
            self._cancel_after_wake(seq, wake, "timeout")
            return
        self._cancel_send_for(seq, "timeout")

    def _cancel_after_wake(self, seq, wake, kind):
        """#1025: wait until the reader releases the cancel (it must wait
        for the server, or a bound passed) or the statement ends. Then send
        it only when the statement still runs."""
        what = "query_timeout" if kind == "timeout" else "cancel()"
        self.log.info("%s: the cancel request waits until the driver has "
                      "read the bytes that are already here", what)
        cv = self._cancel_cv()
        # S2 (cross-driver rule): a hard cap from the timeout or cancel()
        # moment. The probe and the read bounds act only when the
        # application reads. An application that stops fetching (or reads
        # a streaming answer slowly) would hold the cancel for ever, and
        # the statement would run on. At the cap this thread sends the
        # cancel, whatever the reader does. A cap cancel that crosses a
        # complete answer gives the late 'E' (_late_cancel_error).
        end = _monotonic() + self.LATE_CANCEL_HARD_CAP
        while True:
            left = end - _monotonic()
            if left <= 0:
                with cv:
                    if self._running != seq:
                        return
                    if self._late_wake is wake:
                        self._late_wake = None  # the reader stops probing
                self.log.warning("%s: the answer did not reach 'Z' within "
                                 "%s s: the driver sends the cancel request",
                                 what, self.LATE_CANCEL_HARD_CAP)
                break
            # A bounded wait: a Ctrl-C between `_late_wake = None` and
            # `wake.set()` (_release_late_cancel) can leave the Event
            # unset. The thread then sees that the statement ended.
            if wake.wait(min(left, 0.5)):
                break
            with cv:
                if self._running != seq:
                    return
        try:
            self._cancel_send_for(seq, kind)
        except Exception as exc:
            self.log.warning("cancel(): the cancel was not sent: %s", exc)

    def _cancel_send_for(self, seq, kind):
        """Send the cancel of run seq. kind "timeout": the query_timeout
        timer; "cancel": cancel(). Returns True when a request was sent."""
        cv = self._cancel_cv()
        with cv:
            if self._running != seq:
                # #1025: the answer reached 'Z' first. A cancel now would
                # reach an idle session and abort its transaction.
                return False
            ticket = self._cancel_ticket()
            self._cancel_inflight += 1
            self._late_cancel_sent = True
        try:
            try:
                sent = self._send_cancel(ticket)
            except Exception as exc:
                if kind != "timeout":
                    raise
                # s.9.9.3: the statement runs on, and a later error of it
                # is not a timeout.
                self.log.warning("query_timeout: the cancel was not sent, "
                                 "the statement runs on: %s", exc)
                return False
            with cv:
                if kind == "timeout":
                    # #188: a timeout counts only after a successful send.
                    # The end of the statement waits for this send, so it
                    # sees the flag.
                    self._timed_out = seq
                elif sent:
                    # #572: only a sent cancel lets the end of this run
                    # read "Transaction rolled back by client" as a cancel.
                    self._user_cancelled = seq
            return sent
        finally:
            self._cancel_done(cv)

    # #1025: the bounds of a cancel that waits for the reader (the same
    # values as the Go driver). A probe read waits LATE_CANCEL_PROBE_WAIT
    # for a byte; no byte means that the statement still runs. More than
    # LATE_CANCEL_MAX_BYTES read (more than the socket buffers hold) or
    # LATE_CANCEL_MAX_READ seconds spent in socket reads without 'Z' mean
    # that the server still sends: the cancel goes out.
    LATE_CANCEL_PROBE_WAIT = 0.005
    LATE_CANCEL_MAX_BYTES = 8 << 20
    LATE_CANCEL_MAX_READ = 1.0
    # #1025: the longest wait for a late 'E' after a statement that ended
    # although a cancel went out for it (measured on NPS 11.2: the 'E' is
    # on the socket before the server closes the cancel socket).
    LATE_CANCEL_ERROR_WAIT = 0.5
    # S2 (cross-driver rule, coordinator decision): the longest time that a
    # cancel waits for the reader, from the timeout or cancel() moment.
    LATE_CANCEL_HARD_CAP = 30.0

    # #1025 state. _sock_waiting: the reader waits in a socket read with
    # no byte here. _late_wake: the Event of a cancel that waits for the
    # reader. _late_inline: the interrupt whose cancel the reader sends
    # itself (rule F recovery). _late_cancel_sent: a cancel request went
    # out during the current (or last) statement.
    _sock_watched = False
    _sock_waiting = False
    _late_wake = None
    _late_inline = None
    _late_bytes = 0
    _late_read = 0.0
    _late_cancel_sent = False
    _ext_loading = False
    _drain_saw_error = False
    _drain_timeout = 60.0
    _err_watchdog = None
    _err_deadline = 0.0
    # Review M2: a Ctrl-C that came just after a probe read got data. The
    # reader raises it at the next message boundary.
    _read_interrupt = None

    # #977: set by smartwire.pool. With _track_session, every SQL text is
    # checked, and a text that can change the session (SET, a temporary
    # table, CALL ...) marks it dirty: the pool then closes it.
    _track_session = False
    _session_dirty = False

    def mark_session_dirty(self):
        """#977: tell a pool that this session changed in a way that the
        driver cannot see (for example "SELECT my_proc()", a procedure that
        runs SET). The pool then closes the session at its return, and
        never gives it to another caller."""
        self._session_dirty = True

    def _watch_socket_file(self):
        """#1025: let the socket file report its socket reads to this
        connection. A file that is not from _socket_file (a test double)
        is not watched: a cancel then goes out at once, as before."""
        raw = getattr(self._sock, "_watch", None) if isinstance(
            self._sock, _ExactFile) else None
        self._release_socket_file(keep=self._sock)
        if isinstance(raw, _WatchedRaw):
            raw.owner = self
            self._sock_watched = True
            self.__dict__["_open_socket_file"] = self._sock
            _OPEN_SOCKET_FILES.add(self._sock)
        else:
            self._sock_watched = False

    def _release_socket_file(self, keep=None):
        """#1181: remove the socket file of this connection from
        _OPEN_SOCKET_FILES and clear its owner, unless it is keep."""
        f = self.__dict__.get("_open_socket_file")
        if f is None or f is keep:
            return
        del self.__dict__["_open_socket_file"]
        _OPEN_SOCKET_FILES.discard(f)
        raw = getattr(f, "_watch", None)
        if isinstance(raw, _WatchedRaw):
            raw.owner = None

    def _late_cancel_wait(self):
        """#1025, caller holds the cancel lock: None when the cancel must go
        out now, else the Event to wait for. The cancel goes out now when
        the reader waits for the server, when a cancel went out already for
        this statement, when an external-table load sends a file (the
        reader does not read then), or when the socket reads are not
        watched."""
        if (not self._sock_watched or self._sock_waiting
                or self._late_cancel_sent or self._ext_loading):
            return None
        if self._late_wake is None:
            self._late_wake = threading.Event()
            self._late_bytes, self._late_read = 0, 0.0
        return self._late_wake

    def _release_late_cancel(self):
        """#1025, caller holds the cancel lock: let a waiting cancel go out.
        Returns the interrupt whose cancel the caller must send itself."""
        wake, self._late_wake = self._late_wake, None
        if wake is not None:
            wake.set()
        inline, self._late_inline = self._late_inline, None
        return inline

    def _watched_recv(self, raw, b):
        """#1025: every socket read of the connection. When a cancel waits,
        take the bytes that are already here first (a probe read), and let
        the cancel go out when a probe finds no byte or a bound passes.
        Else mark the wait for the server, so that a cancel goes out at
        once (rule as the Go driver's readSock)."""
        cv = self._cancel_cv()
        inline = None
        with cv:
            waiting = (self._late_wake is not None
                       or self._late_inline is not None)
            probe = waiting and (
                self._late_bytes < self.LATE_CANCEL_MAX_BYTES
                and self._late_read < self.LATE_CANCEL_MAX_READ)
            if waiting and not probe:
                self.log.info("the answer did not reach 'Z' within the read "
                              "bounds: the driver sends the cancel request")
                inline = self._release_late_cancel()
            if not probe:
                self._sock_waiting = True
        if probe:
            n = self._probe_recv(raw, b)
            if n is not None:
                return n
            with cv:
                inline = self._release_late_cancel()
                self._sock_waiting = True
        try:
            if inline is not None:
                # The rule F recovery: this thread sends the cancel, then
                # waits for the answer of the server.
                self._cancel_for_drain(inline)
            return raw._inner.readinto(b)
        finally:
            self._sock_waiting = False

    def _probe_recv(self, raw, b):
        """#1025: read the bytes that are here, with a short wait. Returns
        the count (0 at EOF), or None when no byte came."""
        import ssl
        sock = raw._sockobj
        start = _monotonic()
        try:
            old = sock.gettimeout()
        except OSError:
            return None
        n = None
        ki = None
        try:
            sock.settimeout(self.LATE_CANCEL_PROBE_WAIT)
            try:
                n = sock.recv_into(b)
            except (socket.timeout, BlockingIOError, InterruptedError,
                    ssl.SSLWantReadError):
                n = None
        finally:
            # Review M2: once recv_into returned data, the bytes are only
            # in b. Python raises a pending Ctrl-C at the next call here;
            # an exception now would lose the bytes (the buffered file
            # never learns their count), and the stream would be out of
            # step. So the clean-up catches the interrupt, always puts the
            # old timeout back, and the read returns the bytes.
            for _try in range(3):
                try:
                    try:
                        sock.settimeout(old)
                    except OSError:
                        pass
                    break
                except KeyboardInterrupt as exc:
                    ki = ki or exc
            try:
                took = _monotonic() - start
                with self._cancel_cv():
                    self._late_bytes += n or 0
                    self._late_read += took
            except KeyboardInterrupt as exc:
                ki = ki or exc
        if ki is not None:
            if not n:
                raise ki        # no byte was read: nothing is lost
            # The reader raises it at the next message boundary
            # (_raise_read_interrupt). No call here: a call is a point
            # where Python raises a second pending interrupt.
            if self._read_interrupt is None:
                self._read_interrupt = ki
        return n

    def _raise_read_interrupt(self):
        """Review M2: raise the Ctrl-C that a probe read kept back, at a
        point where the stream position is known."""
        ki = self._read_interrupt
        if ki is not None:
            self._read_interrupt = None
            self.log.warning("an interrupt came during a socket read: the "
                             "driver raises it after the bytes of that "
                             "read")
            raise ki

    def _answer_at_z(self):
        """#1025: the answer reached 'Z'. A cancel that still waits for the
        reader is void: the statement does not run any more."""
        if getattr(self, "_cancel_lock", None) is None:
            self._release_late_cancel()   # a test double with no lock
            return
        with self._cancel_cv():
            self._running = None
            self._running_cursor = None
            self._release_late_cancel()

    def _require_cancel_key(self, what):
        if self._backend_key_data is None:
            raise OperationalError(
                "%s is set but the server sent no cancel key, so the driver "
                "cannot enforce it" % what if what == "query_timeout" else
                "%s: the server sent no cancel key, so the driver cannot "
                "cancel a statement" % what)

    def _cancel_ticket(self):
        # Caller holds _cancel_lock (s.9.6.3): take pid and key here, send
        # outside the lock. Review N4: the ticket also names the statement
        # that it cancels.
        warn_tls = False
        if not self._cancel_tls_warned and _is_tls_socket(self._usock):
            self._cancel_tls_warned = warn_tls = True
        pid, key = self._backend_key_data
        return pid, key, warn_tls, getattr(self, "_statement_seq", None)

    CANCEL_CONNECT_TIMEOUT = 5.0

    def _send_cancel(self, ticket):
        pid, key, warn_tls = ticket[:3]
        packet = struct.pack("!iiii", 16, 80877102, pid, key)
        # NPS does TLS only inside its own handshake: a TLS-first cancel
        # socket hangs, and a plaintext cancel works on a TLS session
        # (measured on 7.2 and 11.2). So the cancel stays plaintext.
        if warn_tls:
            self.log.warning(
                "query cancel on a TLS session is sent in plaintext: an "
                "observer on the network learns this session's cancel key "
                "and can cancel its statements (no data is exposed)")
        target = self._cancel_target
        s = None
        # #188: one 5 s deadline for connect, send and the wait for EOF.
        deadline = _monotonic() + self.CANCEL_CONNECT_TIMEOUT
        addr = target[0] if len(target) == 1 else target

        def left():
            rest = deadline - _monotonic()
            if rest <= 0:
                raise socket.timeout("timed out")
            return rest
        try:
            if len(target) == 1:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.settimeout(left())
                s.connect(addr)
            else:
                # The target is the numeric peer address of the main
                # socket: one address, no DNS lookup.
                s = socket.create_connection(addr, timeout=left())
            s.sendall(packet)
            # #188 (as libpq): the server closes the cancel socket after it
            # has applied the cancel. Wait for that EOF, so that a late
            # cancel cannot hit the next statement of this connection.
            try:
                while True:
                    s.settimeout(left())
                    if not s.recv(64):
                        break
            except socket.timeout:
                self.log.warning("cancel request for backend pid %s: the "
                                 "server did not close the cancel socket "
                                 "in %s s", pid, self.CANCEL_CONNECT_TIMEOUT)
            except OSError:
                pass  # a reset: the server closed the socket
        except socket.error as exc:
            self.log.warning("cancel request to %s failed: %s", addr, exc)
            raise InterfaceError("cancel request failed", exc)
        finally:
            if s is not None:
                s.close()
        self.log.info("cancel request sent for backend pid %s", pid)
        # #1025: a late cancel can abort an idle transaction; the end of
        # the statement reads its answer. Review N4: set under the lock,
        # and only while the statement of the ticket is the last one. The
        # end of a statement waits for a send CANCEL_CONNECT_TIMEOUT at
        # most, so a slower send must not mark the next statement.
        lock = getattr(self, "_cancel_lock", None)
        with self._cancel_cv() if lock is not None else _NO_LOCK:
            if len(ticket) < 4 or ticket[3] == getattr(
                    self, "_statement_seq", None):
                self._late_cancel_sent = True
            else:
                self.log.warning("the cancel request for backend pid %s "
                                 "ended after the next statement started",
                                 pid)
        return True

    def handle_ERROR_RESPONSE(self, data, ps):
        msg = dict(
            (
                s[:1].decode(self._client_encoding),
                s[1:].decode(self._client_encoding)) for s in
            data.split(NULL_BYTE) if s != b'')

        response_code = msg[RESPONSE_CODE]
        if response_code == '28000':
            cls = InterfaceError
        elif response_code == '23505':
            cls = IntegrityError
        else:
            cls = ProgrammingError

        self.error = cls(msg)

    def handle_EMPTY_QUERY_RESPONSE(self, data, ps):
        self.error = ProgrammingError("query was empty")

    def handle_CLOSE_COMPLETE(self, data, ps):
        pass

    def handle_PARSE_COMPLETE(self, data, ps):
        # Byte1('1') - Identifier.
        # Int32(4) - Message length, including self.
        pass

    def handle_BIND_COMPLETE(self, data, ps):
        pass

    def handle_PORTAL_SUSPENDED(self, data, cursor):
        pass

    def handle_PARAMETER_DESCRIPTION(self, data, ps):
        # Well, we don't really care -- we're going to send whatever we
        # want and let the database deal with it.  But thanks anyways!

        # count = h_unpack(data)[0]
        # type_oids = unpack_from("!" + "i" * count, data, 2)
        pass

    def handle_COPY_DONE(self, data, ps):
        self._copy_done = True

    def handle_COPY_OUT_RESPONSE(self, data, ps):
        # Int8(1) - 0 textual, 1 binary
        # Int16(2) - Number of columns
        # Int16(N) - Format codes for each column (0 text, 1 binary)

        is_binary, num_cols = bh_unpack(data)
        # column_formats = unpack_from('!' + 'h' * num_cols, data, 3)
        if ps.stream is None:
            raise InterfaceError(
                "An output stream is required for the COPY OUT response.")

    def handle_COPY_DATA(self, data, ps):
        ps.stream.write(data)

    def handle_COPY_IN_RESPONSE(self, data, ps):
        # Int16(2) - Number of columns
        # Int16(N) - Format codes for each column (0 text, 1 binary)
        is_binary, num_cols = bh_unpack(data)
        # column_formats = unpack_from('!' + 'h' * num_cols, data, 3)
        if ps.stream is None:
            raise InterfaceError(
                "An input stream is required for the COPY IN response.")

        bffr = bytearray(8192)
        while True:
            bytes_read = ps.stream.readinto(bffr)
            if bytes_read == 0:
                break
            self._write(COPY_DATA + i_pack(bytes_read + 4))
            self._write(bffr[:bytes_read])
            self._flush()

        # Send CopyDone
        # Byte1('c') - Identifier.
        # Int32(4) - Message length, including self.
        self._write(COPY_DONE_MSG)
        self._write(SYNC_MSG)
        self._flush()

    def handle_NOTIFICATION_RESPONSE(self, data, ps):
        ##
        # A message sent if this connection receives a NOTIFY that it was
        # LISTENing for.
        # <p>
        # Stability: Added in smartwire v1.03.  When limited to accessing
        # properties from a notification event dispatch, stability is
        # guaranteed for v1.xx.
        backend_pid = i_unpack(data)[0]
        idx = 4
        null = data.find(NULL_BYTE, idx) - idx
        condition = data[idx:idx + null].decode("ascii")
        idx += null + 1
        null = data.find(NULL_BYTE, idx) - idx
        # additional_info = data[idx:idx + null]

        self.notifications.append((backend_pid, condition))

    def cursor(self):
        """Creates a :class:`Cursor` object bound to this
        connection.
        This function is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        """
        # #407: a closed connection gives no cursor (PEP 249). Before, the
        # error came late, at the first execute().
        self._check_open()
        return Cursor(self)

    # Transactions (#146, #154). With autocommit=True (the default) NPS
    # runs every statement in its own transaction. With autocommit=False the
    # driver sends BEGIN before the first statement of each transaction and
    # COMMIT or ROLLBACK on commit() / rollback(). The state follows the
    # command tags BEGIN, COMMIT and ROLLBACK, also when they come from SQL
    # text. Measured on NPS 7.2 and 11.2: after an error inside a
    # transaction the server answers later statements with the tag
    # *ABORT STATE* and does nothing, and COMMIT answers COMMIT but rolls
    # back. So the driver marks the transaction failed at the first error:
    # later statements raise TransactionAbortedError, and commit() rolls
    # back and raises TransactionRolledBackError. NPS runs every
    # transaction as SERIALIZABLE.

    @property
    def autocommit(self):
        """True (the default): each statement commits. False: statements
        run in a transaction that commit() or rollback() ends. Setting True
        while a transaction is open commits it (as JDBC setAutoCommit)."""
        return self._autocommit

    @autocommit.setter
    def autocommit(self, value):
        self._refuse_in_tx_block("setting autocommit")
        value = bool(value)
        if value and not self._autocommit and self.in_transaction:
            self.commit()
        self._autocommit = value

    def _check_open(self):
        if self._sock is None:
            raise ConnectionClosedError()

    def _ext_expect(self, path):
        """Before a load statement of the driver's own temporary file: the
        server may read only this file, and write its log files only into
        the directory of the file (CATALOG-AND-LOAD.md section 7; review
        of PR #1110, N1 and N2). _ext_expect_end() ends it."""
        # The same form as the path in the SQL and as the compare of the
        # file request (_is_expected_load): no Windows verbatim prefix.
        real = _realpath(path)
        self._ext_expected_load = real
        self._ext_expected_dir = os.path.dirname(real)
        self._ext_expected_served = False

    def _ext_expect_end(self):
        """End _ext_expect(). True when the server read the file to its
        end (the driver sent DONE)."""
        served = bool(self._ext_expected_served)
        self._ext_expected_load = None
        self._ext_expected_dir = None
        self._ext_expected_served = False
        return served

    def _refuse_in_tx_block(self, what):
        # Inside conn.transaction() only the end of the block commits or
        # rolls back. An early commit() would make the rest of the block a
        # second transaction, and an exception after it could no longer
        # undo the committed part.
        if self._tx_block:
            raise ProgrammingError(
                "%s inside conn.transaction(): the block commits or rolls "
                "back at its end" % what)

    def transaction(self):
        """A context manager for one transaction (CATALOG-AND-LOAD.md
        section 6)::

            with conn.transaction():
                cur.execute(...)
                cur.execute(...)

        The block commits when it ends normally. An exception in the block
        rolls the transaction back and raises again. If a statement of the
        block failed and the caller caught the error, the end of the block
        raises TransactionRolledBackError: NPS rolled the transaction back.

        Under autocommit the block turns autocommit off and back on at its
        end. The block must start with no open transaction: NPS has no
        savepoints, so a nested call or a call while a transaction is open
        raises ProgrammingError and sends nothing. Inside the block,
        commit(), rollback(), setting autocommit and COMMIT or ROLLBACK in
        SQL text raise ProgrammingError."""
        return _TransactionBlock(self)

    def commit(self):
        """Commits the current database transaction.
        This function is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        With no open transaction it sends nothing. A failed transaction is
        rolled back, and TransactionRolledBackError is raised. When the
        connection is lost during the COMMIT round trip, the outcome is
        unknown: CommitOutcomeUnknownError (sqlstate 08007) is raised (#242).
        """
        self._check_open()
        self._refuse_in_tx_block("commit()")
        # #408: an open result can still change the transaction state (an
        # error after its rows fails the transaction). Read it first.
        self._end_stream(any_thread=True)
        # #1025: a late cancel answer aborts the transaction on the server.
        # Read it before the COMMIT, because NPS answers the COMMIT of an
        # aborted transaction with the tag COMMIT and rolls back.
        self._absorb_late_cancel()
        if not self.in_transaction:
            return
        if self._tx_failed:
            self._send_rollback()
            raise TransactionRolledBackError(
                "the transaction was rolled back, not committed: a "
                "statement in it failed")
        try:
            self.execute(self._cursor, "commit", None)
        except Exception as exc:
            if self._commit_failed(exc):
                return  # the server's COMMIT tag arrived: committed
            # A server error answer: the server did not commit. End the
            # transaction, so that the next statement starts clean.
            if self._sock is not None and self.in_transaction:
                try:
                    self.execute(self._cursor, "rollback", None)
                except Exception as rb_exc:
                    self.log.warning("ROLLBACK after a failed COMMIT "
                                     "failed: %s", rb_exc)
            raise TransactionRolledBackError(
                "COMMIT failed, the transaction is rolled back: %s"
                % _server_text(exc)) from exc
        if self._commit_ignored:
            raise _commit_ignored_error(self._commit_ignored)
        # Rule F (b): only this answer's own COMMIT tag is a commit.
        if self._last_tx_tag == b"ROLLBACK" and not self.in_transaction:
            raise TransactionRolledBackError(
                "COMMIT was answered with ROLLBACK: the transaction is "
                "rolled back, not committed")
        if self.in_transaction or self._last_tx_tag != b"COMMIT":
            raise OperationalError(
                "COMMIT did not end the transaction (last transaction tag "
                "%r)" % self._last_tx_tag)

    def _commit_failed(self, exc):
        """#242: classify an exception of the COMMIT round trip. Returns
        True when the server committed, False for a server error answer on
        a live connection (the caller then rolls back and raises
        TransactionRolledBackError), and raises for the other outcomes.

        The tags of this answer decide first, because they are what the
        server did: the tag COMMIT means committed, the tag ROLLBACK means
        rolled back. Without a tag, a lost link (or a connection that the
        stream recovery closed) means that the answer is lost: the server
        may have committed, so the outcome is unknown. A ROLLBACK is never
        sent then: the socket is dead."""
        tag = self._last_tx_tag
        if self._interrupt_rolled_back:
            raise TransactionRolledBackError(
                "COMMIT was interrupted (%s) and the driver rolled the "
                "transaction back: it is not committed"
                % _server_text(exc)) from exc
        if tag == b"COMMIT" and self._commit_ignored:
            raise _commit_ignored_error(self._commit_ignored, exc) from exc
        if tag == b"COMMIT":
            # The server committed before the failure. Report the commit;
            # a dead connection raises at its next use.
            self.in_transaction = False
            self._tx_failed = False
            self.log.warning("COMMIT was committed, then the statement "
                             "failed (%r)", exc)
            return True
        if tag == b"ROLLBACK":
            raise TransactionRolledBackError(
                "COMMIT was answered with ROLLBACK, then the statement "
                "failed (%s): the transaction is rolled back, not committed"
                % _server_text(exc)) from exc
        if self._sock is None or _link_lost(exc):
            self.log.warning("the connection was lost during COMMIT (%r): "
                             "the commit outcome is unknown", exc)
            raise CommitOutcomeUnknownError(
                "the connection was lost during COMMIT (%s): the commit "
                "outcome is unknown; the server may have committed the "
                "transaction. Read the data again before you retry"
                % _server_text(exc)) from exc
        return False

    def _send_rollback(self):
        """Send ROLLBACK; raise unless its own answer has the ROLLBACK tag
        (rule F (b): never report success one answer behind)."""
        self.execute(self._cursor, "rollback", None)
        if self._last_tx_tag != b"ROLLBACK" or self.in_transaction:
            raise OperationalError(
                "ROLLBACK was not confirmed by the server (last transaction "
                "tag %r); the transaction state is unknown"
                % self._last_tx_tag)

    def rollback(self):
        """Rolls back the current database transaction.
        This function is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.
        With no open transaction it sends nothing. It also ends a failed
        transaction.
        """
        self._check_open()
        self._refuse_in_tx_block("rollback()")
        self._end_stream(any_thread=True)
        if not self.in_transaction:
            return
        self._send_rollback()

    def close(self):
        """Closes the database connection.
        If the connection is already closed,
        this raises ConnectionClosedError()
        This function is part of the `DBAPI 2.0 specification
        <http://www.python.org/dev/peps/pep-0249/>`_.

        #188: when a statement runs on another thread, close() first
        cancels it and waits until it reached ReadyForQuery (at most
        DRAIN_SECONDS; the cancel is sent once more at half of it). NPS 7.2
        restarts when a socket closes under a running query.
        """
        lock = self._wait_for_running_statement()
        try:
            self._abort_stream()
            self._close_now()
        finally:
            if lock is not None:
                lock.release()

    def _wait_for_running_statement(self):
        """Returns the busy lock, held, or None."""
        cancel_lock = getattr(self, "_cancel_lock", None)
        if cancel_lock is None or getattr(self, "_sock", None) is None:
            return None
        lock = self._exec_lock()
        if lock.acquire(blocking=False):
            return lock     # no statement runs on another thread
        half = DRAIN_SECONDS / 2.0
        for attempt in (1, 2):
            with cancel_lock:
                running = getattr(self, "_running", None) is not None
            if running:
                self.log.warning("close() while a statement runs on another "
                                 "thread: the driver cancels it (attempt %d) "
                                 "and waits for its end", attempt)
                try:
                    self._cancel_run(None)
                except Exception as exc:
                    self.log.warning("close(): the cancel was not sent: %s",
                                     exc)
            if lock.acquire(timeout=half):
                return lock
        self.log.warning("close(): the statement on another thread did not "
                         "end in %s s: the socket is closed under it",
                         DRAIN_SECONDS)
        return None

    def _close_now(self):
        try:
            # Byte1('X') - Identifies the message as a terminate message.
            # Int32(4) - Message length, including self.
            self._write(TERMINATE_MSG)
            self._flush()
            self._sock.close()
        except AttributeError:
            raise ConnectionClosedError()
        except ValueError:
            raise ConnectionClosedError()
        except socket.error:
            pass
        finally:
            self._usock.close()
            # #1181: the closed socket file no longer reports to this
            # connection, and the set of open files lets it go.
            self._release_socket_file()
            self._sock = None
            # #563: close the log file of this connection.
            log = self.__dict__.get("log")
            if isinstance(log, _ConnectionLog):
                log.close()
            # The server rolls back an open transaction when the session
            # ends; close() never commits.
            self.in_transaction = False
            self._tx_failed = False

    def handle_READY_FOR_QUERY(self, data, ps):
        # NPS sends ReadyForQuery with an empty body: it has no
        # transaction-status byte (#146). The transaction state comes from
        # the command tags (handle_COMMAND_COMPLETE, _track_tx).
        pass

    def inspect_datetime(self, value):
        if value.tzinfo is None:
            return self.py_types[1114]  # timestamp
        else:
            return self.py_types[1184]  # send as timestamptz

    def inspect_int(self, value):
        if min_int2 < value < max_int2:
            return self.py_types[21]
        if min_int4 < value < max_int4:
            return self.py_types[23]
        if min_int8 < value < max_int8:
            return self.py_types[20]

    def make_params(self, values):
        params = []
        for value in values:
            typ = type(value)
            try:
                params.append(self.py_types[typ])
            except KeyError:
                try:
                    params.append(self.inspect_funcs[typ](value))
                except KeyError as e:
                    param = None
                    for k, v in self.py_types.items():
                        try:
                            if isinstance(value, k):
                                param = v
                                break
                        except TypeError:
                            pass

                    if param is None:
                        for k, v in self.inspect_funcs.items():
                            try:
                                if isinstance(value, k):
                                    param = v(value)
                                    break
                            except TypeError:
                                pass
                            except KeyError:
                                pass

                    if param is None:
                        raise NotSupportedError(
                            "type " + str(e) + " not mapped to pg type")
                    else:
                        params.append(param)

        return tuple(params)

    def handle_ROW_DESCRIPTION(self, data, cursor):
        count = h_unpack(data)[0]
        idx = 2
        for i in range(count):
            name = data[idx:data.find(NULL_BYTE, idx)]
            idx += len(name) + 1
            field = dict(zip(("type_oid", "type_size", "type_modifier",
                              "format"), ihic_unpack(data, idx)))
            field['name'] = name
            idx += 11
            cursor.ps['row_desc'].append(field)
            field['nzpy_fc'], field['func'] = \
                self.pg_types[field['type_oid']]
            if field['type_oid'] in (1114, 1184) and not self._text_values:
                # #342: NPS sends TIMESTAMP as text here; give a datetime,
                # as the table path does.
                field['func'] = self._timestamp_text_in
            elif field['type_oid'] in _JSON_TEXT_OIDS:
                # #1063: before, the default strict UTF-8 text reader
                # raised 22021 for a JSON value in LATIN9 bytes.
                field['func'] = self._json_text_in

    def _timestamp_text_in(self, data, offset, length):
        return _typed_timestamp(
            data[offset:offset + length].decode(self._client_encoding))

    def Prepare(self, cursor, query, vals):

        statement, make_args = convert_paramstyle(smartwire.paramstyle, query)
        args = make_args(vals)
        if isinstance(args, dict):
            # #337: '?' binds by position. A dict gave a bare KeyError: 0.
            raise ProgrammingError(
                "parameters are a dict, but the statement uses '?' "
                "placeholders, which bind by position: pass a list or tuple")

        def render(arg, pos):
            if arg is None:
                return 'NULL'
            # #406: pandas.NaT is a datetime subclass. str() gave 'NaT',
            # which the server refuses. NaT means "no value", as None does.
            if (type(arg).__name__ == 'NaTType'
                    and type(arg).__module__.startswith('pandas')):
                return 'NULL'
            # #406: NPS TIMESTAMP has no time zone. str() of an aware
            # datetime gave '...+05:00', and the server dropped the offset
            # in silence: it stored a different instant. A guess of the
            # wanted zone can also be wrong, so the driver refuses the value
            # and the caller converts it. An aware time is kept: TIMETZ
            # accepts its offset, and TIME refuses it with an error.
            if (isinstance(arg, datetime.datetime)
                    and arg.utcoffset() is not None):
                raise InterfaceError(
                    "parameter %d is a timezone-aware datetime; NPS "
                    "TIMESTAMP has no time zone and would drop the offset. "
                    "Convert it first, for example "
                    "value.astimezone(datetime.timezone.utc)"
                    ".replace(tzinfo=None)" % pos)
            # #613: numpy.timedelta64 is a numpy integer, so the number path
            # below bound a nanosecond value as a bare integer (silent wrong
            # data) and raised a raw TypeError for the other units.
            # numpy.datetime64 was refused. Both render as typed literals.
            if (type(arg).__module__ == 'numpy'
                    and type(arg).__name__ in ('timedelta64', 'datetime64')):
                return _numpy_time_literal(arg, pos)
            # #613: pandas.Timedelta keeps nanoseconds that the timedelta
            # fields below do not show. NPS INTERVAL stops at microseconds,
            # so the driver refuses a value that would lose them.
            if (isinstance(arg, datetime.timedelta)
                    and type(arg).__module__.startswith('pandas')
                    and getattr(arg, 'nanoseconds', 0)):
                raise InterfaceError(
                    "parameter %d (%r) has nanoseconds; NPS INTERVAL keeps "
                    "only microseconds" % (pos, arg))
            # #492: the exported Interval and timedelta render as a typed
            # INTERVAL literal; the text has only digits, signs, spaces and
            # colons. Before, both were refused, so smartwire.Interval was
            # dead public API.
            if isinstance(arg, datetime.timedelta):
                # Python keeps days negative and seconds positive
                # (-1 day, +5 s); one signed total gives '-23:59:55'.
                return _interval_literal(
                    None, 0, (arg.days * 86400 + arg.seconds) * 1000000
                    + arg.microseconds)
            if isinstance(arg, Interval):
                return _interval_literal(arg.months, arg.days,
                                         arg.microseconds)
            # #492: PGJson, PGJsonb, PGEnum and PGTsvector render as a quoted
            # text literal (the JSON text for PGJson and PGJsonb), through
            # the same quote and NUL guard as str below. NPS 7.2 has no JSON
            # type; the caller casts where the server has one.
            if isinstance(arg, (PGJson, PGJsonb)):
                arg = dumps(arg.value)
            elif isinstance(arg, PGType):
                arg = str(arg.value)
            # #480: str() of a dict is its Python repr ("{'a': 1}"), not
            # JSON. The server stored that text, which no reader expects.
            # The driver cannot know the wanted form, so it refuses.
            if isinstance(arg, dict):
                raise NotSupportedError(
                    "parameter %d is a dict; NPS has no JSON type here and "
                    "str() would store the Python repr. Pass "
                    "json.dumps(value) for JSON text" % pos)
            if isinstance(arg, (str, datetime.time, datetime.date,
                                datetime.datetime)):
                # This interpolated text is what actually executes, so quote
                # characters in the value MUST be escaped — upstream nzpy
                # doesn't, and a value like "O'Brien" produced broken SQL
                # (and an injection vector). Only the single quote needs
                # doubling: Netezza treats backslashes in string literals
                # LITERALLY (verified by round-trip on NPS 7.2.1.11 and
                # 11.2.1.10 — doubling backslashes came back doubled).
                text = str(arg)
                # A NUL byte would TRUNCATE the statement on the wire: the
                # simple-query message is the SQL text followed by a single
                # trailing NUL, so the backend reads it as a C string and
                # executes only the prefix — silently dropping any trailing
                # predicate (``... WHERE name = '<arg>' AND deleted =
                # false``). That is a NUL-truncation injection, so it is
                # refused rather than escaped: a NUL has no representation
                # inside a Netezza string literal to escape it into.
                if '\x00' in text:
                    raise InterfaceError(
                        "parameter value contains a NUL byte, which would "
                        "truncate the query on the wire")
                return "'" + text.replace("'", "''") + "'"
            if isinstance(arg, bytes):
                # HEX-encode. The old code decoded the raw bytes straight
                # into x'...': any 0x27 byte closed the literal (a direct
                # injection vector, proven in the 2026-09 security review)
                # and a 0x00 byte truncated the statement on the wire,
                # bypassing the NUL guard above.
                return "x'" + arg.hex() + "'"
            # Only numbers and booleans appear bare (#38). The old fallback
            # was str(arg) for EVERY other type: a pathlib path, an enum
            # member or a list that held end-user text became SQL syntax
            # with no quotes ("0 OR 1=1 --"). bool is tested first because
            # it is a subclass of int.
            if isinstance(arg, bool) or (type(arg).__module__ == 'numpy'
                                          and type(arg).__name__ in ('bool', 'bool_', 'bool8')):
                return 'true' if arg else 'false'
            # numbers.Integral / numbers.Real also accept numpy and pandas
            # scalars (np.int64, np.float32). A number renders with a
            # leading space (#46): '100-?' with -1 gives '100- -1', never
            # the '--' line comment. NaN and infinity have no SQL literal.
            if isinstance(arg, Decimal):
                if not arg.is_finite():
                    raise InterfaceError("parameter %r is not a finite number" % arg)
                return ' ' + str(arg)
            if isinstance(arg, numbers.Integral):
                return ' ' + str(int(arg))
            if isinstance(arg, numbers.Real):
                f = float(arg)
                if not math.isfinite(f):
                    raise InterfaceError("parameter %r is not a finite number" % arg)
                # #662: NPS reads a bare number as a NUMERIC constant first.
                # A float with 17 digits and a large or small exponent
                # (1.2345678901234567e+38, sys.float_info.max) has more than
                # 38 digits in plain form, and NPS refused it with
                # "make_const: numeric value out of range". The quoted text
                # of the cast goes to the float8 input, which reads the
                # shortest repr back bit for bit. The same rule as JDBC
                # #268/#358: every float goes as the cast, so the type is
                # always DOUBLE PRECISION. float() of a numpy.float32 is its
                # exact double, which a REAL column stores unchanged.
                return " CAST('" + repr(f) + "' AS DOUBLE PRECISION)"
            raise InterfaceError(
                "unsupported parameter type %s: pass str, int, float, "
                "Decimal, bool, bytes, a date or time type, timedelta, "
                "Interval, PGJson, PGJsonb, PGEnum, PGTsvector or None"
                % type(arg).__name__)

        # ONE left-to-right pass with quote tracking, the same semantics as
        # the C reference (smartwire_query_params) and every clean-room port.
        # The old sequential query.replace('?', ..., 1) rescanned from the
        # start each time, so (a) a bound value containing '?' swallowed the
        # next placeholder and the next value landed INSIDE the first one's
        # quotes — corrupt SQL and a second-order injection vector — and
        # (b) a '?' inside a string literal of the SQL itself was treated as
        # a placeholder. Both proven with live probes in the review.
        # The scanner (#80) skips -- comments, /* */ comments, "..."
        # identifiers and '...' literals (with '' and "" escapes), the same
        # lexical states as the server, so a '?' or an apostrophe inside
        # any of them cannot shift a bound value out of its literal.
        out = []
        bound = 0
        prev = 0
        for pos in _placeholder_positions(query):
            out.append(query[prev:pos])
            if bound >= len(args):
                raise ProgrammingError(
                    "statement has more ? placeholders than the %d "
                    "parameters supplied" % len(args))
            out.append(render(args[bound], bound + 1))
            bound += 1
            prev = pos + 1
        out.append(query[prev:])
        if bound == 0:
            return query
        if bound != len(args):
            raise ProgrammingError(
                "got %d parameters but the statement has %d ? placeholders"
                % (len(args), bound))
        query = ''.join(out)
        # #612: refuse a text that UTF-8 cannot encode before the describe
        # below sends anything.
        _encode_sql(query)

        if statement.find('select') == 0 or statement.find('SELECT') == 0:
            # The "<query> ANALYZE" round-trip is a prepare/describe that
            # NPS < 11 refuses from a session that announces PYTHON
            # ("ANALYZE is supported only with ODBC, JDBC, OLE-DB Prepared
            # Statements"). NPS 7.2 and 11.2 accept it from a session that
            # announces ODBC, the default (live test, 2026-11-03), so that
            # session needs no version probe. A PYTHON session skips it on
            # NPS < 11: the interpolated query above is what actually
            # executes and it returns its own row description. Unknown
            # version (probe failed → 0) keeps stock behaviour.
            announced = getattr(self, "_announced_client_type",
                                handshake.ANNOUNCED_CLIENT_TYPE)
            if announced == handshake.NPSCLIENT_TYPE_ODBC:
                major = 'any'
            else:
                major = cursor._nps_major_version()
            # The describe runs on a private cursor: it must never change
            # the result sets, rows or notices of the caller's cursor (review
            # of PR #171: "SELECT ?; SELECT 2" gave the description of the
            # describe and a phantom [None] row). A statement list gets no
            # describe: NPS applies ANALYZE to the last statement only and
            # RUNS the statements before it (live, NPS 7.2 and 11.2), and
            # a last statement that is not a SELECT fails the call.
            if ((major == 'any' or major == 0 or major >= 11)
                    and not _is_statement_list(statement)):
                describe = Cursor(self)
                describe.query_timeout = getattr(cursor, "query_timeout",
                                                 None)
                self.execute(describe, statement + " ANALYZE", None)

        return query

    def execute(self, cursor, query, vals, stream_rows=0):
        """Run one SQL text on the wire. Every statement of the connection
        goes through here, so the transaction state always follows the
        server's command tags (#146, #154).

        Rule F: after the send, the stream is in step only when the 'Z' of
        this query was read. An exception before it drains to 'Z' when the
        stream position is known, or closes the connection."""
        if self._sock is None:
            raise ConnectionClosedError()
        if (self._track_session and not self._session_dirty
                and _changes_session(query)):
            # #977: a pool must not give this session to another caller.
            self._session_dirty = True
        lock = self._exec_lock()
        # One connection, one statement at a time: a second thread fails
        # at once, before it writes anything.
        if not lock.acquire(blocking=False):
            raise InterfaceError(
                "connection busy: another thread runs a statement on this "
                "connection (a connection must not be shared between "
                "threads)")
        try:
            self._end_stream(cursor)
            gen = self._execute_tracked(cursor, query, vals, stream_rows)
            try:
                next(gen)
            except StopIteration as stop:
                return stop.value
            # #408: the first batch of rows is in the cursor and the rest of
            # the answer is still on the socket. The fetches of the cursor
            # read it (_stream_more). The statement counts as running: the
            # thread guard, cancel() and close() treat it so.
            self._stream = (gen, cursor, threading.get_ident())
            return True
        finally:
            lock.release()

    # #408: the open result of the connection, or None. NPS answers one
    # statement at a time on one socket, so at most one result is open.
    _stream = None

    def _stream_step(self, discard, any_thread=False):
        """Read the next batch of the open result. With discard, drop the
        unread rows of the batch before. With any_thread, a thread other
        than the owner may read it, when the owner does not read now
        (commit() or rollback(), for example a SQLAlchemy pool reset)."""
        gen, cursor, owner = self._stream
        lock = self._exec_lock()
        if ((owner != threading.get_ident() and not any_thread)
                or not lock.acquire(blocking=False)):
            raise InterfaceError(
                "connection busy: another thread reads a result on this "
                "connection (a connection must not be shared between "
                "threads)")
        try:
            if discard:
                cursor._cached_rows.clear()
            try:
                next(gen)
            except StopIteration:
                self._stream = None
            except BaseException:
                # The generator ran its error path (rule F recovery): the
                # answer is read to 'Z' or the connection is closed.
                self._stream = None
                raise
        finally:
            lock.release()

    def _stream_more(self, cursor):
        """#408: called by a fetch with an empty buffer. Returns True when
        it read more of the open result of this cursor."""
        st = self._stream
        if st is None or st[1] is not cursor:
            return False
        self._stream_step(discard=False)
        return True

    def _end_stream(self, cursor=None, any_thread=False):
        """#408: read the open result to its end before a new statement,
        commit or rollback. The rows of `cursor` itself are discarded (it
        starts a new statement or closes). The rows of another cursor are
        kept in memory, so that code such as "for row in a: b.execute(..)"
        reads every row of a, as before #408. An error of the open result
        is raised at the next fetch of its cursor, never here, because it
        does not belong to the new statement."""
        st = self._stream
        if st is None:
            return
        own = st[1]
        discard = cursor is not None and own is cursor
        if not discard:
            self.log.info("a new statement while a result is open: the "
                          "driver reads the rest of that result into memory")
        while self._stream is not None:
            try:
                self._stream_step(discard, any_thread)
            except InterfaceError as exc:
                if "busy" in str(exc):
                    raise
                own._stream_error = exc
            except Exception as exc:
                # #495: the type only; the text can carry values.
                self.log.warning("the open result failed while the driver "
                                 "read its rest: %s", type(exc).__name__)
                if (getattr(own, "_sets_before_error", False)
                        and isinstance(exc, DatabaseError)):
                    # #661: a later statement failed after complete sets.
                    # Keep the error also for nextset() of the own cursor:
                    # before, nextset() dropped it and returned None. A new
                    # execute() clears it.
                    own._sets_before_error = False
                    own._deferred_error = exc
                    own._deferred_armed = False
                else:
                    own._stream_error = None if discard else exc

    def _abort_stream(self):
        """#408 with #188: close() with an open result. Cancel the query and
        drain to ReadyForQuery (the rule F recovery), never close the
        socket under the running query: NPS 7.2 restarts then."""
        st = self._stream
        if st is None:
            return
        self._stream = None
        try:
            st[0].throw(_StreamAbandoned(
                "the connection was closed with an unread result"))
        except (_StreamAbandoned, StopIteration):
            pass
        except Exception as exc:
            self.log.warning("close(): the open result ended with %r", exc)

    def _exec_lock(self):
        lock = self.__dict__.get("_exec_rlock")
        if lock is None:
            # #1181: make the RLock BEFORE the lock (see _cancel_cv).
            new = threading.RLock()
            with _EXEC_LOCK_INIT:
                lock = self.__dict__.setdefault("_exec_rlock", new)
        return lock

    def _execute_tracked(self, cursor, query, vals, stream_rows=0):
        """A generator (#408): it yields each time a batch of
        stream_rows rows is in the cursor, and returns the response."""
        # Review NOTE2: set when the stream recovery of THIS statement
        # sent the driver's own ROLLBACK (_rollback_interrupted_tx_control).
        self._interrupt_rolled_back = False
        self._sent = False
        self._client_refused = False
        self._at_z = True
        try:
            response = yield from self._execute_wire_gen(cursor, query, vals,
                                                         stream_rows)
        except BaseException as exc:
            pending = None
            self._drain_saw_error = False
            clean = False
            if self._sent and not self._at_z:
                pending = self._recover_stream(exc, query)
                # #1025: the drain read the rest of the answer from the
                # bytes that were already here, with no cancel and no
                # server error: the statement completed on the server, and
                # its transaction is intact.
                clean = (self._sock is not None and self._at_z
                         and not self._late_cancel_sent
                         and self.error is None
                         and not self._drain_saw_error
                         and isinstance(exc, (KeyboardInterrupt,
                                              _StreamAbandoned)))
            elif (self._sock is not None
                  and isinstance(exc, (ConnectionClosedError, OSError))):
                # EOF or a socket error outside an answer (for example the
                # server ended the session): the link is dead. Close it, so
                # that every later call raises ConnectionClosedError.
                self.log.warning("connection lost (%r): the connection is "
                                 "closed", exc)
                self._close_quietly()
            if self._sock is None:
                # Closed: the server ends the session and rolls back.
                self.in_transaction = False
                self._tx_failed = False
            elif self._client_refused:
                # The server statement succeeded: follow its tags only.
                self._track_tx()
            elif clean:
                self.log.warning("the interrupt came after the server had "
                                 "sent the complete answer: the statement "
                                 "completed, no cancel was sent, and the "
                                 "transaction stays usable")
                self._track_tx()
            elif self._sent:
                # "BEGIN; bad" ends with the BEGIN applied: follow the tags,
                # and mark an open transaction failed.
                self._track_tx()
                if self.in_transaction:
                    self._tx_failed = True
            if pending is not None and pending is not exc:
                raise pending
            raise
        if self._track_tx():
            if self.in_transaction:
                self._tx_failed = True
            raise TransactionAbortedError(
                "the server ignored the statement: the transaction is "
                "aborted because an earlier statement in it failed; call "
                "rollback()")
        self._late_cancel_error()
        # Review M2: a Ctrl-C kept back by the last probe read of the
        # answer. The statement completed, so it is raised after it.
        self._raise_read_interrupt()
        return response

    def _recover_stream(self, exc, query=None):
        """Rule F and F2 (#188): an exception came between the send and the
        'Z'. When the stream is at a message boundary (an interrupt or a
        socket timeout between messages, or a decode error of a complete
        message): (1) send the CancelRequest and wait until the server
        closes the cancel socket, (2) drain to 'Z' for at most
        DRAIN_SECONDS, (3) close only if that fails. NPS 7.2 restarts the
        whole system when a client closes its socket while a query runs.
        A position that is not known (a partial message, an I/O error)
        still closes at once."""
        self._pending_interrupt = None
        if self._sock is None:
            return None
        if self._sock_watched:
            # #1181: the garbage collector clears the weak owner of the
            # socket file before it finalizes an abandoned stream (this
            # generator). Set it again, so that the drain keeps the #1025
            # cancel rules.
            self._watch_socket_file()
        drained = False
        held = False
        why = "the stream position is unknown"
        timed_out = isinstance(exc, socket.timeout)
        if _link_lost(exc) and not timed_out:
            # #244: EOF or a socket error. The cause is the lost link, not
            # the stream position; a drain cannot read from a dead socket.
            # Review NOTE1: a local OSError (ENOSPC of an unload write)
            # is named as a local file error; the position is unknown.
            if (isinstance(exc, OSError) and not _socket_error(exc)
                    and not isinstance(exc, ConnectionClosedError)):
                why = ("a local file error stopped the statement, and the "
                       "stream position is unknown")
            else:
                why = "the connection was closed or lost"
        elif self._pos_known:
            try:
                if timed_out:
                    self._reopen_reader()
                self._cancel_or_wait_for_drain(exc)
                resend = None
                if getattr(self, "_backend_key_data", None) is not None:
                    # F2 addendum 4: a cancel can be lost (sent before the
                    # backend started the query). If 'Z' has not come at
                    # half the drain deadline, send it once more.
                    resend = threading.Timer(DRAIN_SECONDS / 2.0,
                                             self._resend_cancel, (exc,))
                    resend.daemon = True
                    resend.start()
                try:
                    drained = self._drain_to_z()
                finally:
                    if resend is not None:
                        resend.cancel()
                        resend.join()
                why = "the drain to ReadyForQuery did not finish"
            except BaseException as drain_exc:
                why = "the drain to ReadyForQuery failed (%r)" % (drain_exc,)
            ki = self._read_interrupt
            if ki is not None:
                # Review M2: a Ctrl-C that a probe read of the drain kept
                # back. The recovery raises it at its end.
                self._read_interrupt = None
                self._note_interrupt(ki, "during a socket read")
            # #1025: a drain that read 'Z' from the bytes that were already
            # here sent no cancel, and needs none. Review M1: a drain that
            # ended early (or that an interrupt broke) still holds its
            # cancel; the close below must send it first.
            held = self._take_held_cancel()
        if drained:
            self.log.warning("statement interrupted by %r; the answer was "
                             "read to its end, the connection stays usable",
                             exc)
            self._rollback_interrupted_tx_control(query)
            return self._pending_interrupt
        if held and not self._late_cancel_sent:
            # Review M1 (#1025 with #188, #816): the drain held the cancel
            # until the reader had to wait for the server, and the drain
            # ended before that. The query can still run on the server,
            # and NPS 7.2 restarts when a client closes its socket under a
            # running query. So the cancel goes out now, and the send
            # waits until the server applied it. Only then the close.
            self.log.warning("the drain ended before its held cancel went "
                             "out: the driver sends the cancel before it "
                             "closes the connection")
            self._cancel_for_drain(exc)
        self.log.warning("statement interrupted by %r and %s: the "
                         "connection is closed", exc, why)
        self._close_quietly()
        self.in_transaction = False
        self._tx_failed = False
        return self._pending_interrupt

    def _take_held_cancel(self):
        """#1025 review M1: clear the cancel that waits for the reader (the
        recovery's own, or one of the timer or cancel()). Returns True when
        one waited, so that it was never sent."""
        lock = getattr(self, "_cancel_lock", None)
        with self._cancel_cv() if lock is not None else _NO_LOCK:
            held = (self._late_inline is not None
                    or self._late_wake is not None)
            self._late_inline = None
            if self._late_wake is not None:
                # The thread of a timer or cancel() wakes, and sends only
                # when the statement still runs.
                self._release_late_cancel()
        return held

    def _resend_cancel(self, exc):
        self.log.warning("no ReadyForQuery at half the drain deadline (%s "
                         "s): the cancel is sent once more",
                         DRAIN_SECONDS / 2.0)
        lock = getattr(self, "_cancel_lock", None)
        with self._cancel_cv() if lock is not None else _NO_LOCK:
            self._release_late_cancel()   # #1025: no second send by it
        self._cancel_for_drain(exc)

    def _cancel_or_wait_for_drain(self, exc):
        """#1025: the rule F recovery. Before, the cancel went out at once.
        When the complete answer ('Z' included) is already here (Ctrl-C
        while the driver decodes the last rows), that cancel reached an
        idle session, and NPS aborted the open transaction. Now the drain
        reads the bytes that are already here first, and the reader sends
        the cancel only when it must wait for the server or a bound passes
        (_watched_recv). A socket that is not watched cancels at once."""
        if (not self._sock_watched or self._backend_key_data is None
                or getattr(self, "_cancel_lock", None) is None):
            self._cancel_for_drain(exc)
            return
        with self._cancel_cv():
            self._late_inline = exc
            self._late_bytes, self._late_read = 0, 0.0

    def _note_interrupt(self, ki, where):
        """#188: a second Ctrl-C during the recovery. A close now would
        close mid-query (NPS 7.2 restarts), so the driver notes it,
        finishes the recovery within its deadline, then raises it."""
        self.log.warning("a second interrupt (%r) %s: the driver finishes "
                         "the drain first, then raises it", ki, where)
        if self._pending_interrupt is None:
            self._pending_interrupt = ki

    def _reopen_reader(self):
        """After a socket timeout the socket file refuses every later read
        ("cannot read from timed out object"). The timeout came at a
        message boundary, so its buffer is empty: a new file on the same
        socket continues the stream."""
        if not isinstance(self._usock, socket.socket):
            return  # a test double: its reader still works
        f = _socket_file(self._usock)
        self._sock = f
        self._watch_socket_file()
        self._read, self._write, self._flush = f.read, f.write, f.flush

    def _cancel_for_drain(self, exc):
        """#188 step 1: cancel the running query before the drain. The send
        waits until the server closes the cancel socket (5 s at most), so a
        late cancel cannot hit the next statement."""
        if self._backend_key_data is None:
            self.log.warning("statement interrupted by %r: the server sent "
                             "no cancel key, so the driver drains without a "
                             "cancel", exc)
            return
        lock = getattr(self, "_cancel_lock", None)
        if lock is not None:
            with lock:
                ticket = self._cancel_ticket()
        else:
            ticket = self._cancel_ticket()
        try:
            self._send_cancel(ticket)
        except KeyboardInterrupt as ki:
            self._note_interrupt(ki, "in the cancel wait")
        except Exception as cancel_exc:
            self.log.warning("statement interrupted by %r: the cancel was "
                             "not sent (%s); the driver drains", exc,
                             cancel_exc)

    def _start_watchdog(self, seconds):
        """Rule F2: ONE absolute deadline. A socket timeout bounds only the
        wait for the next byte, so a server that trickles bytes could hold
        a read without end. At the deadline the watchdog shuts the socket
        down: the blocked read gets EOF and the caller closes."""
        sock = self._usock
        expired = threading.Event()

        def _expire():
            expired.set()
            try:
                socket.socket.shutdown(sock, socket.SHUT_RDWR)
            except Exception:
                pass
        watchdog = threading.Timer(seconds, _expire)
        watchdog.daemon = True
        watchdog.start()
        return watchdog, expired

    @staticmethod
    def _stop_watchdog(watchdog, expired):
        """Stop the watchdog and wait for it. Returns True when it fired:
        then the socket is shut down, whatever the read got."""
        watchdog.cancel()
        watchdog.join()
        return expired.is_set()

    def _rollback_interrupted_tx_control(self, query):
        """#188: the interrupt hit the driver's own BEGIN or COMMIT. When a
        transaction is still open after the drain, roll it back (bounded by
        DRAIN_SECONDS), so the transaction state is never left half done.
        If that fails, close the connection."""
        if not (isinstance(query, str)
                and query.strip().lower() in ("begin", "commit")):
            return
        self._track_tx()
        if not self.in_transaction:
            return
        sock = self._usock
        try:
            old_timeout = sock.gettimeout()
        except Exception:
            old_timeout = None
        try:
            try:
                sock.settimeout(DRAIN_SECONDS)
            except Exception:
                pass
            watchdog, expired = self._start_watchdog(DRAIN_SECONDS)
            try:
                self._send_rollback()
            finally:
                fired = self._stop_watchdog(watchdog, expired)
            if fired:
                raise OperationalError("the ROLLBACK did not finish in %s s"
                                       % DRAIN_SECONDS)
            self._interrupt_rolled_back = True
            self.log.warning("the interrupt hit %s: the open transaction "
                             "is rolled back", query.strip().upper())
        except BaseException as rb_exc:
            self.log.warning("ROLLBACK after an interrupted %s failed (%r): "
                             "the connection is closed",
                             query.strip().upper(), rb_exc)
            if self._sock is not None:
                self._close_quietly()
            self.in_transaction = False
            self._tx_failed = False
        finally:
            try:
                if self._sock is not None:
                    sock.settimeout(old_timeout)
            except Exception:
                pass

    def _drain_to_z(self):
        """Read and discard messages to 'Z'. Command tags are still
        recorded, so the transaction flags follow the server. Returns False
        for a message that has no fixed frame here (external-table
        frames) or when DRAIN_SECONDS pass."""
        deadline = _monotonic() + DRAIN_SECONDS
        sock = self._usock
        try:
            old_timeout = sock.gettimeout()
        except Exception:
            old_timeout = None
        watchdog, expired = self._start_watchdog(DRAIN_SECONDS)
        at_z = False
        try:
            while True:
                left = deadline - _monotonic()
                if left <= 0 or expired.is_set():
                    break
                try:
                    sock.settimeout(left)
                except Exception:
                    pass
                try:
                    result = self._drain_one()
                except KeyboardInterrupt as ki:
                    if not self._pos_known:
                        raise   # a partial message: the caller closes
                    self._note_interrupt(ki, "during the drain")
                    continue
                if result is None:
                    continue
                at_z = result
                break
        finally:
            fired = self._stop_watchdog(watchdog, expired)
            try:
                sock.settimeout(old_timeout)
            except Exception:
                pass
        if not at_z or fired:
            return False    # a fired watchdog shut the socket down
        self._at_z = True
        self._pos_known = True
        return True

    def _drain_one(self):
        """Read one message of the drain. Returns True at 'Z', False for a
        message without a fixed frame here, None to go on. _pos_known is
        True only between whole messages."""
        self._pos_known = True
        code = self._read(1)
        self._pos_known = False
        self._read(4)
        if code == b"x":
            # DRAIN TYPES (CATALOG-AND-LOAD.md 7.5 rule 14): the parser
            # abort of an external table has one 4-byte field. A drain that
            # stopped here closed the socket under the answer, and NPS 7.2
            # restarts (#188).
            self._read(4)
            self._pos_known = True
            return None
        if code == b"e":
            return self._drain_log_frame()
        if code == b"l":
            return self._drain_file_request()
        if code in (READY_FOR_QUERY, b"L"):
            return True
        if code in (b"0", b"A"):
            self._pos_known = True
            return None
        if code == b"Y":
            self._read(4)
            self._read(i_unpack(self._read(4))[0])
            self._pos_known = True
            return None
        if code in (COMMAND_COMPLETE, ERROR_RESPONSE, ROW_DESCRIPTION,
                    DATA_ROW, b"X", NOTICE_RESPONSE, b"I", b"P"):
            body = self._read(i_unpack(self._read(4))[0])
            if code == COMMAND_COMPLETE:
                self._record_tag(body)
            elif code == ERROR_RESPONSE:
                self._drain_saw_error = True    # #1025
            self._pos_known = True
            return None
        return False

    def _drain_log_frame(self):
        """An 'e' frame (a log file of an external table) in the drain:
        read it with its real layout and write it to nowhere. The caller
        already failed or cancelled; the log must not make the drain stop
        before 'Z'. Returns None to go on, or False for a malformed frame."""
        length = i_unpack(self._read(4))[0]
        if not 0 <= length <= _MAX_EXT_NAME:
            return False
        self._read(length)        # the log directory and its NUL (0: none)
        self._read_ext_cname()    # the file name
        self._read(4)             # the log type
        while True:
            count = i_unpack(self._read(4))[0]
            if count == 0:
                break
            if count < 0:
                return False
            self._read(count)
        self._pos_known = True
        return None

    def _drain_file_request(self):
        """An 'l' frame (the server asks for the load file) in the drain.
        Late request (7.5 rule 19): the statement is already cancelled or
        failed, so the driver answers with the error frame, never with
        data, and reads on to 'Z'. The exchange is the one of xferTable up
        to the answer. Returns None to go on, or False for a bad frame."""
        self._read(4)
        self._read_ext_cname()
        self._read(4)                         # the host version
        self._write(bytearray(i_pack(1)))     # the client version
        self._flush()
        self._read(4)                         # the format
        self._read(4)                         # the block size
        self._write(bytearray(_EXTAB_ERROR_FRAME))
        self._flush()
        self._pos_known = True
        return None

    def _track_tx(self):
        """Follow the transaction tags of the last SQL text. Returns True
        when the server ignored a statement after the last tag."""
        tag = self._last_tx_tag
        if tag == b"BEGIN":
            self.in_transaction = True
            self._tx_failed = False
        elif tag in (b"COMMIT", b"ROLLBACK"):
            self.in_transaction = False
            self._tx_failed = False
            # SQL text "INSERT a; COMMIT; INSERT b" with autocommit=False:
            # INSERT b ran after the COMMIT, outside a transaction, and the
            # server committed it. A later rollback() cannot undo it.
            if not self._autocommit and self._tags_after_tx > 0:
                msg = ("SQL text ended the transaction with %s and ran %d "
                       "more statement(s) after it in auto-commit; "
                       "rollback() cannot undo them"
                       % (tag.decode(), self._tags_after_tx))
                self.log.warning(msg)
                warn(msg, stacklevel=4)
        return self._saw_abort_state

    def _execute_wire(self, cursor, query, vals):
        """Run the SQL text and read the whole answer."""
        gen = self._execute_wire_gen(cursor, query, vals, 0)
        try:
            while True:
                next(gen)
        except StopIteration as stop:
            return stop.value

    def _timeout_source(self, cursor):
        """#448: where the query_timeout of this statement comes from. The
        session-setting source applies only while the connection still has
        the value of the session setting."""
        if getattr(cursor, "query_timeout", None) is not None:
            return "cursor.query_timeout"
        source = getattr(self, "_query_timeout_source", None)
        if source and getattr(self, "query_timeout", 0) == getattr(
                self, "_session_query_timeout", None):
            return source
        return "connection.query_timeout"

    def _execute_wire_gen(self, cursor, query, vals, stream_rows):
        """Run one SQL text. #862: when the statement fails, remove the
        unload files that this statement created by an exclusive create.
        Before, a failed unload left a 0-byte or partial file, and the
        #656 no-overwrite rule then refused every retry of the unload."""
        self._unload_created = []
        try:
            return (yield from self._execute_wire_body(cursor, query, vals,
                                                       stream_rows))
        except BaseException as exc:
            self._remove_failed_unloads(exc)
            raise
        finally:
            _forget_unloads(self._unload_created)

    def _remove_failed_unloads(self, exc):
        """#862: remove each file that this statement created exclusively,
        but only when the name still points at that file (same st_dev and
        st_ino, lstat: no link follow). Another file at the name (a swap)
        stays. The original error stays the error; a failed removal is
        logged at WARNING and added to the error text, never hidden."""
        problems = []
        for name, fh, st, dfd in self._unload_created:
            try:
                fh.close()  # Windows cannot remove an open file
            except Exception:
                pass  # the close error is already in the statement error
            # #862 review: compare and remove relative to the parent
            # directory fd that was opened at the create, so that a swapped
            # directory component cannot redirect the removal. Without
            # dir_fd support (Windows), the name is used: a limit.
            base = os.path.basename(name) if dfd is not None else name
            kw = {"dir_fd": dfd} if dfd is not None else {}
            try:
                now = os.stat(base, follow_symlinks=False, **kw)
                if (not stat.S_ISREG(now.st_mode)
                        or not _same_file(now, st)):
                    if now.st_ino == 0 or st.st_ino == 0:
                        self.log.warning("unload failed: cannot prove same "
                                         "file: inode 0 for %r; the driver "
                                         "does not remove it (#862)", name)
                        continue
                    self.log.warning("unload failed: the name %r now points "
                                     "at another file; the driver does not "
                                     "remove it (#862)", name)
                    continue
                _unload_unlink(base, **kw)
                self.log.warning("unload failed: the driver removed the "
                                 "incomplete file %r (#862)", name)
            except FileNotFoundError:
                continue
            except OSError as rm_exc:
                note = ("the driver could not remove the incomplete unload "
                        "file %r: %s (#862)" % (name, rm_exc))
                self.log.warning("%s", note)
                problems.append(note)
        _forget_unloads(self._unload_created)
        if not problems:
            return
        if len(exc.args) == 1 and isinstance(exc.args[0], str):
            exc.args = ("%s; %s" % (exc.args[0], "; ".join(problems)),)
        elif hasattr(exc, "add_note"):
            exc.add_note("; ".join(problems))

    def _execute_wire_body(self, cursor, query, vals, stream_rows):

        self.error = None
        self._extab_refused = None
        self._extab_parser_abort = False
        self._extab_file_error = None
        # #292: the connection stays open after a failed load, so a reason
        # of an earlier call must never fail this statement.
        self._extab_load_error = None
        self._extab_load_path = None
        # Stop a guard that an earlier call left; never only forget it.
        self._stop_load_guard()
        cursor.notices = []
        cursor._row_count = -1
        cursor.ps = {'row_desc': []}
        # #154: one result set per statement. connNextResultSet ends a set
        # at each command tag; _finish_result_sets makes the first current.
        cursor._cached_rows = deque()
        cursor._pending_sets = deque()
        cursor._done_sets = []
        cursor._sets_before_error = False

        # #343: the DEBUG log of the send must not show bound values (they
        # can be passwords, tokens or personal data). Prepare puts the values
        # into the SQL text, so log the SQL before Prepare and only the type
        # and length of each value.
        log_text = query
        # #448: check the timeout before anything is sent (Prepare can send
        # a describe). Before, -1 or nan cancelled every statement at once,
        # and a str killed the timer thread, so no timeout ran.
        timeout = getattr(cursor, "query_timeout", None)
        if timeout is None:
            timeout = getattr(self, "query_timeout", 0)
        _check_query_timeout(timeout, self._timeout_source(cursor))

        if vals is None:
            vals = ()
            log_params = None
        else:
            log_params = _describe_params(vals)
            query = self.Prepare(cursor, query, vals)
        lock = getattr(self, "_cancel_lock", None)
        if timeout and lock is not None:
            # s.9.6.1: never leave a timeout unenforced in silence.
            self._require_cancel_key("query_timeout")

        # #612: encode BEFORE the read below. The read takes the 4 bytes of
        # the previous answer; an encode error after it (a lone surrogate
        # such as '\udcff' from os.fsdecode) left the stream 4 bytes out of
        # step, and the next execute() waited for ever. Nothing is sent or
        # read when the text cannot be encoded.
        if isinstance(query, str):
            query = _encode_sql(query)

        if self.status == CONN_EXECUTING:
            self._read(4)
            self._check_idle_stream()
        elif self._late_cancel_sent:
            # #1025: _late_cancel_error read the length word already; a
            # late cancel answer can still come after its wait.
            self._check_idle_stream()

        buf = bytearray(b'P\xFF\xFF\xFF\xFF')

        if self.commandNumber != -1:
            self.commandNumber += 1
            buf = bytearray(b'P' + i_pack(self.commandNumber))

        if self.commandNumber > 100000:
            self.commandNumber = 1

        buf.extend(query + NULL_BYTE)
        # The command tags of this SQL text (#146, #154).
        self._last_tx_tag = None
        self._tags_after_tx = 0
        self._saw_abort_state = False
        self._tx_end_tags = {b"COMMIT": 0, b"ROLLBACK": 0}
        self._commit_ignored = []
        self._commit_ignored_pending = None
        # #972: a row read error belongs to one answer. Clear it before the
        # send, so that an error that an earlier answer left (a path that
        # did not reach the end of its answer) never drops these rows.
        self._row_read_error = None
        self._row_read_error_sets = None
        self._row_read_error_tags = 0
        self._sent = True
        self._at_z = False
        # A partial write leaves the server waiting for the rest: unknown.
        self._pos_known = False
        self._write(buf)
        self._flush()
        self._pos_known = True

        if log_params is None:
            self.log.debug("Buffer sent to nps:%s", buf)
        else:
            self.log.debug("SQL sent to nps (bound values not logged): %s; "
                           "parameters: %s", log_text, log_params)

        self.status = CONN_EXECUTING

        timer = None
        seq = None
        if lock is not None:
            with lock:
                self._statement_seq += 1
                seq = self._running = self._statement_seq
                self._running_cursor = cursor
                self._timed_out = None
                self._user_cancelled = None
                # #1025: no cancel went out for this statement yet.
                self._late_cancel_sent = False
                self._late_wake = self._late_inline = None
                self._read_interrupt = None
            if timeout:
                timer = threading.Timer(timeout, self._cancel_if_running,
                                        (seq,))
                timer.daemon = True
                timer.start()
        load_guard_fired = False
        try:
            if stream_rows and "connNextResultSet" not in self.__dict__:
                response = yield from self._answer_reader(cursor,
                                                          stream_rows)
            else:
                # A test can replace connNextResultSet on the instance.
                response = self.connNextResultSet(cursor)
        except BaseException as exc:
            load_guard_fired = self._stop_load_guard()
            if not load_guard_fired:
                if self._extab_load_error is not None:
                    self.log.warning("external table load failed (%s), and "
                                     "then the answer failed: %r",
                                     self._extab_load_error, exc)
                    self._extab_load_error = None
                # #154 with rule F: the interrupted statement gives no set
                # (no description, no partial rows); the complete sets
                # before it stay readable. #972: an interrupt during the
                # read-on after a row read error: the sets from the failed
                # statement on are dropped too, and the error is cleared.
                self._drop_sets_after_row_error(cursor)
                self._finish_result_sets(cursor, failed=True)
                raise
            server = exc
        else:
            server = self.error
        finally:
            # #292: stop the guard before the cancel bookkeeping below,
            # which waits for its cancel send.
            if self._stop_load_guard():
                load_guard_fired = True
            if lock is not None:
                if timer is not None:
                    timer.cancel()
                cv = self._cancel_cv()
                with cv:
                    self._running = None
                    self._running_cursor = None
                    # #1025: a cancel that waits for the reader is void
                    # now; its thread sees that nothing runs.
                    self._release_late_cancel()
                    # #188: a cancel() or timer send that started before
                    # this point must finish before the next statement.
                    self._wait_cancels(cv)
        # #972: a row read error of this answer. The statement that it hit
        # gives no set (no partial rows), and the driver drops the sets of
        # the statements after it too. Unlike a server error, the error
        # does NOT stop the server: those statements ran, and the error
        # text says so (_note_statements_after). The complete sets before
        # it stay readable.
        tags_after = self._row_read_error_tags
        row_error = self._drop_sets_after_row_error(cursor)
        if row_error is not None:
            if server is not None:
                # The server failed too: its error (and SQLSTATE) is the
                # result, and it fails the transaction as usual.
                self.log.warning("the server sent an error after the row "
                                 "read error (%s); the server error is "
                                 "raised", type(row_error).__name__)
        self._finish_result_sets(
            cursor, failed=server is not None or row_error is not None)
        # A timeout only when the timer fired AND the server reports the
        # cancel: during a failed cancel the flag is set, and an unrelated
        # error must stay itself (9.9.3; found by a JDBC CI run under load).
        if (seq is not None and self._timed_out == seq
                and self.error is not None
                and _is_cancel_text(self.error)
                and self._extab_load_error is None):
            server_error, self.error = self.error, None
            self._extab_refused = None
            raise QueryTimeoutError(
                "query timeout expired: the statement ran longer than %s s "
                "and was cancelled (query_timeout from %s); server: %s"
                % (timeout, self._timeout_source(cursor),
                   _server_text(server_error)))
        if load_guard_fired:
            # #292: the server did not end the failed load after two
            # cancels, and the guard shut the socket down.
            reason = self._extab_load_error or self._extab_refused
            where = self._extab_load_path
            self._extab_load_error = self._extab_load_path = None
            self._extab_refused = None
            self._close_quietly()
            raise OperationalError(
                "external table load failed: %s%s; the server did not end "
                "the failed load within %s s after %d cancel(s), so the "
                "connection is closed (%s)"
                % (reason, " (client path %r)" % where if where else "",
                   DRAIN_SECONDS, self._load_guard_sent,
                   _server_text(server)))
        if self._extab_load_error is not None:
            # #292: the 12-byte ERROR frame keeps the session: the server
            # answers 'E' "Transaction rolled back by client" and 'Z'.
            # Report the local reason with the server text, and keep the
            # connection. execute marks an open transaction failed.
            load_error, self._extab_load_error = self._extab_load_error, None
            where, self._extab_load_path = self._extab_load_path, None
            self._extab_refused = None
            server_text = _server_text(server) if server is not None \
                else "no server error"
            self.error = None
            text = ("external table load failed: %s%s; server: %s"
                    % (load_error, " (client path %r)" % where if where
                       else "", server_text))
            if isinstance(load_error, OSError):
                # #676: an OS error of the client file is a ClientFileError
                # with a sqlstate, as the unload file errors are.
                raise ClientFileError(text, load_error) from load_error
            raise ProgrammingError(text) from load_error

        if self.error is not None:
            refused, self._extab_refused = self._extab_refused, None
            file_error, self._extab_file_error = self._extab_file_error, None
            if refused is not None and file_error is not None:
                # #676: the refusal is a local file OS error (unload).
                server_text = self.error.rstrip("\x00 \n")
                self.error = None
                raise ClientFileError("%s; server: %s"
                                      % (refused, server_text), file_error)
            if refused is not None:
                # #230: the server answers a refused load file with
                # "Transaction rolled back by client". Without the client's
                # reason, the caller could not see that local_data_dir
                # caused the failure.
                raise ProgrammingError("%s (the client refused the "
                                       "external-table file: %s)"
                                       % (self.error.rstrip("\x00 \n"),
                                          refused))
            # #572: NPS 11.2 answers a cancel with "Transaction rolled back
            # by client", not "Query was cancelled." (7.2). The same text
            # ends a failed external-table load, so it means a cancel only
            # when cancel() sent one for this run.
            if (seq is not None and self._user_cancelled == seq
                    and ROLLED_BY_CLIENT in self.error):
                exc = ServerOperationalError(
                    "the statement was cancelled by cancel(); server: %s"
                    % _server_text(self.error))
                exc.sqlstate = "57014"
                exc.sqlstate_source = "cancel"
                self.error = None
                raise exc
            # #337: the class and SQLSTATE come from error-rules.json.
            raise _server_error(self.error)

        if self._extab_parser_abort:
            # #739: the server aborted the external-table load ('x') and
            # sent no error. Before, execute() returned as a success. JDBC
            # raises for the same frames. The stream is at 'Z', so the
            # connection stays usable.
            self._extab_parser_abort = False
            self._extab_refused = None
            raise OperationalError("external table: the server aborted the "
                                   "load (parser abort)")

        if self._extab_refused is not None:
            refused, self._extab_refused = self._extab_refused, None
            file_error, self._extab_file_error = self._extab_file_error, None
            if file_error is not None:
                # #676: a local file OS error; the server statement ran.
                self._client_refused = True
                raise ClientFileError(refused, file_error)
            # The server statement succeeded; only the client refused the
            # file (#37). The transaction is intact (#154).
            self._client_refused = True
            raise ProgrammingError(refused)

        if row_error is not None:
            # #972: only the client failed to read a value. The answer is
            # read to 'Z' and the server statement succeeded, so the open
            # transaction is NOT failed (owner rule): the next statement,
            # commit() and rollback() work.
            self._client_refused = True
            self._note_statements_after(row_error, tags_after)
            raise row_error

        return response

    def _end_result_set(self, cursor):
        """#154: a command tag ends the result set of one statement. Keep
        it, and start an empty set for the next statement. Before, all
        statements of a SQL text shared one set: the description of the
        last statement over the rows of all statements."""
        done = getattr(cursor, "_done_sets", None)
        if done is None:
            return
        done.append((cursor.ps, cursor._cached_rows, cursor._row_count))
        cursor.ps = {'row_desc': []}
        cursor._cached_rows = deque()
        cursor._row_count = -1

    def _finish_result_sets(self, cursor, failed):
        """#154: after ReadyForQuery, make the first result set current
        and keep the others for nextset(). Measured on NPS 7.2 and 11.2: a
        failed statement sends no command tag and ends the statement list,
        and the statements before it stay done (also committed with
        autocommit). So their sets stay readable after the error. The
        failed statement gives no set: its row description or partial rows
        must not read as a result."""
        done = getattr(cursor, "_done_sets", None)
        if done is None:
            return
        cursor._done_sets = None
        if not failed and (cursor.ps['row_desc'] or cursor._cached_rows
                           or cursor._row_count != -1):
            # Output after the last tag (for example the empty row of an
            # EmptyQueryResponse) is a set of its own.
            done.append((cursor.ps, cursor._cached_rows, cursor._row_count))
        elif failed:
            cursor.ps = {'row_desc': []}
            cursor._cached_rows = deque()
            cursor._row_count = -1
        if done:
            cursor.ps, cursor._cached_rows, cursor._row_count = done[0]
            cursor._pending_sets = deque(done[1:])
            # #661: tell the cursor that the error of this answer belongs to
            # a statement after complete sets, not to the set it reads.
            cursor._sets_before_error = bool(failed)
            # #635: the owner rule is one row count for one execute(): the
            # total of the INSERT, UPDATE and DELETE statements. Only those
            # statements have a count (-1 is none). Before, rowcount was the
            # count of the first statement, so a caller that checked it
            # after "insert ...; update ...; select ..." saw a wrong number.
            # A text with no such statement keeps -1. nextset() still gives
            # the own count of each later statement.
            counts = [d[2] for d in done if d[2] != -1]
            if counts:
                cursor._row_count = sum(counts)

    def connNextResultSet(self, cursor):
        """Read the whole answer to 'Z'."""
        gen = self._answer_reader(cursor, 0)
        try:
            while True:
                next(gen)
        except StopIteration as stop:
            return stop.value

    def _answer_reader(self, cursor, pause):
        """Read the answer to 'Z', with a time limit after a server error.
        After an 'E' frame the server must send a frame at least every
        drain_timeout seconds (an idle limit that starts again at each
        frame, 60 s by default, as in the async driver), and 'Z' within
        _DRAIN_TOTAL_FACTOR times drain_timeout in all. Else the watchdog
        shuts the socket down, the driver closes the connection, and
        raises ConnectionClosedError. Before, a server that sent 'E' and
        then nothing held the call without end."""
        self._err_watchdog = None
        try:
            return (yield from self._answer_reader_body(cursor, pause))
        except BaseException as exc:
            wd = self._err_watchdog
            self._err_watchdog = None
            if wd is not None and self._stop_watchdog(*wd):
                self._err_timeout_close(
                    "sent no message for %g s (drain_timeout)"
                    % self._drain_timeout, exc)
            raise
        finally:
            wd = self._err_watchdog
            self._err_watchdog = None
            if wd is not None:
                self._stop_watchdog(*wd)

    def _err_timeout_close(self, what, cause=None):
        """After a server error the server %s and no ReadyForQuery came:
        close the connection and raise (never a hang, never a success)."""
        self.log.warning("the server sent an error, then %s, and no "
                         "ReadyForQuery: the connection is closed", what)
        self._close_quietly()
        raise ConnectionClosedError(
            "the server sent an error, then %s, and no ReadyForQuery; the "
            "connection is closed" % what) from cause

    def _err_rearm(self):
        """A frame came after the 'E': the idle limit starts again, within
        the total cap."""
        wd, deadline = self._err_watchdog, self._err_deadline
        if self._stop_watchdog(*wd):
            self._err_watchdog = None
            self._err_timeout_close("sent no message for %g s "
                                    "(drain_timeout)" % self._drain_timeout)
        left = deadline - _monotonic()
        if left <= 0:
            self._err_watchdog = None
            self._err_timeout_close(
                "kept sending messages for more than %g s (%d times "
                "drain_timeout)" % (self._drain_timeout * _DRAIN_TOTAL_FACTOR,
                                    _DRAIN_TOTAL_FACTOR))
        self._err_watchdog = self._start_watchdog(self._drain_timeout)

    def _answer_reader_body(self, cursor, pause):
        """Read the answer to 'Z'. A generator (#408): with pause > 0 it
        yields when the current result set holds pause rows. It pauses only
        in the first result set, so that the rows of the later sets of a
        multi-statement text stay in their sets. It yields only at a message
        boundary, so the rule F recovery can drain from there."""
        fname = None
        fh = None

        while (1):
            # Rule F: _pos_known is True only at a message boundary, or
            # after the whole body of the message was read.
            self._pos_known = True
            if self._read_interrupt is not None:
                self._raise_read_interrupt()    # review M2
            response = self._read(1)
            self._pos_known = False
            if self._err_watchdog is not None:
                self._err_rearm()
            self.log.debug("Backend response: %s", response)
            if response not in _ANSWER_CODES:
                # #739: an unknown type has a body of unknown length. Before,
                # the reader skipped 4 bytes and read the body as message
                # types: rows were lost and the call read as a success.
                self._malformed_frame("unknown message type %r" % response)
            self._read(4)

            if response == COMMAND_COMPLETE:
                #  portal query command, no tuples returned
                length = i_unpack(self._read(4))[0]
                data = self._read(length)
                self._pos_known = True
                if self._row_read_error is not None:
                    self._row_read_error_tags += 1
                self.handle_COMMAND_COMPLETE(data, cursor)
                self._end_result_set(cursor)
                if self._extab_refused is None:
                    # #862 review: this statement of the SQL text ended
                    # well, so its unload file is a good result. An error
                    # of a LATER statement must not remove it. A local file
                    # error (recorded, raised at 'Z') keeps the file listed.
                    _forget_unloads(self._unload_created)
                self.log.debug("Response received from "
                               "backend: %s", str(data, self._client_encoding))
                continue
            if response == READY_FOR_QUERY or response == b"L":
                wd, self._err_watchdog = self._err_watchdog, None
                if wd is not None:
                    self._stop_watchdog(*wd)
                self._at_z = True
                self._pos_known = True
                # #1025: from here a cancel would reach an idle session.
                self._answer_at_z()
                return True
            if response == b"0":
                pass
            if response == b"A":
                pass
            if response == b"P":
                length = i_unpack(self._read(4))[0]
                data = self._read(length)
                self._pos_known = True
                self.log.debug("Response received from "
                               "backend:%s", str(data, self._client_encoding))
                continue
            if response == ERROR_RESPONSE:
                length = i_unpack(self._read(4))[0]
                data = self._read(length)
                self._pos_known = True
                self.error = str(data, self._client_encoding)
                if self._err_watchdog is None:
                    self._err_deadline = (
                        _monotonic() + self._drain_timeout
                        * _DRAIN_TOTAL_FACTOR)
                    self._err_watchdog = self._start_watchdog(
                        self._drain_timeout)
                # #495: error text can carry row and bound values (RAISE
                # EXCEPTION, conversion errors), as #343 and #392. The log
                # gets the length and the SQLSTATE; the exception the text.
                self.log.debug("Response received from backend: an error "
                               "(%d characters, sqlstate %s)",
                               len(self.error),
                               _server_error(self.error).sqlstate)
                continue
            if response == ROW_DESCRIPTION:
                length = i_unpack(self._read(4))[0]
                cursor.ps = {'row_desc': []}
                data = self._read(length)
                self._pos_known = True
                self.handle_ROW_DESCRIPTION(data, cursor)
                # We've got row_desc that allows us to identify what we're
                # going to get back from this statement.
                cursor.ps['input_funcs'] = tuple(f['func'] for
                                                 f in cursor.ps['row_desc'])
            if response == DATA_ROW:
                length = i_unpack(self._read(4))[0]
                data = self._read(length)
                self._pos_known = True
                # #972: the first row read error stays; the rows after it
                # are read and dropped.
                if self._row_read_error is None:
                    try:
                        self.handle_DATA_ROW(data, cursor)
                    except ClientReadError as exc:
                        self._note_row_read_error(cursor, exc)
                if (pause and self._row_read_error is None
                        and not cursor._done_sets
                        and len(cursor._cached_rows) >= pause):
                    yield
            if response == b"X":
                length = i_unpack(self._read(4))[0]
                self.tupdesc = DbosTupleDesc()
                data = self._read(length)
                self._pos_known = True
                self.Res_get_dbos_column_descriptions(data, self.tupdesc)
                continue
            if response == b"Y":
                if self._row_read_error is not None:
                    self._skip_dbos_tuple()
                    continue
                try:
                    self.Res_read_dbos_tuple(cursor, self.tupdesc)
                except ClientReadError as exc:
                    # Res_read_dbos_tuple reads the whole frame before it
                    # decodes a value, so the stream is at a boundary.
                    self._note_row_read_error(cursor, exc)
                    continue
                if (pause and not cursor._done_sets and self._pos_known
                        and len(cursor._cached_rows) >= pause):
                    yield
                continue
            if response == b"u":
                #  unload - initialize application protocol
                #  in ODBC, the first 10 bytes are utilized to
                #  populate clientVersion, formatType and bufSize
                #  these are not needed in go lang, hence ignoring 10 bytes
                self._read(10)
                # Next 16 bytes are Reserved Bytes for future extension
                self._read(16)
                # Get the filename (specified in dataobject)
                length = i_unpack(self._read(4))[0]
                fnameBuf = self._read(length)
                fname = str(fnameBuf, self._client_encoding)
                # Refused (#37): keep the protocol, but write the data to
                # os.devnull. execute raises the refusal after 'Z'.
                if self._ext_expected_load is not None:
                    # Review of PR #1110 (N1): a load of the driver's own
                    # file writes no client file. A server that asks for
                    # an unload in that statement gets nothing written.
                    self._ext_refuse(
                        "unload refused: the server asked to write %r during "
                        "a load from the driver's own temporary file; that "
                        "statement writes no client file" % (fname,))
                    fname = os.devnull
                else:
                    checked = self._checked_ext_path(fname)
                    fname = checked if checked is not None else os.devnull
                try:
                    is_fifo = stat.S_ISFIFO(os.stat(fname).st_mode) if os.path.exists(fname) else False
                    if is_fifo:
                        # #656 review: the stat above follows links and
                        # can race; _open_ext_write opens without create,
                        # truncate or link follow, and refuses a handle
                        # that is not a FIFO.
                        fh = self._open_ext_write(fname, "wb", fifo=True)
                    else:
                        # #656: create the file with O_EXCL, so that an
                        # existing file (or a link put in place after the
                        # check) is never truncated, unless the caller set
                        # unload_overwrite=True.
                        excl = (fname != os.devnull
                                and not self._unload_overwrite)
                        try:
                            fh = self._open_ext_write(fname, "wb+",
                                                      exclusive=excl)
                        except FileExistsError:
                            # #656 (owner decision): unload_timestamp=True
                            # writes to NAME.YYYYMMDD-HHMMSS (local time),
                            # then .2, .3, ... when that is taken too; each
                            # open is exclusive with no link follow.
                            if not (excl and self._unload_timestamp):
                                raise
                            asked = fname
                            fh, fname = _open_unique(
                                "%s.%s" % (asked, Datetime.now().strftime(
                                    "%Y%m%d-%H%M%S")),
                                lambda n: self._open_ext_write(
                                    n, "wb+", exclusive=True))
                            note = ("unload: the file %r exists; the driver "
                                    "wrote the data to %r (unload_timestamp, "
                                    "#656)" % (asked, fname))
                            self.log.warning("%s", note)
                            if cursor is not None:
                                _add_notice(cursor, note)
                    if not is_fifo and excl and fname != os.devnull \
                            and not isinstance(fh, _DiscardFile):
                        # #862: this statement created the file; remember
                        # its identity, so that a failure removes it.
                        try:
                            st = os.fstat(fh.fileno())
                            if stat.S_ISREG(st.st_mode):
                                self._unload_created.append(
                                    _created_unload(fname, fh, st))
                        except (OSError, AttributeError, ValueError):
                            pass  # devnull sink of a refused path
                    self.log.debug("Successfully opened file: %s", fname)
                    # file open successfully, send status back to datawriter
                    buf = bytearray(i_pack(0))
                    self._write(buf)
                    self._flush()
                except FileExistsError as exc:
                    # #656: the same path as #195 below: ack 0, discard the
                    # data, raise after 'Z'. The file stays as it was.
                    self._ext_refuse(
                        "unload: the file %r exists; the driver does not "
                        "overwrite it. Remove the file, or connect with "
                        "unload_overwrite=True to replace it (#656)"
                        % (fname,), exc)
                    fh = _DiscardFile()
                    self._write(bytearray(i_pack(0)))
                    self._flush()
                except Exception as exc:
                    # #195: the server waits for this status before it
                    # sends the data. Before, a failed open sent nothing (a
                    # hang) and a later 'U' used an unset file handle. Every
                    # reference port (Go, JDBC, C, .NET) knows only status
                    # 0, so do as for a refused path (#37): ack 0, send the
                    # data to nowhere, and raise after 'Z' with the file
                    # name and the OS error.
                    self.log.warning("unload: cannot open the file %r: %s",
                                     fname, exc)
                    self._ext_refuse("unload: cannot open the file %r: %s"
                                     % (fname, exc), exc)
                    fh = _DiscardFile()
                    self._write(bytearray(i_pack(0)))
                    self._flush()

            if response == b"U":  # handle unload data
                if fh is None:
                    # 'U' without an open from 'u': read the data to keep
                    # the stream in step, keep nothing, and fail at 'Z'.
                    self._ext_refuse("unload: the server sent data without "
                                     "naming a file first")
                    fh = _DiscardFile()
                self.receiveAndWriteDatatoExternal(fname, fh)
                fh = None

            if response == b"l":
                # #1025: the reader does not read while the driver sends
                # the load file, so a cancel must not wait for the reader.
                with self._cancel_cv() if getattr(
                        self, "_cancel_lock", None) is not None else _NO_LOCK:
                    self._ext_loading = True
                    self._release_late_cancel()
                try:
                    self.xferTable()
                finally:
                    self._ext_loading = False

            if response == b"x":  # handle Ext Tbl parser abort
                self._read(4)
                self._pos_known = True
                # #739: before, only a warning; execute() returned as a
                # success. execute raises after 'Z'.
                self.log.warning("external table: the server aborted the "
                                 "load (parser abort)")
                self._extab_parser_abort = True

            if response == b"e":

                length = i_unpack(self._read(4))[0]
                if not 0 <= length <= _MAX_EXT_NAME:
                    self._malformed_dbos("external table log directory length "
                                         "%d outside 0..%d" % (length, _MAX_EXT_NAME))
                # Length 0: the server names no folder (no bytes follow).
                # Length n >= 1: n - 1 characters and one NUL.
                if length == 0:
                    logDir = ""
                else:
                    logDir = str(self._read(length - 1),
                                 self._client_encoding)
                    self._read(1)   # the NUL at the end of the string
                filename = str(self._read_ext_cname(), self._client_encoding)
                logType = i_unpack(self._read(4))[0]
                if not self.getFileFromBE(logDir, filename, logType,
                                          cursor):
                    # #345: getFileFromBE recorded the reason; execute
                    # raises it after 'Z'.
                    self.log.warning("external table: a log file from the "
                                     "server was not written")
                continue

            if response == NOTICE_RESPONSE:
                length = i_unpack(self._read(4))[0]
                data = self._read(length)
                self._pos_known = True
                notice = str(data, self._client_encoding)
                if notice.startswith('NOTICE:'):
                    notice = notice[len('NOTICE:'):]
                # #495: the NUL first, then the white space; in the other
                # order the trailing newline stayed in cursor.notices.
                notice = notice.rstrip('\x00').strip()
                _add_notice(cursor, notice)
                if "commit ignored" in notice.lower():
                    # #282: NPS answers the COMMIT of a transaction that it
                    # aborted with this notice and the tag COMMIT, and rolls
                    # back. _record_tag binds it to the next tag only.
                    self._commit_ignored_pending = notice
                # #495: the notice text can carry values (RAISE NOTICE).
                self.log.debug("Response received from backend: a notice "
                               "(%d characters)", len(notice))

            if response == b"I":
                # EmptyQueryResponse: I ffffffff 00000001 00 (measured).
                # The 1-byte body is a NUL, not a notice: before, it gave a
                # false empty notice.
                length = i_unpack(self._read(4))[0]
                self._read(length)
                self._pos_known = True
                # #187: no row either. Before, an empty row [] was added,
                # and fetchone() returned [] with description None.
                self.log.debug("Response received from backend: "
                               "EmptyQueryResponse")

    def Res_get_dbos_column_descriptions(self, data, tupdesc):

        data_idx = 0
        tupdesc.version = i_unpack(data, data_idx)[0]
        tupdesc.nullsAllowed = i_unpack(data, data_idx + 4)[0]
        tupdesc.sizeWord = i_unpack(data, data_idx + 8)[0]
        tupdesc.sizeWordSize = i_unpack(data, data_idx + 12)[0]
        tupdesc.numFixedFields = i_unpack(data, data_idx + 16)[0]
        tupdesc.numVaryingFields = i_unpack(data, data_idx + 20)[0]
        tupdesc.fixedFieldsSize = i_unpack(data, data_idx + 24)[0]
        tupdesc.maxRecordSize = i_unpack(data, data_idx + 28)[0]
        tupdesc.numFields = i_unpack(data, data_idx + 32)[0]

        data_idx += 36
        # #72/#56: every count and size below comes from the server. A field
        # count the body cannot hold, or a field size outside 0..65536, is a
        # malformed descriptor (as in the other drivers).
        if tupdesc.numFields < 0 or len(data) < 36 + 36 * tupdesc.numFields:
            self._malformed_dbos("row descriptor declares %d fields in %d bytes"
                                 % (tupdesc.numFields, len(data)))
        for ix in range(tupdesc.numFields):
            tupdesc.field_type.append(i_unpack(data, data_idx)[0])
            fsize = i_unpack(data, data_idx + 4)[0]
            if fsize < 0 or fsize > 65536:
                self._malformed_dbos("field size %d out of range" % fsize)
            tupdesc.field_size.append(fsize)
            tupdesc.field_trueSize.append(i_unpack(data, data_idx + 8)[0])
            tupdesc.field_offset.append(i_unpack(data, data_idx + 12)[0])
            tupdesc.field_physField.append(i_unpack(data, data_idx + 16)[0])
            tupdesc.field_logField.append(i_unpack(data, data_idx + 20)[0])
            tupdesc.field_nullAllowed.append(i_unpack(data, data_idx + 24)[0])
            tupdesc.field_fixedSize.append(i_unpack(data, data_idx + 28)[0])
            tupdesc.field_springField.append(i_unpack(data, data_idx + 32)[0])
            data_idx += 36

        tupdesc.DateStyle = i_unpack(data, data_idx)[0]
        tupdesc.EuroDates = i_unpack(data, data_idx + 4)[0]

    def _read_ext_cname(self):
        """#123: read a NUL-terminated external-table file name. A name of
        _MAX_EXT_NAME bytes or more closes the connection, so a server cannot
        make the client buffer without bound (as #95 and #115)."""
        name = bytearray()
        while True:
            b = self._read(1)
            if b == b'\x00':
                return bytes(name)
            if len(name) >= _MAX_EXT_NAME - 1:
                self._malformed_dbos("external table file name of %d bytes "
                                     "or more" % _MAX_EXT_NAME)
            name += b

    def _malformed_frame(self, msg):
        """#739: a frame that breaks the protocol leaves the read position
        unknown. Close the connection and raise ConnectionClosedError, so
        that no later call reads another query's answer."""
        self._close_quietly()
        raise ConnectionClosedError("malformed server message: " + msg)

    def _check_idle_stream(self):
        """#739: after 'Z' the server sends nothing until the next query.
        Bytes that wait here (for example a second 'Z') would be read as
        the start of the next answer, and every later call would get the
        answer of the call before it. Look without a wait; data closes the
        connection. #1025: the one exception is the late answer of a cancel
        that went out during the last statement."""
        waiting = self._peek_within(0)
        late = 0
        while waiting[:1] == ERROR_RESPONSE and self._late_cancel_sent \
                and late < 2:
            late += 1
            text = self._read_late_cancel_frames()
            self._read(4)   # the length word of the late 'Z'
            self._late_cancel_marks_tx(text)
            waiting = self._peek_within(0)
        if waiting:
            self._malformed_frame("%r after ReadyForQuery, before the next "
                                  "query" % bytes(waiting[:1]))

    def _absorb_late_cancel(self):
        """#1025: read a late cancel answer that is already here, between
        statements (see _check_idle_stream)."""
        if (not self._late_cancel_sent or not self._sock_watched
                or self._stream is not None or self._sock is None):
            return
        if self.status == CONN_EXECUTING:
            self._read(4)       # the length word of the last 'Z'
            self.status = None
        self._check_idle_stream()

    def _peek_within(self, wait):
        """The bytes that are here (at least one), or b"" when none came in
        `wait` seconds. Reads nothing. b"" for a test double with no
        socket."""
        import select
        import ssl
        f, sock = self._sock, self._usock
        if not isinstance(f, _ExactFile) or not isinstance(sock, socket.socket):
            return b""  # a test double with no socket
        end = _monotonic() + wait
        while True:
            old = sock.gettimeout()
            try:
                sock.settimeout(0)
                try:
                    waiting = f.peek(1)
                except (BlockingIOError, ssl.SSLWantReadError):
                    waiting = b""
            finally:
                try:
                    sock.settimeout(old)
                except OSError:
                    pass
            left = end - _monotonic()
            if waiting or left <= 0:
                return waiting or b""
            select.select([sock], [], [], min(left, 0.05))

    def _read_late_cancel_frames(self):
        """#1025: read the late answer of a cancel: 'E' then 'Z' (measured
        on NPS 11.2: the server sends both when the cancel reaches a session
        that is idle in a transaction). The length word of the 'Z' stays
        unread, as after every answer. Returns the server text."""
        self._pos_known = False
        if self._read(1) != ERROR_RESPONSE:
            self._malformed_frame("late cancel answer without an error")
        self._read(4)
        body = self._read(i_unpack(self._read(4))[0])
        if self._read(1) != READY_FOR_QUERY:
            self._malformed_frame("late cancel error without ReadyForQuery")
        self._read(4)
        self._pos_known = True
        return body.decode(self._client_encoding, "replace").rstrip("\x00 \n")

    def _late_cancel_marks_tx(self, text):
        """#1025: the late cancel aborted the transaction on the server.
        Mark it failed, so that commit() raises and does not report a
        commit that the server did not do."""
        self.log.warning("a cancel request reached the server after the "
                         "statement had ended; server: %s%s", text,
                         "; the open transaction is aborted"
                         if self.in_transaction else "")
        if self.in_transaction:
            self._tx_failed = True

    def _late_cancel_error(self):
        """#1025: a cancel went out for the statement that just ended, and
        the statement ended without an error. When the cancel came too late,
        NPS aborts the open transaction and sends 'E' and 'Z' after the 'Z'
        of the answer. Read them (bounded wait), mark the transaction
        failed, and raise: the work of the transaction is lost. Returns
        when no late answer comes."""
        if not (self._late_cancel_sent and self.in_transaction
                and self._sock_watched and self.status == CONN_EXECUTING):
            return
        self._read(4)       # the length word of the 'Z' of the answer
        self.status = None  # the next execute must not read it again
        if self._peek_within(self.LATE_CANCEL_ERROR_WAIT)[:1] \
                != ERROR_RESPONSE:
            return
        text = self._read_late_cancel_frames()
        self.status = CONN_EXECUTING    # the length word of the late 'Z'
        self._late_cancel_sent = False
        self._late_cancel_marks_tx(text)
        why = ("the statement ended, but its cancel request reached the "
               "server after the end: the server aborted the open "
               "transaction; call rollback(); server: %s" % text)
        if self._timed_out is not None:
            raise QueryTimeoutError("query timeout expired: " + why)
        exc = ServerOperationalError(why)
        exc.sqlstate = "57014"
        exc.sqlstate_source = "cancel"
        raise exc

    def _malformed_dbos(self, msg):
        """#72: a malformed DBOS descriptor or row leaves the stream in an
        unknown state; close the connection and raise."""
        try:
            self.close()
        except Exception:
            pass
        raise InterfaceError("malformed server message: " + msg)

    def _decode_char(self, cursor, raw, cur_field,
                     what="a CHAR or VARCHAR value"):
        """#615: decode a CHAR or VARCHAR value with char_varchar_encoding.

        Bytes that the encoding cannot decode raise CharacterDecodeError
        (a DataError) with the column, not a raw UnicodeDecodeError. The
        answer reader reads the rest of the answer (#972), so the
        connection and the open transaction stay usable."""
        try:
            return str(raw, self._char_varchar_encoding)
        except UnicodeDecodeError as e:
            raise self._decode_error(
                cursor, cur_field, what,
                self._char_varchar_encoding, e,
                "; set char_varchar_encoding to the encoding of the "
                "database") from None

    def _json_text(self, raw):
        """#1063 (contract 9.11): the text of a JSON, JSONB or JSONPATH
        value. NPS 11.2 sends these values with no fixed encoding: LATIN9
        bytes when every character exists in LATIN9, else the UTF-8 bytes
        of the whole value. So 'auto' decodes as UTF-8 and, when the bytes
        are not valid UTF-8, as LATIN9, which never fails. Before, one
        fixed codec gave wrong text or an error for one of the two cases.
        Known limit of the server: LATIN9 bytes that are also valid UTF-8
        ('Ã©', c3 a9) read as the UTF-8 character; json_encoding='latin9'
        is for a caller who stores only LATIN9 text. Only 'utf8' can raise
        UnicodeDecodeError."""
        mode = self._json_encoding
        if mode == "latin9":
            return str(raw, "iso8859-15")
        try:
            return str(raw, "utf-8")
        except UnicodeDecodeError:
            if mode == "utf8":
                raise
            return str(raw, "iso8859-15")

    def _decode_json(self, cursor, raw, cur_field, what):
        """#1063: a JSON value of a table row; DataError 22021 only under
        json_encoding='utf8' (the decode-error rule of #972 applies)."""
        try:
            return self._json_text(raw)
        except UnicodeDecodeError as e:
            raise self._decode_error(
                cursor, cur_field, what, "utf8", e,
                "; json_encoding='utf8' is set, and 'auto' also reads "
                "LATIN9 bytes") from None

    def _json_text_in(self, data, offset, length):
        """#1063: a JSON, JSONB or JSONPATH value of a text row."""
        return self._json_text(data[offset:offset + length])

    def _decode_error(self, cursor, cur_field, what, encoding, err,
                      hint=""):
        """#972: the CharacterDecodeError of a value that does not decode.
        The text names the column and the reason, never the bytes (#495:
        values can be personal data)."""
        name = "%d" % (cur_field + 1)
        try:
            name = "%d (%s)" % (cur_field + 1, cursor.ps['row_desc']
                                [cur_field]['name'].decode('utf8',
                                                           'replace'))
        except (AttributeError, IndexError, KeyError, TypeError):
            pass  # no row description: the column number alone
        return CharacterDecodeError(
            "column %s: the bytes of %s are not valid %s (%s)%s"
            % (name, what, encoding, err.reason, hint))

    def _note_row_read_error(self, cursor, exc):
        """#972: a row value cannot be read on the client (a decode error,
        or a BC date that Python cannot hold). The row frame is read whole,
        so the stream is at a message boundary. Keep the first error and
        read on to 'Z' without the rows. Before, the error went through the
        rule F recovery: a CancelRequest, then the drain. The answer was
        often complete already, so the cancel came while the session was
        idle inside the transaction. NPS then aborted the transaction and
        sent an 'E' after the 'Z', and the next rollback() closed the
        connection. A client-side read error must not touch the server
        state: the statement ran well, and the transaction stays usable."""
        self._row_read_error = exc
        self._row_read_error_tags = 0
        done = getattr(cursor, "_done_sets", None)
        # The complete sets before this statement stay readable (#154).
        self._row_read_error_sets = len(done) if done is not None else None
        # #495: the type only; the text of a BC date carries the value.
        self.log.warning("a row value cannot be read on the client (%s); "
                         "the driver reads the rest of the answer without "
                         "its rows and raises the error at its end",
                         type(exc).__name__)

    def _drop_sets_after_row_error(self, cursor):
        """#972: clear the row read error of this answer and return it. The
        result sets from the failed statement on are dropped."""
        row_error, self._row_read_error = self._row_read_error, None
        if row_error is not None:
            keep = self._row_read_error_sets
            done = getattr(cursor, "_done_sets", None)
            if keep is not None and done is not None:
                del done[keep:]
        return row_error

    def _note_statements_after(self, exc, tags_after):
        """#972 review S1: the statements of the SQL text after the failed
        one ran on the server, but the error hides their results. Say how
        many ran and where they are, as executemany does (#671). The first
        tag after the error is the tag of the failed statement itself."""
        ran = max(tags_after - 1, 0)
        if ran == 0:
            return
        last = self._last_tx_tag
        if last in (b"COMMIT", b"ROLLBACK"):
            state = ("the SQL text ended the transaction with %s"
                     % last.decode())
        elif self.in_transaction or last == b"BEGIN":
            state = ("they are not committed: they are in the open "
                     "transaction, call commit() or rollback()")
        else:
            state = "they are committed (autocommit)"
        note = ("%d later statement(s) of the SQL text ran on the server "
                "after the failed one; %s" % (ran, state))
        if exc.args and isinstance(exc.args[0], str):
            exc.args = ("%s [%s]" % (exc.args[0], note),) + exc.args[1:]
        else:
            exc.args = exc.args + (note,)

    def _skip_dbos_tuple(self):
        """#972: read one 'Y' row frame and drop it (the reads of
        Res_read_dbos_tuple, with no decode)."""
        self._read(4)
        length = i_unpack(self._read(4))[0]
        self._read(length)
        self._pos_known = True

    def Res_read_dbos_tuple(self, cursor, tupdesc):

        numFields = tupdesc.numFields
        # Speed: ask once per row whether DEBUG is on. Before, every field
        # called log.debug (and built its value_info text) even when the
        # level was off: about 2 million calls for 150000 rows.
        dbg = self.log.isEnabledFor(logging.DEBUG)

        length = i_unpack(self._read(4))[0]
        if dbg:
            self.log.debug("Length of the message from backend:%s", length)
        length = i_unpack(self._read(4))[0]
        if dbg:
            self.log.debug("Length of the message from backend:%s", length)
        data = self._read(length)
        self._pos_known = True
        # #392: the record holds result values (personal data, secrets).
        # Log its size only.
        if dbg:
            self.log.debug("Actual message is: %d bytes", len(data))

        # Optional native decode (the smartwire-speedups package). It gives
        # a row only when it is sure that the code below gives the same
        # row; for an error, a rare type or any doubt it returns None, and
        # this method decodes the same frame. It is off when DEBUG is on
        # (the per-field log lines come from the code below) and in
        # text_values mode.
        if _native is not None and not dbg and not self._text_values:
            # The Plan holds the encodings as they were when it was built.
            # client_encoding can change on a live connection (a
            # ParameterStatus message), so the Plan carries its key and is
            # rebuilt when the key differs.
            key = (self._char_varchar_encoding, self._client_encoding,
                   self._json_encoding)
            cached = getattr(tupdesc, "_native_plan", None)
            if cached is not None and cached[0] == key:
                plan = cached[1]
            else:
                plan = _native_plan(self, tupdesc)
                try:
                    tupdesc._native_plan = (key, plan)
                except AttributeError:
                    pass
            if plan:
                try:
                    row = plan.decode(data)
                except (KeyboardInterrupt, SystemExit, GeneratorExit):
                    raise
                except BaseException as e:  # noqa: BLE001
                    # Any failure inside the extension (a Rust panic arrives
                    # as pyo3_runtime.PanicException, a BaseException; a
                    # date or Decimal construction can raise): decode this
                    # same frame in Python. One WARNING per connection.
                    row = None
                    if not getattr(self, "_native_warned", False):
                        self._native_warned = True
                        self.log.warning(
                            "smartwire_speedups failed on a row (%s: %s); "
                            "this row and any later failing row use the "
                            "pure-Python decoder", type(e).__name__, e)
                if row is not None:
                    cursor._cached_rows.append(row)
                    return

        #  if length > tupdesc.maxRecordSize:
        #  maxRecordSize = length

        #  bitmaplen denotes the number of bytes bitmap sent by
        #  backend. For e.g.: for select
        #  statement with 9 columns, we would receive 2 bytes bitmap.
        bitmaplen = numFields // 8
        if (numFields % 8) > 0:
            bitmaplen += 1

        bitmap = []
        if 2 + bitmaplen <= len(data):
            # Speed: a table of the 8 bits (lowest first) of each byte value
            # gives the list decimalToBinary(byte, 8) builds.
            for i in range(bitmaplen):
                bitmap.extend(_BYTE_BITS[data[2 + i]])
        else:
            for i in range(bitmaplen):
                # We ignore first 2 bytes as that denotes
                # length of message. Now convert hex to dec
                hex = data[2 + i:3 + i].hex()
                dec = int(hex, 16)

                # convert dec to binary
                temp = decimalToBinary(dec, 8)
                bitmap.extend(temp)

        field_lf = 0
        cur_field = 0
        row = []

        while field_lf < numFields and cur_field < numFields:

            fieldDataP = self.CTable_FieldAt(tupdesc, data, cur_field)

            #  a bitmap with value of 1 denotes null column
            if bitmap[tupdesc.field_physField[field_lf]] == 1 \
                    and tupdesc.nullsAllowed != 0:
                row.append(None)
                if dbg:
                    self.log.debug("field=%d, value= NULL", cur_field + 1)
                cur_field += 1
                field_lf += 1
                continue

            #  Fldlen is byte-length of backend-datatype
            fldlen = self.CTable_i_fieldSize(tupdesc, cur_field)
            fldtype = self.CTable_i_fieldType(tupdesc, cur_field)

            # An unknown type reads as VARCHAR. (The ODBC memory size that
            # an older copy of this code worked out here was never used.)
            if fldtype == NzTypeUnknown:
                fldtype = NzTypeVarChar

            if fldtype == NzTypeChar:
                value = self._decode_char(cursor, fieldDataP[:fldlen],
                                          cur_field)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=CHAR, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype in [NzTypeNChar, NzTypeNVarChar]:
                cursize = int.from_bytes(fieldDataP[0:2], 'little') - 2
                try:
                    value = str(fieldDataP[2:cursize + 2],
                                self._client_encoding)
                except UnicodeDecodeError as e:
                    # #972: a DataError with the column, as for CHAR and
                    # VARCHAR; before, a raw UnicodeDecodeError.
                    raise self._decode_error(
                        cursor, cur_field, "an NCHAR or NVARCHAR value",
                        self._client_encoding, e) from None
                if fldtype == NzTypeNChar:
                    # #342, #376: the server sends NCHAR(n) without the
                    # trailing blanks, but the type is fixed width. Pad to
                    # n CODE POINTS (fldlen is n characters, not bytes,
                    # measured on NPS 7.2 and 11.2), in typed mode and in
                    # text_values mode alike. The query with no table
                    # already comes padded from the server.
                    value = value.ljust(fldlen)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=%s, value_info=%s",
                                   cur_field + 1, dataType[fldtype], _value_size(value))

            elif fldtype in [NzTypeGeometry, NzTypeVarBinary]:
                # #341: binary data is bytes. The old code decoded it with
                # the CHAR/VARCHAR encoding (LATIN9), which maps 8 byte
                # values to other code points, so the bytes were lost.
                cursize = int.from_bytes(fieldDataP[0:2], 'little') - 2
                value = bytes(fieldDataP[2:cursize + 2])
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=%s, length=%d",
                                   cur_field + 1, dataType[fldtype], len(value))

            elif fldtype in [NzTypeVarChar, NzTypeVarFixedChar,
                           NzTypeJson, NzTypeJsonb, NzTypeJsonpath, NzTypeVector]:
                cursize = int.from_bytes(fieldDataP[0:2], 'little') - 2
                if fldtype in (NzTypeJson, NzTypeJsonb, NzTypeJsonpath):
                    # #1063: these types have their own decode rule, not
                    # char_varchar_encoding (see _json_text).
                    value = self._decode_json(
                        cursor, fieldDataP[2:cursize + 2], cur_field,
                        _CHAR_VALUE_NAMES[fldtype])
                else:
                    value = self._decode_char(
                        cursor, fieldDataP[2:cursize + 2], cur_field,
                        _CHAR_VALUE_NAMES.get(fldtype,
                                              "a CHAR or VARCHAR value"))
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=%s, "
                                   "value_info=%s", cur_field + 1,
                                   dataType[fldtype], _value_size(value))

            elif fldtype == NzTypeInt8:  # int64
                value = int.from_bytes(fieldDataP[:fldlen],
                                       byteorder='little', signed=True)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NzTypeInt8, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeInt:  # int32
                value = int.from_bytes(fieldDataP[:fldlen],
                                       byteorder='little', signed=True)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NzTypeInt4, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeInt2:  # int16
                value = int.from_bytes(fieldDataP[:fldlen],
                                       byteorder='little', signed=True)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NzTypeInt2, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeInt1:  # int8
                value = int.from_bytes(fieldDataP[:fldlen],
                                       byteorder='little', signed=True)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NzTypeInt1, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeDouble:
                value = struct.unpack('d', fieldDataP[:fldlen])[0]
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NzTypeDouble, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeFloat:
                value = struct.unpack('f', fieldDataP[:fldlen])[0]
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NzTypeFloat, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeDate:
                workspace = int.from_bytes(fieldDataP[:fldlen],
                                           byteorder='little', signed=True)
                # #340: 4-digit year and the BC marker; see _iso_date_text.
                if self._text_values:
                    value = _dbos_date_text(workspace)
                else:
                    # #342: a date, as the text path gives. BC raises.
                    value = _typed_date_of_days(workspace)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=DATE, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeTime:
                workspace = int.from_bytes(fieldDataP[:fldlen],
                                           byteorder='little', signed=True)
                time_value = time2struct(workspace)
                if time_value[3]:
                    time_format = "{0:02d}:{1:02d}:{2:02d}.{3:06d}"
                    value = time_format.format(time_value[0], time_value[1],
                                               time_value[2], time_value[3])
                else:
                    time_format = "{0:02d}:{1:02d}:{2:02d}"
                    value = time_format.format(time_value[0], time_value[1],
                                               time_value[2])
                if not self._text_values:
                    # #342: a time, as the text path gives.
                    value = time(*time_value[:4])
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=TIME, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeInterval:
                interval_time = int.from_bytes(fieldDataP[:fldlen - 4],
                                               byteorder='little', signed=True)
                interval_month = int.from_bytes(fieldDataP[fldlen - 4:fldlen],
                                                byteorder='little',
                                                signed=True)
                value = IntervalToText(interval_time, interval_month)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=INTERVAL, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeTimeTz:
                timetz_time = int.from_bytes(fieldDataP[:fldlen - 4],
                                             byteorder='little', signed=True)
                timetz_zone = int.from_bytes(fieldDataP[fldlen - 4:fldlen],
                                             byteorder='little', signed=True)
                value = timetz_out_timetzadt(timetz_time, timetz_zone)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=TIMETZ,"
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeTimestamp:
                if fldlen in [4, 8]:
                    workspace = int.from_bytes(fieldDataP[:fldlen], byteorder='little', signed=True)
                value = None
                if fldlen == 8 and not self._text_values:
                    value = _typed_datetime_of_micros(workspace)
                if value is not None:
                    pass
                elif fldlen == 8:
                    timestamp_value = timestamp2struct(workspace)
                elif fldlen == 4:
                    # abstime (OID 702 — OBJCREATED/OBJMODIFIED and the
                    # backup/restore/qryhist catalog timestamps): a 4-byte
                    # count of seconds since the Unix epoch (IBM/nzpy issue
                    # #61). Upstream left this branch as `pass`, so the
                    # formatter below reused the PREVIOUS field's
                    # timestamp_value (silently wrong data) or raised
                    # UnboundLocalError on first use.
                    _abs = Datetime(1970, 1, 1) + Timedelta(seconds=workspace)
                    timestamp_value = (_abs.year, _abs.month, _abs.day,
                                       _abs.hour, _abs.minute, _abs.second,
                                       _abs.microsecond)

                if value is None:
                    # #340: 4-digit year and the BC marker; see
                    # _iso_date_text.
                    value = _dbos_timestamp_text(timestamp_value)
                    if not self._text_values:
                        # #342: a datetime. BC raises DataError.
                        value = _typed_timestamp(value)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=TIMESTAMP, "
                                   "value_info=%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeNumeric:

                prec = self.CTable_i_fieldPrecision(tupdesc, cur_field)
                scale = self.CTable_i_fieldScale(tupdesc, cur_field)
                count = self.CTable_i_fieldNumericDigit32Count(tupdesc,
                                                               cur_field)

                if prec <= 9:
                    num_parts = 1
                elif prec <= 18:
                    num_parts = 2
                else:
                    num_parts = 4

                value = numeric.fast_numeric_text(fieldDataP, num_parts,
                                                  count, scale)
                dataBuffer = []

                if value is not None:
                    pass
                elif numeric.NDIGIT_INT64:
                    for i in range(num_parts):
                        dataBuffer.append(int.from_bytes(fieldDataP[:8],
                                                         byteorder='little',
                                                         signed=False))
                        fieldDataP = fieldDataP[8:]
                else:
                    for i in range(num_parts):
                        dataBuffer.append(int.from_bytes(fieldDataP[:4],
                                                         byteorder='little',
                                                         signed=False))
                        fieldDataP = fieldDataP[4:]

                if value is None:
                    buffer = numeric.PYTHON_numeric_load_var(dataBuffer,
                                                             prec, scale,
                                                             count)
                    value = numeric.get_str_from_var(buffer, buffer.rscale)
                if not self._text_values:
                    # #342: a Decimal, as the text path gives. As str,
                    # max() and sorted() compared text ('10.00' < '9.00').
                    value = Decimal(value)
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=NUMERIC, value_info="
                                   "%s", cur_field + 1, _value_size(value))

            elif fldtype == NzTypeBool:
                value = fieldDataP[:fldlen] == b'\x01'
                row.append(value)
                if dbg:
                    self.log.debug("field=%d, datatype=BOOL, value_info="
                                   "%s", cur_field + 1, _value_size(value))

            cur_field += 1
            field_lf += 1

        cursor._cached_rows.append(row)

    def CTable_FieldAt(self, tupdesc, data, cur_field):
        if tupdesc.field_fixedSize[cur_field] != 0:
            return self.CTable_i_fixedFieldPtr(data,
                                               tupdesc.field_offset[cur_field])

        return self.CTable_i_varFieldPtr(data, tupdesc.fixedFieldsSize,
                                         tupdesc.field_offset[cur_field],
                                         tupdesc.numFields)

    def CTable_i_fixedFieldPtr(self, data, offset):
        data = data[offset:]
        return data

    def CTable_i_varFieldPtr(self, data, fixedOffset, varDex, numFields=None):
        # #72: the varying index and every length word come from the server.
        # Bound the index, keep each step inside the record and require each
        # length word to be >= 2 so the walk always moves forward (as Perl
        # _dbos_field_pos does, #59). Before, a zero length word with a
        # server-chosen index of 2^31 spun the client for minutes per field.
        if varDex < 0 or (numFields is not None and varDex > numFields):
            self._malformed_dbos("varying index %d out of range" % varDex)
        p = fixedOffset
        for ctr in range(varDex):
            if p < 0 or p + 2 > len(data):
                self._malformed_dbos("varying field past the record end")
            length = int.from_bytes(data[p:p + 2], 'little')
            if length < 2:
                self._malformed_dbos("varying field length %d" % length)
            p += length if length % 2 == 0 else length + 1
        return data[p:]

    def CTable_i_fieldType(self, tupdesc, coldex):
        return (tupdesc.field_type[coldex])

    def CTable_i_fieldSize(self, tupdesc, coldex):
        return (tupdesc.field_size[coldex])

    def CTable_i_fieldPrecision(self, tupdesc, coldex):
        return (((tupdesc.field_size[coldex]) >> 8) & 0x7F)

    def CTable_i_fieldScale(self, tupdesc, coldex):
        return ((tupdesc.field_size[coldex]) & 0x00FF)

    def CTable_i_fieldNumericDigit32Count(self, tupdesc, coldex):
        sizeTNumericDigit = 4
        return int(tupdesc.field_trueSize[coldex] / sizeTNumericDigit)
        #  sizeof(TNumericDigit)

    def receiveAndWriteDatatoExternal(self, fname, fh):

        self._read(4)

        try:
            while True:

                #  Get EXTAB_SOCK Status
                try:
                    status = i_unpack(self._read(4))[0]
                except Exception as e:
                    self.log.warning("Error while retrieving status: %s", str(e))
                    break

                if status == EXTAB_SOCK_DATA:
                    # get number of bytes in block
                    numBytes = i_unpack(self._read(4))[0]
                    blockBuffer = self._read(numBytes)
                    try:
                        fh.write(blockBuffer)
                        self.log.debug("Successfully written %d bytes to file", numBytes)  # per-8MB-block — INFO was unload log spam (issues #52/#47 class)
                    except Exception as e:
                        # #345: a raw raise here left the stream before 'Z',
                        # and the driver closed the socket while the
                        # statement ran (the #188 restart risk on NPS 7.2).
                        # Cancel the statement, so that the server stops
                        # the data, read the rest of the stream to nowhere,
                        # and raise after 'Z' with the file and the error.
                        fh = self._unload_write_failed(fname, fh, e)
                    continue

                elif status == EXTAB_SOCK_DONE:
                    self.log.info("unload - done receiving data")
                    break

                elif status == EXTAB_SOCK_ERROR:

                    len_msg = h_unpack(self._read(2))[0]
                    errorMsg = str(self._read(len_msg), self._client_encoding)

                    len_obj = h_unpack(self._read(2))[0]
                    errorObject = str(self._read(len_obj), self._client_encoding)

                    self.log.warning("unload - ErrorMsg: %s", errorMsg)
                    self.log.warning("unload - ErrorObj: %s", errorObject)
                    break

                else:
                    self.log.warning("unload - unexpected status: %d", status)
                    break

        finally:
            try:
                fh.close()
                self.log.debug("Closed export file: %s", fname)
            except Exception as e:
                # #345: close() flushes the buffer, and on a full disk it
                # raises ENOSPC. The old code swallowed it, so an unload
                # that lost its data read as success. Raise after 'Z'.
                self._ext_refuse(
                    "unload: the file %r is incomplete: the close failed: "
                    "%s; the server finished the statement, but the driver "
                    "could not write all rows" % (fname, e), e)

        return

    def _unload_write_failed(self, fname, fh, exc):
        """#345: a local write error during an unload. Records the error
        for execute (raised after 'Z'), closes the file, sends one cancel,
        and returns the sink for the rest of the data."""
        self._ext_refuse(
            "unload: cannot write the file %r: %s; the driver cancelled the "
            "statement and the file is incomplete" % (fname, exc), exc)
        try:
            fh.close()
        except Exception as close_exc:
            self.log.warning("unload: close of %r after the write error "
                             "failed too: %s", fname, close_exc)
        try:
            if not self._cancel_run(None):
                self.log.warning("unload: no cancel was sent after the write "
                                 "error; the driver reads the rest of the "
                                 "data and discards it")
        except Exception as cancel_exc:
            self.log.warning("unload: the cancel after the write error was "
                             "not sent: %s; the driver reads the rest of the "
                             "data and discards it", cancel_exc)
        return _DiscardFile()

    def _ext_refuse(self, message, os_error=None):
        # Record a containment refusal (#37). It cannot be raised where it
        # happens: the external-table exchange is mid-conversation, and an
        # early raise leaves the connection out of phase. execute raises it
        # after the server sends ReadyForQuery. The first reason is kept.
        # #676: os_error is the OSError of a local file; execute raises
        # ClientFileError for it, ProgrammingError for a refusal.
        self.log.warning("%s", message)
        if self._extab_refused is None:
            self._extab_refused = message
            self._extab_file_error = (os_error if isinstance(os_error, OSError)
                                      else None)

    def _inside_root(self, resolved):
        root = _realpath(self._local_data_dir)
        return resolved == root or resolved.startswith(
            root.rstrip(os.sep) + os.sep)

    @staticmethod
    def _fd_real_path(fd):
        # The path of an OPEN descriptor, from the kernel (#98): Linux
        # /proc/self/fd/N, macOS fcntl F_GETPATH. None when the platform has
        # neither. The answer reflects the directory tree at open time, so a
        # parent directory swapped before the open shows here.
        try:
            return os.readlink("/proc/self/fd/%d" % fd)
        except OSError:
            pass
        try:
            import fcntl
        except ImportError:
            return None
        getpath = getattr(fcntl, "F_GETPATH", 50 if sys.platform == "darwin" else None)
        if getpath is None:
            return None
        try:
            raw = fcntl.fcntl(fd, getpath, bytes(1024))
        except OSError:
            return None
        return os.fsdecode(raw.split(b"\0", 1)[0])

    def _walk_open(self, root, target, flags):
        # Open target relative to a descriptor of the root, one component at
        # a time (#98): each directory with O_DIRECTORY|O_NOFOLLOW, the leaf
        # with O_NOFOLLOW. A symlink anywhere below the root, also one that a
        # co-user puts in place after the path check, fails the open.
        # Returns (fd, None) or (None, reason).
        rel = os.path.relpath(target, root)
        parts = rel.split(os.sep)
        if rel in (".", "") or parts[0] == ".." or any(
                p in ("", ".", "..") for p in parts):
            return None, "it is not below local_data_dir"
        dflags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | \
            os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)
        cur = os.open(root, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) |
                      getattr(os, "O_CLOEXEC", 0))
        try:
            for part in parts[:-1]:
                try:
                    nxt = os.open(part, dflags, dir_fd=cur)
                except OSError as e:
                    if e.errno in (errno.ELOOP, errno.ENOTDIR):
                        return None, ("the directory component %r is a "
                                      "symlink or not a directory" % part)
                    raise
                os.close(cur)
                cur = nxt
            try:
                return os.open(parts[-1], flags, 0o666, dir_fd=cur), None
            except OSError as e:
                if e.errno == errno.ELOOP:
                    return None, ("it is a symlink; local_data_dir refuses a "
                                  "symlink at the final component")
                raise
        finally:
            os.close(cur)

    def _open_contained(self, target, write, mode, exclusive=False,
                        fifo=False):
        # Open an external-table file with local_data_dir set (#37, #51, #98).
        # Where os.open takes dir_fd, every component below the canonical
        # root is opened relative to its parent descriptor without following
        # a link (#98). The opened descriptor is then checked: its kernel
        # path must be inside the root (#98); a FIFO passes; a regular file
        # must have one link, so a hard link inside the root to a file
        # outside it is refused. The open never truncates: a refused file
        # must not be emptied; a write truncates only after the checks.
        # Without dir_fd (Windows), the name is lstat'ed first and the
        # opened descriptor must match it by device and inode.
        # Returns a file object, or None after recording the refusal.
        nofollow = getattr(os, "O_NOFOLLOW", 0)
        if write:
            flags = os.O_CREAT | (os.O_RDWR if "+" in mode else os.O_WRONLY)
            if exclusive:
                flags |= os.O_EXCL  # #656: FileExistsError for a file that exists
            if fifo:
                # #656 review: a FIFO is opened, never created or emptied.
                # O_NONBLOCK: no reader gives ENXIO at once, not a hang.
                flags = os.O_WRONLY | getattr(os, "O_NONBLOCK", 0)
        else:
            flags = os.O_RDONLY
        flags |= nofollow | getattr(os, "O_CLOEXEC", 0)
        root = _realpath(self._local_data_dir)
        before = None
        walk = nofollow and os.open in os.supports_dir_fd
        if walk:
            fd, why = self._walk_open(root, target, flags)
            if fd is None:
                self._ext_refuse(
                    "external-table path refused: the server asked for %r: "
                    "%s (#98 containment check)" % (target, why))
                return None
        else:
            try:
                try:
                    before = os.lstat(target)
                except FileNotFoundError:
                    before = None
                if before is not None and stat.S_ISLNK(before.st_mode):
                    raise IsADirectoryError("link")  # handled below as a refusal
                fd = os.open(target, flags, 0o666)
            except OSError as exc:
                if isinstance(exc, FileExistsError):
                    raise
                if os.path.islink(target):
                    self._ext_refuse(
                        "external-table path refused: the server asked for %r, "
                        "which is a symlink; local_data_dir refuses a symlink at "
                        "the final component (#51 containment check)" % (target,))
                    return None
                raise
        st = os.fstat(fd)
        why = None
        real = self._fd_real_path(fd)
        if real is None and not walk:
            real = _realpath(target)
        if real is not None and not self._inside_root(real):
            why = "the opened file is %r, outside local_data_dir" % (real,)
        elif before is not None and not _same_file(st, before):
            if st.st_ino == 0 or before.st_ino == 0:
                why = "cannot prove same file: inode 0"
            else:
                why = "the file changed between the check and the open"
        elif stat.S_ISFIFO(st.st_mode):
            pass
        elif fifo:
            why = "it is no longer a FIFO (#656)"
        elif not stat.S_ISREG(st.st_mode):
            why = "it is neither a regular file nor a FIFO"
        elif st.st_nlink != 1:
            why = "it has %d hard links (a hard link may point outside " \
                  "local_data_dir)" % st.st_nlink
        if why is not None:
            os.close(fd)
            self._ext_refuse(
                "external-table path refused: the server asked for %r: %s "
                "(#51/#98 containment check)" % (target, why))
            return None
        if write and stat.S_ISREG(st.st_mode) and "a" not in mode:
            os.ftruncate(fd, 0)
        if fifo:
            os.set_blocking(fd, True)  # the writes block as before
        return os.fdopen(fd, mode)

    def _log_file(self, asked, cursor):
        """#230: open a log, bad-row or statistics file when local_data_dir
        is set. Returns (file object, path written).

        The server sends these files after it has finished the load (in
        autocommit it has committed the rows), in its own default log
        directory (/tmp) unless the SQL has a LOGDIR. A refusal raised
        after 'Z' then reported a failed load for committed rows, and a
        retry loaded them twice. So a refusal here is never an error: a
        file outside local_data_dir goes to the same file name inside it,
        and a file that the containment checks refuse there too (a
        symlink, a hard link) goes to os.devnull. Both cases log a WARNING
        and add a cursor notice. A refusal recorded before this frame (for
        example of the load file itself) still raises after 'Z'."""
        before = self._extab_refused
        note = None
        fh = None
        refused = None
        try:
            target = self._checked_ext_path(asked)
            if target is None:
                self._extab_refused = before
                root = _realpath(self._local_data_dir)
                target = self._checked_ext_path(
                    os.path.join(root, os.path.basename(asked)))
                if target is not None:
                    note = ("the server asked for the external-table log "
                            "file %r, outside local_data_dir; the driver "
                            "wrote it to %r" % (asked, target))
            if target is not None:
                # The containment checks of the open itself (#51, #98).
                try:
                    first = target
                    fh, target = _open_unique(
                        target, lambda n: self._open_contained(
                            n, True, "wb+", exclusive=True))
                    if fh is not None and target != first:
                        note = ((note + "; ") if note else "") + (
                            "the external-table log file %r exists; the "
                            "driver wrote the new log to %r (#656)"
                            % (first, target))
                except OSError as exc:
                    # For example a read-only directory. The stream must
                    # still be read to its end.
                    refused = "%s: %s" % (target, exc)
            if refused is None and before is None:
                refused = self._extab_refused
        finally:
            self._extab_refused = before
        if fh is None:
            target = os.devnull
            note = ("the external-table log file %r was not written: %s"
                    % (asked, refused or "local_data_dir refuses it"))
            fh = open(os.devnull, "wb+")
        if note is not None:
            self.log.warning("%s", note)
            if cursor is not None:
                _add_notice(cursor, note)
        return fh, target

    def _open_ext_write(self, target, mode, exclusive=False, fifo=False):
        # Open an unload or log file (#37, #51). With local_data_dir set, a
        # refused target (link, hard link, other file type) sends the data
        # to os.devnull, and execute raises the refusal after 'Z'.
        # exclusive (#656): create the file atomically (O_CREAT|O_EXCL); a
        # file or link that exists raises FileExistsError and stays as it is.
        if fifo and not self._local_data_dir:
            # #656 review: open the FIFO with no create, no truncate and no
            # link follow, then require a FIFO on the handle. A FIFO that
            # was swapped for a file in the gap is not emptied.
            # O_NONBLOCK: a FIFO with no reader gives ENXIO at once
            # instead of a hang; the writes then block as before.
            fd = _open_fifo_fd(target)
            if not stat.S_ISFIFO(os.fstat(fd).st_mode):
                os.close(fd)
                raise FileExistsError(errno.EEXIST, "not a FIFO", target)
            os.set_blocking(fd, True)
            return os.fdopen(fd, mode)
        if not self._local_data_dir or target == os.devnull:
            if exclusive and target != os.devnull:
                fd = os.open(target, os.O_CREAT | os.O_EXCL | os.O_RDWR |
                             getattr(os, "O_CLOEXEC", 0) |
                             getattr(os, "O_BINARY", 0), 0o666)
                return os.fdopen(fd, mode)
            if target != os.devnull and "+" in mode:
                # #656: unload_overwrite=True replaces a regular file or
                # writes a FIFO, nothing else (review: a device such as a
                # disk or a tty must never get the rows).
                return os.fdopen(_open_overwrite_fd(target), "wb")
            return open(target, mode)
        try:
            fh = self._open_contained(target, True, mode,
                                      exclusive=exclusive, fifo=fifo)
        except OSError as exc:
            if fifo and exc.errno == errno.ENXIO:
                raise OSError(errno.ENXIO, "the FIFO has no reader; start "
                              "the reader before the unload", target)
            raise
        return fh if fh is not None else open(os.devnull, mode)

    def _checked_ext_path(self, candidate):
        # Resolve a server-supplied external-table path; None when refused.
        # The check compares CANONICAL paths: a string-prefix test passes
        # "..", an absolute path, a symlink that points out, and a sibling
        # directory with the same prefix ("/allowedevil" vs "/allowed"). An
        # unload creates a new file, so the PARENT is resolved and the file
        # name is joined again. Ported from smartwire_async (GH #5).
        root_cfg = getattr(self, "_local_data_dir", None)
        if not root_cfg:
            return candidate
        try:
            root = _realpath(root_cfg)
        except OSError as e:
            self._ext_refuse("external-table containment: local_data_dir "
                             "%r cannot be resolved: %s" % (root_cfg, e))
            return None
        base = os.path.basename(candidate)
        if not base or base in (".", ".."):
            self._ext_refuse("external-table path refused: the server asked "
                             "for %r, whose final component is not a file "
                             "name" % (candidate,))
            return None
        # #466: a relative name resolves against local_data_dir, not the
        # process working directory. All drivers use the same rule.
        if not os.path.isabs(candidate):
            candidate = os.path.join(root, candidate)
        parent = os.path.dirname(candidate) or "."
        try:
            resolved = os.path.join(_realpath(parent), base)
        except OSError as e:
            self._ext_refuse("external-table path refused: the server asked "
                             "for %r, whose directory cannot be resolved: %s"
                             % (candidate, e))
            return None
        if resolved != root and not resolved.startswith(
                root.rstrip(os.sep) + os.sep):
            self._ext_refuse(
                "external-table path refused: the server asked for %r, which "
                "resolves to %r, outside the configured local_data_dir %r "
                "(#37 containment check)" % (candidate, resolved, root))
            return None
        return resolved

    def xferTable(self):

        self._read(4)
        clientversion = 1

        filename = str(self._read_ext_cname(), self._client_encoding)

        hostversion = i_unpack(self._read(4))[0]

        val = bytearray(i_pack(clientversion))
        self._write(val)
        self._flush()

        format = i_unpack(self._read(4))[0]
        blockSize = i_unpack(self._read(4))[0]
        self.log.info("Format=%d Block size=%d "
                      "Host version=%d ", format,
                      blockSize, hostversion)

        expected = self._ext_expected_load
        if expected is not None and not self._is_expected_load(filename):
            # CATALOG-AND-LOAD.md section 7: the load helper wrote exactly
            # one file for this statement. Any other file that the server
            # names is refused, also when local_data_dir is not set: a
            # server must not read other client files through the helper.
            self._ext_refuse(
                "external-table path refused: the load helper sent the file "
                "%r, and the server asked for %r" % (expected, filename))
            self._send_load_error()
            return

        load_from = self._checked_ext_path(filename)
        if load_from is not None and self._local_data_dir:
            # The parent check above does not follow a symlink at the final
            # component. A load only reads an existing file, so resolve the
            # full path too: a link inside the root that points out of it is
            # refused (#37).
            real = _realpath(load_from)
            if not self._inside_root(real):
                self._ext_refuse(
                    "external-table path refused: the server asked for %r, "
                    "a symlink that resolves to %r, outside the configured "
                    "local_data_dir (#37 containment check)"
                    % (filename, real))
                load_from = None
        if load_from is not None and not 1 <= blockSize <= _MAX_EXT_BLOCK:
            # #83: 0 ends the load empty, a negative value reads the whole
            # file into desynchronised frames, a huge value asks for a huge
            # buffer. Refuse with ERROR, as smartwire_async does (#71).
            self._ext_refuse(
                "external-table load refused: server block size %d is "
                "outside 1..%d" % (blockSize, _MAX_EXT_BLOCK))
            load_from = None
        preopened = None
        open_error = None
        if load_from is not None and self._local_data_dir:
            # (#51, #98) Open each component without following a link and
            # check the opened descriptor (inside the root, one link,
            # regular file or FIFO).
            try:
                preopened = self._open_contained(load_from, False, "rb")
            except OSError as e:
                # An ordinary open error goes to the #29 path below. There
                # is no second open by path: it would skip the checks (#98).
                open_error = e
            else:
                if preopened is None:
                    load_from = None
        if load_from is None:
            # Refused (#37). The version exchange is done and the server
            # waits for data blocks. Send ERROR, never DONE: DONE reads as
            # an empty file, and in autocommit the server would commit a
            # 0-row load. execute raises the refusal after ReadyForQuery.
            # The server gets the fixed 12-byte frame only (#292): the
            # detailed reason (the resolved path, the root) would let a
            # hostile server probe the client file system. The detail stays
            # in the local error (#51).
            self._send_load_error()
            return
        filename = load_from

        filehandle = None
        try:
            if open_error is not None:
                raise open_error
            filehandle = preopened if preopened is not None else open(filename, 'rb')
        except Exception as e:
            self._load_failed(e, filename, None)
            return
        self.log.info("Successfully opened External"
                      " file to read:%s", filename)
        # #292: only the file I/O is a load error. A socket error in a
        # write is a lost link: it propagates, and execute closes.
        try:
            while True:
                try:
                    data = filehandle.read(blockSize)
                except Exception as e:
                    self._load_failed(e, filename, filehandle)
                    return
                if not data:
                    break
                data_len = len(data)
                if blockSize < data_len:
                    diff = data_len - blockSize
                    val = bytearray(i_pack(EXTAB_SOCK_DATA) +
                                    i_pack(blockSize))
                    val.extend(data[:blockSize])
                    self._write(val)
                    self._flush()
                    val = bytearray(i_pack(EXTAB_SOCK_DATA) +
                                    i_pack(diff))
                    val.extend(data[blockSize:])
                    self._write(val)
                    self._flush()
                else:
                    val = bytearray(i_pack(EXTAB_SOCK_DATA) +
                                    i_pack(data_len))
                    val.extend(data)
                    self._write(val)
                    self._flush()
                self.log.debug("No. of bytes sent to BE:%s", data_len)
        finally:
            try:
                filehandle.close()
            except Exception:
                pass
        val = bytearray(i_pack(EXTAB_SOCK_DONE))
        self._write(val)
        self._flush()
        self.log.info("sent EXTAB_SOCK_DONE to reader")
        if expected is not None:
            # The load helper checks that the server read its file.
            self._ext_expected_served = True

    def _load_failed(self, e, filename, filehandle):
        """#29, #292: a client file that does not open, or a read error
        in the middle of the file. The server waits for an answer: send
        the 12-byte ERROR frame and return, so that the caller reads the
        rest of the server's answer. execute raises the file error after
        'Z' and keeps the connection."""
        self.log.error("external table load: client file '%s': %s",
                       filename, e)
        self._extab_load_error = e
        # #230: the server may name a relative file; the error names
        # the client path that the driver tried, so the caller sees
        # which directory it was relative to.
        self._extab_load_path = os.path.abspath(filename)
        if filehandle is not None:
            try:
                filehandle.close()
            except Exception:
                pass
        self._send_load_error()

    def _send_load_error(self):
        """#292: send the fixed 12-byte EXTAB_ERROR frame, then guard the
        wait for the server's answer (_start_load_guard)."""
        self._write(bytearray(_EXTAB_ERROR_FRAME))
        self._flush()
        self._start_load_guard()

    def _start_load_guard(self):
        """#292: the server may wait for more frame bytes (probes E and I
        of issue #292), and a cancel alone does not end that wait: the
        server sent 'E' but no 'Z'. So the driver sends a cancel at half of
        DRAIN_SECONDS and another at the full deadline, and only then shuts
        the socket down (#188: never close without a cancel first, NPS 7.2
        restarts). The guard acts only for the statement that started it.

        When no cancel can be sent (the server sent no cancel key, or both
        sends failed), the close at the full deadline is the last resort:
        the alternative is a read that waits for ever. The driver logs a
        WARNING that names the #188 risk.

        The 10 s deadline can also fire when the server needs longer for
        the rollback of a large failed load. The result is then an
        OperationalError and a closed connection, not a ProgrammingError."""
        # An old guard must never act on this statement.
        self._stop_load_guard()
        seq = getattr(self, "_running", None)
        sock = self._usock
        guard = {"stopped": False, "fired": threading.Event(),
                 "lock": threading.Lock(), "timers": [], "sent": 0}

        def _still_runs():
            # Without the cancel machinery (a test double) seq is None.
            lock = getattr(self, "_cancel_lock", None)
            if lock is None:
                return True
            with lock:
                return self._running == seq

        def _half():
            if self._cancel_load(seq, "half of"):
                guard["sent"] += 1

        def _full():
            if self._cancel_load(seq, "all of"):
                guard["sent"] += 1
            with guard["lock"]:
                if guard["stopped"] or not _still_runs():
                    return      # 'Z' came, or a later statement runs
                guard["fired"].set()
            if guard["sent"] == 0:
                self.log.warning(
                    "external table load: no answer from the server in %s s "
                    "and no cancel could be sent; the driver closes the "
                    "connection as the last resort (the server may still "
                    "run the statement; NPS 7.2 can restart, #188)",
                    DRAIN_SECONDS)
            else:
                self.log.warning(
                    "external table load: no answer from the server after "
                    "%d cancel(s) in %s s; the connection is closed",
                    guard["sent"], DRAIN_SECONDS)
            try:
                socket.socket.shutdown(sock, socket.SHUT_RDWR)
            except Exception:
                pass
        for delay, fn in ((DRAIN_SECONDS / 2.0, _half),
                          (DRAIN_SECONDS, _full)):
            t = threading.Timer(delay, fn)
            t.daemon = True
            guard["timers"].append(t)
        self._load_guard = guard
        for t in guard["timers"]:
            t.start()

    def _stop_load_guard(self):
        """#292: end the guard of a failed load. Returns True when it shut
        the socket down; _load_guard_sent keeps the number of cancels that
        it sent. Waits for a cancel send that already started."""
        guard, self._load_guard = self._load_guard, None
        if guard is None:
            return False
        with guard["lock"]:
            guard["stopped"] = True
        for t in guard["timers"]:
            t.cancel()
        for t in guard["timers"]:
            if t is not threading.current_thread():
                t.join()
        self._load_guard_sent = guard["sent"]
        return guard["fired"].is_set()

    _load_guard_sent = 0

    def _cancel_load(self, seq, part):
        """As _cancel_if_running, but no query-timeout flag: this cancel is
        the driver's own, and its error is the load error. Returns True
        only when a cancel was sent; every other case logs a WARNING."""
        if self._backend_key_data is None:
            self.log.warning("external table load: no answer at %s the drain "
                             "deadline, and the server sent no cancel key: "
                             "the driver cannot cancel the statement", part)
            return False
        lock = getattr(self, "_cancel_lock", None)
        if lock is None:
            self.log.warning("external table load: no answer at %s the drain "
                             "deadline, and this connection has no cancel "
                             "state: no cancel is sent", part)
            return False
        cv = self._cancel_cv()
        with cv:
            if self._running != seq:
                return False
            ticket = self._cancel_ticket()
            self._cancel_inflight += 1
        self.log.warning("external table load: no answer at %s the drain "
                         "deadline (%s s): the driver sends a cancel",
                         part, DRAIN_SECONDS)
        try:
            self._send_cancel(ticket)
            return True
        except Exception as exc:
            self.log.warning("external table load: the cancel at %s the "
                             "drain deadline was not sent: %s", part, exc)
            return False
        finally:
            self._cancel_done(cv)

    ##################################################################
    #  Function: getFileFromBE - This Routine opens a file in
    #           the temp directory
    #           using the filename specified by the BE in /tmp
    #           or c:\.
    #           The data sent by the BE are then written into
    #           this file.
    #
    #  Parameters:
    #
    #   In       logDir - directory to put the file
    #           filename - name of file to write.
    #           logType - not used at this implementation.
    #
    #   Out      boolean - success or failure.
    #
    #################################################################
    def _is_expected_load(self, filename):
        """True when the file that the server asks for is the file of
        _ext_expect(). Both sides have no Windows verbatim prefix."""
        return _realpath(filename) == self._ext_expected_load

    def _in_expected_dir(self, path):
        """True when the file `path` is directly in the work directory of
        _ext_expect(), after the directory part is resolved."""
        base = os.path.basename(path)
        if not base or base in (".", ".."):
            return False
        try:
            parent = _realpath(os.path.dirname(path) or ".")
        except OSError:
            return False
        return parent == self._ext_expected_dir

    def getFileFromBE(self, logDir, filename, logType, cursor=None):

        status = True

        # If no explicit -logDir mentioned (defaulted by backend to /tmp)
        fullpath = path.join(logDir, filename)

        if logType == 1:
            fullpath = fullpath + ".nzlog"
        elif logType == 2:
            fullpath = fullpath + ".nzbad"
        elif logType == 3:
            fullpath = fullpath + ".nzstats"
        # #345: the server sends the log files after it finished the load
        # (with autocommit, the rows are committed). The old code raised a
        # raw OSError from open() in the middle of the exchange, and the
        # driver closed the socket. A caller then saw a failed load and
        # loaded the rows twice. Now the driver reads the stream to its
        # end, and execute raises after 'Z' with a text that says what the
        # server did.
        def _failed(what, exc):
            if self._ext_expected_dir is not None:
                # CANCEL CLEANUP RULE (review of python-async #1112): during
                # a load from the driver's own temporary file (the load
                # helper, the executemany bulk path) a log file that cannot
                # be opened or written (directory gone, permission, disk
                # full) is never an error (#513). The rest of the log goes
                # to nowhere, the read goes on to 'Z', and a WARNING and a
                # cursor notice say so. The load then reports the server's
                # own result: a count from the command tag, or the server
                # error. Before, the log problem failed a good load.
                note = ("external table: the driver cannot %s the log file "
                        "%r: %s; the rest of the log is discarded"
                        % (what, fullpath, exc))
                self.log.warning("%s", note)
                if cursor is not None:
                    _add_notice(cursor, note)
                return
            self._ext_refuse(
                "external table: the driver cannot %s the log file %r: %s; "
                "the server finished the load statement%s, so do not run "
                "the load again" % (
                    what, fullpath, exc,
                    " and committed its rows (autocommit is on)"
                    if getattr(self, "autocommit", False) else
                    " (commit or roll back the open transaction)"), exc)

        expected_dir = self._ext_expected_dir
        if expected_dir is not None and not self._in_expected_dir(fullpath):
            # Review of PR #1110 (N1): during a load from the driver's own
            # temporary file, the server writes its log files only into the
            # private directory of that file (the LOGDIR of the statement).
            # Another path is refused: the stream is read to nowhere and
            # execute raises after 'Z', so the load fails and its
            # transaction rolls back.
            self._ext_refuse(
                "external table: the server asked to write the log file %r "
                "outside the work directory %r of the load; the driver "
                "refuses it" % (fullpath, expected_dir))
            fh = _DiscardFile()
            status = False
        elif self._local_data_dir:
            fh, fullpath = self._log_file(fullpath, cursor)
        else:
            try:
                # #656 (owner decision): the server names this file. Open
                # it exclusively and never follow a link. When the name
                # exists, write to a fresh name (T.nzlog.2, ...): never
                # append, replace or discard. The WARNING names the file.
                first = fullpath
                fh, fullpath = _open_unique(
                    first, lambda n: os.fdopen(
                        os.open(n, _log_open_flags(), 0o666), "wb+"))
                if fullpath != first:
                    note = ("the external-table log file %r exists; the "
                            "driver wrote the new log to %r (#656)"
                            % (first, fullpath))
                    self.log.warning("%s", note)
                    if cursor is not None:
                        _add_notice(cursor, note)
            except OSError as exc:
                _failed("open", exc)
                fh = _DiscardFile()
                status = False

        try:
            while (1):

                numBytes = i_unpack(self._read(4))[0]

                if numBytes == 0:
                    break

                dataBuffer = self._read(numBytes)

                if status:
                    try:
                        fh.write(dataBuffer)
                        self.log.info("Successfully written data "
                                      "into file: %s", fullpath)
                    except Exception as e:
                        _failed("write", e)
                        status = False

        finally:
            try:
                fh.close()
            except Exception as e:
                if status:
                    _failed("close", e)
                status = False

        return status

    def _send_message(self, code, data):
        try:
            self._write(code)
            self._write(i_pack(len(data) + 4))
            self._write(data)
            self._write(FLUSH_MSG)
        except ValueError as e:
            if str(e) == "write to closed file":
                raise ConnectionClosedError()
            else:
                raise e
        except AttributeError:
            raise ConnectionClosedError()

    def send_EXECUTE(self, cursor):
        # Byte1('E') - Identifies the message as an execute message.
        # Int32 -   Message length, including self.
        # String -  The name of the portal to execute.
        # Int32 -   Maximum number of rows to return, if portal
        #           contains a query # that returns rows.
        #           0 = no limit.
        self._write(EXECUTE_MSG)
        self._write(FLUSH_MSG)

    def handle_NO_DATA(self, msg, ps):
        pass

    def _record_tag(self, data):
        # #146, #154: the transaction tags. BEGIN WORK, COMMIT WORK and
        # ROLLBACK WORK also give BEGIN, COMMIT and ROLLBACK.
        command = data[:-1].split(b' ')[0]
        # #282: a "COMMIT ignored" notice belongs to the statement that
        # this tag ends; it counts only when that statement is a COMMIT.
        ignored = getattr(self, "_commit_ignored_pending", None)
        self._commit_ignored_pending = None
        if ignored is not None and command == b"COMMIT":
            self._commit_ignored.append(ignored)
        if command in (b"BEGIN", b"COMMIT", b"ROLLBACK"):
            self._last_tx_tag = command
            if command != b"BEGIN":
                # #243: every transaction end of the text, not only the
                # last, so that a COMMIT answered with ROLLBACK is seen.
                ends = getattr(self, "_tx_end_tags", None)
                if ends is not None:
                    ends[command] += 1
            self._tags_after_tx = 0
            self._saw_abort_state = False
        else:
            self._tags_after_tx += 1
            if data[:-1].strip() == b"*ABORT STATE*":
                self._saw_abort_state = True

    def handle_COMMAND_COMPLETE(self, data, cursor):
        values = data[:-1].split(b' ')
        command = values[0]
        self._record_tag(data)
        if cursor is not None:
            # CATALOG-AND-LOAD.md section 6: Cursor.statusmessage. The
            # load helper reads the inserted row count from this tag.
            cursor._status_message = data[:-1].decode("ascii", "replace")
        if command in self._commands_with_count:
            row_count = int(values[-1])
            if cursor._row_count == -1:
                cursor._row_count = row_count
            else:
                cursor._row_count += row_count

        if command in (b"ALTER", b"CREATE"):
            for scache in self._caches.values():
                for pcache in scache.values():
                    for ps in pcache['ps'].values():
                        self.close_prepared_statement(ps['statement_name_bin'])
                    pcache['ps'].clear()

    def handle_DATA_ROW(self, data, cursor):

        #  bitmaplen denotes the number of bytes bitmap sent by backend.
        #  For e.g.: for select
        #  statement with 9 columns, we would receive 2 bytes bitmap.
        numberofcol = len(cursor.ps['row_desc'])
        bitmaplen = numberofcol // 8
        if (numberofcol % 8) > 0:
            bitmaplen += 1

        #  convert hex to dec
        hex = data[0:bitmaplen].hex()
        dec = int(hex, 16)

        # convert dec to binary
        bitmap = decimalToBinary(dec, bitmaplen * 8)
        bitmap.reverse()

        # #739: every length comes from the server. A value length below 4
        # or past the body, a body too short for its values, or bytes after
        # the last value is a malformed row. Before, the reader returned
        # cut, shifted or missing values as a success, or a raw
        # struct.error. The connection closes: the server and the client
        # no longer agree on the row layout.
        end = len(data)
        if end < bitmaplen:
            self._malformed_frame("data row of %d bytes is shorter than its "
                                  "null bitmap (%d)" % (end, bitmaplen))
        data_idx = bitmaplen
        row = []
        for i, func in enumerate(cursor.ps['input_funcs']):
            if bitmap[i] == 0:
                row.append(None)
            else:
                if data_idx + 4 > end:
                    self._malformed_frame("data row ends before column %d"
                                          % (i + 1))
                vlen = i_unpack(data, data_idx)[0]
                if vlen < 4 or data_idx + vlen > end:
                    self._malformed_frame("column %d value length %d does "
                                          "not fit the row (%d bytes left)"
                                          % (i + 1, vlen, end - data_idx))
                data_idx += 4
                try:
                    row.append(func(data, data_idx, vlen - 4))
                except UnicodeDecodeError as e:
                    # #972: a DataError with the column (sqlstate 22021),
                    # not a raw UnicodeDecodeError. The frame is read
                    # whole, so the answer reader can read on to 'Z'.
                    hint = ""
                    if func == self._json_text_in:
                        hint = ("; json_encoding='utf8' is set, and 'auto' "
                                "also reads LATIN9 bytes")
                    raise self._decode_error(
                        cursor, i, "a text value", self._client_encoding,
                        e, hint) from None
                data_idx += vlen - 4
        if data_idx != end:
            self._malformed_frame("data row has %d bytes after its last "
                                  "column" % (end - data_idx))

        cursor._cached_rows.append(row)

    def handle_messages(self, cursor):
        code = self.error = None

        while code != READY_FOR_QUERY:
            code, data_len = ci_unpack(self._read(5))
            self.message_types[code](self._read(data_len - 4), cursor)

        if self.error is not None:
            raise self.error

    # Byte1('C') - Identifies the message as a close command.
    # Int32 - Message length, including self.
    # Byte1 - 'S' for prepared statement, 'P' for portal.
    # String - The name of the item to close.
    def close_prepared_statement(self, statement_name_bin):
        self._send_message(CLOSE, STATEMENT + statement_name_bin)
        self._write(SYNC_MSG)
        self._flush()
        self.handle_messages(self._cursor)

    def handle_PARAMETER_STATUS(self, data, ps):
        pos = data.find(NULL_BYTE)
        key, value = data[:pos], data[pos + 1:-1]
        self.parameter_statuses.append((key, value))
        if key == b"client_encoding":
            encoding = value.decode("ascii").lower()
            self._client_encoding = pg_to_py_encodings.get(encoding, encoding)

        elif key == b"integer_datetimes":
            if value == b'on':

                self.py_types[1114] = (1114, FC_BINARY, timestamp_send_integer)
                self.pg_types[1114] = (FC_BINARY, timestamp_recv_integer)

                self.py_types[1184] = (
                    1184, FC_BINARY, timestamptz_send_integer)
                self.pg_types[1184] = (FC_BINARY, timestamptz_recv_integer)

                self.py_types[Interval] = (
                    1186, FC_BINARY, interval_send_integer)
                self.py_types[Timedelta] = (
                    1186, FC_BINARY, interval_send_integer)
                self.pg_types[1186] = (FC_BINARY, interval_recv_integer)
            else:
                self.py_types[1114] = (1114, FC_BINARY, timestamp_send_float)
                self.pg_types[1114] = (FC_BINARY, timestamp_recv_float)
                self.py_types[1184] = (1184, FC_BINARY, timestamptz_send_float)
                self.pg_types[1184] = (FC_BINARY, timestamptz_recv_float)

                self.py_types[Interval] = (
                    1186, FC_BINARY, interval_send_float)
                self.py_types[Timedelta] = (
                    1186, FC_BINARY, interval_send_float)
                self.pg_types[1186] = (FC_BINARY, interval_recv_float)

        elif key == b"server_version":
            self._server_version = LooseVersion(value.decode('ascii'))
            if self._server_version < LooseVersion('8.2.0'):
                self._commands_with_count = (
                    b"INSERT", b"DELETE", b"UPDATE", b"MOVE", b"FETCH")
            elif self._server_version < LooseVersion('9.0.0'):
                self._commands_with_count = (
                    b"INSERT", b"DELETE", b"UPDATE", b"MOVE", b"FETCH",
                    b"COPY")

    def array_inspect(self, value):
        # Check if array has any values. If empty, we can just assume it's an
        # array of strings
        first_element = array_find_first_element(value)
        if first_element is None:
            oid = 25
            # Use binary ARRAY format to avoid having to properly
            # escape text in the array literals
            fc = FC_BINARY
            array_oid = pg_array_types[oid]
        else:
            # supported array output
            typ = type(first_element)

            if issubclass(typ, int):
                # special int array support -- send as smallest possible array
                # type
                typ = int
                int2_ok, int4_ok, int8_ok = True, True, True
                for v in array_flatten(value):
                    if v is None:
                        continue
                    if min_int2 < v < max_int2:
                        continue
                    int2_ok = False
                    if min_int4 < v < max_int4:
                        continue
                    int4_ok = False
                    if min_int8 < v < max_int8:
                        continue
                    int8_ok = False
                if int2_ok:
                    array_oid = 1005  # INT2[]
                    oid, fc, send_func = (21, FC_BINARY, h_pack)
                elif int4_ok:
                    array_oid = 1007  # INT4[]
                    oid, fc, send_func = (23, FC_BINARY, i_pack)
                elif int8_ok:
                    array_oid = 1016  # INT8[]
                    oid, fc, send_func = (20, FC_BINARY, q_pack)
                else:
                    raise ArrayContentNotSupportedError(
                        "numeric not supported as array contents")
            else:
                try:
                    oid, fc, send_func = self.make_params((first_element,))[0]

                    # If unknown or string, assume it's a string array
                    if oid in (705, 1043, 25):
                        oid = 25
                        # Use binary ARRAY format to avoid having to properly
                        # escape text in the array literals
                        fc = FC_BINARY
                    array_oid = pg_array_types[oid]
                except KeyError:
                    raise ArrayContentNotSupportedError(
                        "oid " + str(oid) + " not supported as array contents")
                except NotSupportedError:
                    raise ArrayContentNotSupportedError(
                        "type " + str(typ) +
                        " not supported as array contents")
        if fc == FC_BINARY:
            def send_array(arr):
                # check that all array dimensions are consistent
                array_check_dimensions(arr)

                has_null = array_has_null(arr)
                dim_lengths = array_dim_lengths(arr)
                data = bytearray(iii_pack(len(dim_lengths), has_null, oid))
                for i in dim_lengths:
                    data.extend(ii_pack(i, 1))
                for v in array_flatten(arr):
                    if v is None:
                        data += i_pack(-1)
                    elif isinstance(v, typ):
                        inner_data = send_func(v)
                        data += i_pack(len(inner_data))
                        data += inner_data
                    else:
                        raise ArrayContentNotHomogenousError(
                            "not all array elements are of type " + str(typ))
                return data
        else:
            def send_array(arr):
                array_check_dimensions(arr)
                ar = deepcopy(arr)
                for a, i, v in walk_array(ar):
                    if v is None:
                        a[i] = 'NULL'
                    elif isinstance(v, typ):
                        a[i] = send_func(v).decode('ascii')
                    else:
                        raise ArrayContentNotHomogenousError(
                            "not all array elements are of type " + str(typ))
                return str(ar).translate(arr_trans).encode('ascii')

        return (array_oid, fc, send_array)


# pg element oid -> pg array typeoid
pg_array_types = {
    16: 1000,
    25: 1009,  # TEXT[]
    701: 1022,
    1043: 1009,
}

# PostgreSQL encodings:
#   http://www.postgresql.org/docs/8.3/interactive/multibyte.html
# Python encodings:
#   http://www.python.org/doc/2.4/lib/standard-encodings.html
#
# Commented out encodings don't require a name change between PostgreSQL and
# Python.  If the py side is None, then the encoding isn't supported.
pg_to_py_encodings = {
    # Not supported:
    "mule_internal": None,
    "euc_tw": None,

    # Name fine as-is:
    # "euc_jp",
    # "euc_jis_2004",
    # "euc_kr",
    # "gb18030",
    # "gbk",
    # "johab",
    # "sjis",
    # "shift_jis_2004",
    # "uhc",
    # "utf8",

    # Different name:
    "euc_cn": "gb2312",
    "iso_8859_5": "is8859_5",
    "iso_8859_6": "is8859_6",
    "iso_8859_7": "is8859_7",
    "iso_8859_8": "is8859_8",
    "koi8": "koi8_r",
    "latin1": "iso8859-1",
    "latin2": "iso8859_2",
    "latin3": "iso8859_3",
    "latin4": "iso8859_4",
    "latin5": "iso8859_9",
    "latin6": "iso8859_10",
    "latin7": "iso8859_13",
    "latin8": "iso8859_14",
    "latin9": "iso8859_15",
    "sql_ascii": "ascii",
    "win866": "cp886",
    "win874": "cp874",
    "win1250": "cp1250",
    "win1251": "cp1251",
    "win1252": "cp1252",
    "win1253": "cp1253",
    "win1254": "cp1254",
    "win1255": "cp1255",
    "win1256": "cp1256",
    "win1257": "cp1257",
    "win1258": "cp1258",
    "unicode": "utf-8",  # Needed for Amazon Redshift
}


def walk_array(arr):
    for i, v in enumerate(arr):
        if isinstance(v, list):
            for a, i2, v2 in walk_array(v):
                yield a, i2, v2
        else:
            yield arr, i, v


def array_find_first_element(arr):
    for v in array_flatten(arr):
        if v is not None:
            return v
    return None


def array_flatten(arr):
    for v in arr:
        if isinstance(v, list):
            for v2 in array_flatten(v):
                yield v2
        else:
            yield v


def array_check_dimensions(arr):
    if len(arr) > 0:
        v0 = arr[0]
        if isinstance(v0, list):
            req_len = len(v0)
            req_inner_lengths = array_check_dimensions(v0)
            for v in arr:
                inner_lengths = array_check_dimensions(v)
                if len(v) != req_len or inner_lengths != req_inner_lengths:
                    raise ArrayDimensionsNotConsistentError(
                        "array dimensions not consistent")
            retval = [req_len]
            retval.extend(req_inner_lengths)
            return retval
        else:
            # make sure nothing else at this level is a list
            for v in arr:
                if isinstance(v, list):
                    raise ArrayDimensionsNotConsistentError(
                        "array dimensions not consistent")
    return []


def array_has_null(arr):
    for v in array_flatten(arr):
        if v is None:
            return True
    return False


def array_dim_lengths(arr):
    len_arr = len(arr)
    retval = [len_arr]
    if len_arr > 0:
        v0 = arr[0]
        if isinstance(v0, list):
            retval.extend(array_dim_lengths(v0))
    return retval


def decimalToBinary(dec, bitmaplen):
    """This function converts decimal number
    to binary and prints it"""
    bin = []
    while bitmaplen != 0:
        remainder = dec % 2
        dec = dec // 2
        bin.append(remainder)
        bitmaplen -= 1

    return bin


def date2j(y, m, d):
    m12 = int((m - 14) / 12)
    return ((1461 * (y + 4800 + m12)) // 4 + (367 * (m - 2 - 12 * m12))
            // 12 - (3 * ((y + 4900 + m12) // 100)) // 4 + d - 32075)


def _describe_params(vals):
    """#343: type and length of each bound value, never the value."""
    def one(v):
        if v is None:
            return "NULL"
        try:
            return "%s(len=%d)" % (type(v).__name__, len(v))
        except TypeError:
            return type(v).__name__
    if isinstance(vals, dict):
        return "{%s}" % ", ".join("%s: %s" % (k, one(v))
                                  for k, v in vals.items())
    try:
        return "[%s]" % ", ".join(one(v) for v in vals)
    except TypeError:
        return type(vals).__name__


def j2date(jd):
    date = []
    lval = jd + 68569
    nval = (4 * lval) // 146097
    lval -= (146097 * nval + 3) // 4
    ival = (4000 * (lval + 1)) // 1461001
    lval += 31 - (1461 * ival) // 4
    jval = (80 * lval) // 2447
    day = lval - (2447 * jval) // 80
    lval = jval // 11
    month = (jval + 2) - (12 * lval)
    year = 100 * (nval - 49) + ival + lval

    date.append(year)
    date.append(month)
    date.append(day)

    return date


def _iso_date_text(year, month, day):
    """#340: the text of a dbos DATE as the server prints it. j2date gives
    the astronomical year (0 = 1 BC, -43 = 44 BC). The old "{0:02d}" format
    gave "-43-03-15" and "01-01-01", and every parser read "01" as 2001.
    So the year has 4 digits, and a BC year keeps the server's " BC" marker:
    a BC date must never read as an AD date."""
    if year <= 0:
        return "%04d-%02d-%02d BC" % (1 - year, month, day)
    return "%04d-%02d-%02d" % (year, month, day)


_BYTE_BITS = [[(b >> n) & 1 for n in range(8)] for b in range(256)]


# Optional native row decoder (the separate smartwire-speedups package, see
# speedups/README.md). The pure-Python decoder stays the default and the
# fallback: with no extension installed, or with SMARTWIRE_NO_NATIVE=1, this
# module works as before. The extension returns a row only when it is sure
# that Res_read_dbos_tuple gives the same row, and it returns None for every
# error and every rare type, so errors always come from the Python code.
_native = None
_NATIVE_ABI = 1


def _load_native():
    if os.environ.get("SMARTWIRE_NO_NATIVE", "").strip().lower() \
            not in ("", "0", "false", "no"):
        return None
    try:
        import smartwire_speedups
    except ImportError as e:
        # Not installed is normal. An extension that is installed but does
        # not load (wrong platform, wrong library) is worth one warning.
        if getattr(e, "name", None) != "smartwire_speedups":
            logging.getLogger("smartwire").warning(
                "smartwire_speedups is installed but does not load (%s); "
                "the pure-Python decoder is used", e)
        return None
    if getattr(smartwire_speedups, "ABI", None) != _NATIVE_ABI:
        logging.getLogger("smartwire").warning(
            "smartwire_speedups has ABI %r, this driver needs %r; the "
            "pure-Python decoder is used",
            getattr(smartwire_speedups, "ABI", None), _NATIVE_ABI)
        return None
    return smartwire_speedups


_native = _load_native()


def native_decoder_active():
    """True when rows are decoded by the optional native extension."""
    return _native is not None


# The kind codes of speedups/src/lib.rs. Types that are not in the table
# (INTERVAL, TIMETZ, MONEY and so on) make the whole row take the Python path.
_NATIVE_KIND = {
    NzTypeChar: 1, NzTypeNChar: 2, NzTypeNVarChar: 3,
    NzTypeGeometry: 4, NzTypeVarBinary: 4,
    NzTypeVarChar: 5, NzTypeUnknown: 5, NzTypeVarFixedChar: 5,
    NzTypeVector: 5,
    NzTypeJson: 6, NzTypeJsonb: 6, NzTypeJsonpath: 6,
    NzTypeInt8: 7, NzTypeInt: 8, NzTypeInt2: 9, NzTypeInt1: 10,
    NzTypeDouble: 11, NzTypeFloat: 12, NzTypeDate: 13, NzTypeTime: 14,
    NzTypeTimestamp: 15, NzTypeNumeric: 16, NzTypeBool: 17,
}


def _native_text_mode(name):
    """1 = LATIN9, 2 = UTF-8, 0 = a codec that the extension does not know."""
    try:
        codec = codecs.lookup(name).name
    except (LookupError, TypeError):
        return 0
    return {"iso8859-15": 1, "utf-8": 2}.get(codec, 0)


def _native_plan(conn, tupdesc):
    """The native Plan of one row description, or False when the native
    decoder cannot serve it (the Python decoder then runs, as before)."""
    try:
        cols = []
        for i in range(tupdesc.numFields):
            cols.append((
                _NATIVE_KIND.get(conn.CTable_i_fieldType(tupdesc, i), 0),
                conn.CTable_i_fieldSize(tupdesc, i),
                tupdesc.field_offset[i],
                tupdesc.field_fixedSize[i] != 0,
                tupdesc.field_physField[i],
                conn.CTable_i_fieldPrecision(tupdesc, i),
                conn.CTable_i_fieldScale(tupdesc, i),
                conn.CTable_i_fieldNumericDigit32Count(tupdesc, i)))
        json_mode = {"auto": 0, "latin9": 1, "utf8": 2}[conn._json_encoding]
        return _native.Plan(
            cols, tupdesc.fixedFieldsSize, tupdesc.nullsAllowed != 0,
            _native_text_mode(conn._char_varchar_encoding),
            _native_text_mode(conn._client_encoding), json_mode,
            bytes(range(256)).decode("iso8859-15"),
            Decimal, date, Datetime, time)
    except Exception:  # noqa: BLE001 - any doubt means: no native plan
        return False

# Speed: typed DATE and TIMESTAMP values repeat a lot. The date of one day
# number is immutable, so keep it. The cache stops growing at a fixed size.
_DAY_CACHE = {}
_DAY_CACHE_MAX = 65536


def _typed_date_of_days(days_since_2000):
    """The datetime.date of a dbos DATE for typed mode, equal to
    _typed_date(_dbos_date_text(n)). A BC or a year past 9999 takes the text
    path, so its error stays the same."""
    d = _DAY_CACHE.get(days_since_2000)
    if d is None:
        y, m, dd = j2date(days_since_2000 + date2j(2000, 1, 1))
        if 1 <= y <= 9999:
            d = date(y, m, dd)
            if len(_DAY_CACHE) < _DAY_CACHE_MAX:
                _DAY_CACHE[days_since_2000] = d
        else:
            return _typed_date(_dbos_date_text(days_since_2000))
    return d


def _typed_datetime_of_micros(workspace):
    """The datetime of a dbos 8-byte TIMESTAMP for typed mode, equal to
    _typed_timestamp(_dbos_timestamp_text(timestamp2struct(n))). Returns
    None when the text path must decide (BC, before 4713 BC, past 9999)."""
    days, tod = divmod(workspace, 86400000000)
    ymd = _TS_DAY_CACHE.get(days)
    if ymd is None:
        if days < -date2j(2000, 1, 1):
            return None
        ymd = tuple(j2date(days + date2j(2000, 1, 1)))
        if len(_TS_DAY_CACHE) < _DAY_CACHE_MAX:
            _TS_DAY_CACHE[days] = ymd
    if not 1 <= ymd[0] <= 9999:
        return None
    secs, frac = divmod(tod, 1000000)
    mins, sec = divmod(secs, 60)
    hour, minute = divmod(mins, 60)
    return Datetime(ymd[0], ymd[1], ymd[2], hour, minute, sec, frac)


_TS_DAY_CACHE = {}


def _dbos_date_text(days_since_2000):
    return _iso_date_text(*j2date(days_since_2000 + date2j(2000, 1, 1)))


def _dbos_timestamp_text(ts):
    """#340: ts is the timestamp2struct tuple (astronomical year)."""
    if not ts:
        # timestamp2struct gives False before Julian day 0. Never index it.
        raise DateValueError("TIMESTAMP value is before 4713 BC and cannot be "
                             "decoded")
    text = _iso_date_text(ts[0], ts[1], ts[2])
    bc = text.endswith(" BC")
    if bc:
        text = text[:-3]
    text += " %02d:%02d:%02d.%06d" % (ts[3], ts[4], ts[5], ts[6])
    return text + " BC" if bc else text


def _typed_date(text):
    """#342: the date of an ISO date text from _iso_date_text. Python date
    cannot hold a BC date: raise DataError, never return the AD date."""
    if text.endswith(" BC"):
        raise DateValueError("DATE value %r is BC; Python datetime.date cannot "
                             "hold a BC date. Select it with to_char(col, "
                             "'YYYY-MM-DD BC'), or connect with text_values=True"
                             % text)
    return date(int(text[:4]), int(text[5:7]), int(text[8:10]))


# #676: the time part is optional. NPS sends a TIMESTAMP at midnight with
# no FROM clause as a date text ('0001-01-01 BC', measured on 7.2 and
# 11.2). Before, that text did not match, and a BC value came back as a str
# instead of DataError.
_TS_TEXT_RE = re.compile(
    r"^(\d{4,})-(\d\d)-(\d\d)(?: (\d\d):(\d\d)(?::(\d\d)(?:\.(\d{1,6}))?)?)?"
    r"( BC)?$")


def _typed_timestamp(text):
    """#342: the datetime of a TIMESTAMP text of either path. The server
    text can omit the seconds ('0044-03-15 10:00 BC', live). BC raises
    DataError. A text of another form stays text, as _date_text_in does."""
    m = _TS_TEXT_RE.match(text.strip())
    if m is None:
        return text
    if m.group(8):
        raise DateValueError("TIMESTAMP value %r is BC; Python datetime cannot "
                             "hold a BC date. Select it with to_char, or connect "
                             "with text_values=True" % text)
    frac = (m.group(7) or "").ljust(6, "0")
    return Datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)),
                    int(m.group(4) or 0), int(m.group(5) or 0),
                    int(m.group(6) or 0),
                    int(frac or 0))


def _date_text_in(d):
    """#340: the text-path DATE parser. Python date cannot hold a BC date,
    and the old code dropped the " BC" suffix in silence: 44 BC came back
    as date(44, 3, 15). Raise DataError for a BC value; never return the
    AD date. Text that is not a date stays the text, as before."""
    if d.rstrip().upper().endswith(" BC"):
        raise DateValueError("DATE value %r is BC; Python datetime.date cannot "
                             "hold a BC date. Select it with to_char(col, "
                             "'YYYY-MM-DD BC') to read it as text" % d)
    try:
        return date(int(d[:4]), int(d[5:7]), int(d[8:10]))
    except ValueError:
        return d


def time2struct(time):
    time_value = []
    us = time % 1000000
    time = int(time / 1000000) # NZ microsecs
    second = time % 60
    time = int(time / 60)
    minute = time % 60
    hour = int(time / 60)

    time_value.append(hour)
    time_value.append(minute)
    time_value.append(second)
    time_value.append(us)

    return time_value


def _trunc_divmod(n, d):
    # A division that truncates toward zero, as the server does. Python's
    # // and % floor, so -3 months gave year 0, month 9 (#489).
    q = abs(n) // d
    if n < 0:
        q = -q
    return q, n - q * d


def _unit(value, name, plural, before):
    # The server writes "+" before a positive field that follows a negative
    # one ("-1 mon +1 day"), as in the PostgreSQL "postgres" interval style.
    text = "%s%d %s" % ("+" if before and value > 0 else "", value, name)
    return text if value in (1, -1) else text + plural


def _encode_sql(query):
    """#612: the UTF-8 bytes of a SQL text, or InterfaceError before any I/O.

    A lone surrogate ('\\udcff', from os.fsdecode or surrogateescape) has no
    UTF-8 form. The caller must call this before it reads or sends.
    #671: the text says "this statement", not "nothing": in executemany()
    the sets before this one were sent."""
    try:
        return query.encode('utf8')
    except UnicodeEncodeError as e:
        raise InterfaceError(
            "the SQL text or a parameter has a character that UTF-8 cannot "
            "encode (%r at position %d); this statement was not sent"
            % (e.object[e.start:e.end], e.start)) from None


# #613: the length of one numpy time unit in attoseconds (exact integers).
_NUMPY_UNIT_AS = {
    'as': 1, 'fs': 10 ** 3, 'ps': 10 ** 6, 'ns': 10 ** 9, 'us': 10 ** 12,
    'ms': 10 ** 15, 's': 10 ** 18, 'm': 60 * 10 ** 18, 'h': 3600 * 10 ** 18,
    'D': 86400 * 10 ** 18, 'W': 7 * 86400 * 10 ** 18,
}


def _numpy_time_literal(arg, pos):
    """#613: the SQL literal of a numpy.timedelta64 or numpy.datetime64.

    NaT gives NULL, as pandas.NaT does (#406). A timedelta64 gives an
    INTERVAL literal, a datetime64 a quoted date or timestamp. A value
    below microseconds, or a timedelta64 in months or years (no fixed
    length), raises InterfaceError: the driver never drops data in silence.
    """
    import numpy  # the caller passed a numpy value, so numpy is present
    if numpy.isnat(arg):
        return 'NULL'
    is_delta = type(arg).__name__ == 'timedelta64'
    unit, step = numpy.datetime_data(arg.dtype)
    if not is_delta and unit in ('Y', 'M'):
        # A calendar unit of a date converts exactly to days.
        arg = arg.astype('datetime64[D]')
        unit, step = 'D', 1
    if unit not in _NUMPY_UNIT_AS:
        raise InterfaceError(
            "parameter %d (%r) is in the unit '%s', which has no fixed "
            "length; convert it to days or a smaller unit" % (pos, arg, unit))
    micros, rest = divmod(int(arg.astype('int64')) * step
                          * _NUMPY_UNIT_AS[unit], 10 ** 12)
    if rest:
        raise InterfaceError(
            "parameter %d (%r) has a part below one microsecond, which NPS "
            "does not keep" % (pos, arg))
    if is_delta:
        return _interval_literal(None, 0, micros)
    try:
        value = Datetime(1970, 1, 1) + Timedelta(microseconds=micros)
    except OverflowError:
        raise InterfaceError(
            "parameter %d (%r) is outside the Python datetime range"
            % (pos, arg)) from None
    if unit in ('D', 'W'):
        return "'" + str(value.date()) + "'"
    return "'" + str(value) + "'"


def _interval_literal(months, days, microseconds):
    """#492: an INTERVAL literal for a bound timedelta or Interval.

    The time part goes into days first: live on NPS 7.2 and 11.2 the
    server refuses a large hour field ('2562047788:00:54'). Each part
    keeps its sign, with a division that truncates toward zero, so the
    server adds the parts back to the same total.
    """
    extra, rest = _trunc_divmod(microseconds, 86400000000)
    days += extra
    secs, frac = divmod(abs(rest), 1000000)
    text = "%s%02d:%02d:%02d" % ("-" if rest < 0 else "", secs // 3600,
                                 secs // 60 % 60, secs % 60)
    if frac:
        text += ".%06d" % frac
    head = "%d days " % days
    if months is not None:
        head = "%d mons " % months + head
    return "interval '" + head + text + "'"


def IntervalToText(interval_time, interval_month):
    """Return the server text of an INTERVAL (microseconds, months).

    The result is the same text as iv::varchar on NPS 7.2 and 11.2, so the
    table path and the path with no FROM agree (#489). Each part keeps its
    own sign: the server truncates toward zero, it does not floor. The time
    part is always HH:MM:SS, with the fraction only when it is not zero.
    """
    year, mon = _trunc_divmod(interval_month, 12)
    mday, rest = _trunc_divmod(interval_time, 86400000000)
    parts = []
    before = False
    for value, name, plural in ((year, "year", "s"), (mon, "mon", "s"),
                                (mday, "day", "s")):
        if value != 0:
            parts.append(_unit(value, name, plural, before))
            before = before or value < 0
    if rest != 0 or not parts:
        sign = "-" if rest < 0 else ("+" if before else "")
        usec = abs(rest)
        secs, frac = divmod(usec, 1000000)
        text = "%s%02d:%02d:%02d" % (sign, secs // 3600, secs // 60 % 60,
                                     secs % 60)
        if frac:
            text += ("." + "%06d" % frac).rstrip("0")
        parts.append(text)
    return " ".join(parts)


def abs(n):
    if n < 0:
        return -n
    else:
        return n


def _value_size(value):
    """#392: what the DEBUG log may say about a result value: its type and
    its length, never the value itself (result rows can hold personal data
    or secrets). Same rule as #343 for bound values."""
    if value is None:
        return "NULL"
    if isinstance(value, (str, bytes, bytearray)):
        return "%s(len=%d)" % (type(value).__name__, len(value))
    return type(value).__name__


def timetz_out_timetzadt(timetz_time, timetz_zone):
    tm = []

    time = int(timetz_time / 1000000)
    fusec = timetz_time % 1000000

    hour = int(time / 3600)
    time = time % 3600
    min = int(time / 60)
    sec = time % 60

    tm.append(hour)
    tm.append(min)
    tm.append(sec)

    return EncodeTimeOnly(tm, fusec, timetz_zone)


# EncodeTimeOnly()
# Encode time fields only.

def EncodeTimeOnly(tm, fusec, timetz_zone):
    if (tm[0] < 0) or (tm[0] > 24):
        return ""

    if (tm[1] < 0) or (tm[1] > 59):
        return ""

    # #375: write the form the server writes for a literal: HH:MM:SS, the
    # fraction without trailing zeros, and the offset ALWAYS (+HH or
    # +HH:MM, also +00). Before, a zero offset and zero seconds were left
    # out, so a table value ('23:59:59') and a literal ('23:59:59+00')
    # differed, and the offset of a table value was lost.
    str = "{0:02d}:{1:02d}:{2:02d}".format(tm[0], tm[1], tm[2])
    frac = "{0:06d}".format(int(fusec)).rstrip("0")
    if frac:
        str += "." + frac

    # The zone is seconds WEST of UTC: the sign of the offset is reversed.
    east = -int(timetz_zone)
    sign = "-" if east < 0 else "+"
    east = abs(east)
    str += "{0}{1:02d}".format(sign, east // 3600)
    if (east % 3600) // 60:
        str += ":{0:02d}".format((east % 3600) // 60)

    return str


def timestamp2struct(dt):
    ts = []
    date = int(dt // 86400000000)
    date0 = date2j(2000, 1, 1)

    time = dt % 86400000000

    if time < 0:
        time += 86400000000
        #  NZ - was 86400 w/o exp
        date -= 1

    #  Julian day routine does not work for negative Julian days
    if date < -date0:
        return False

    #  add offset to go from J2000 back to standard Julian date
    date += date0

    ts = j2date(date)

    fraction = (time % 1000000)  # NZ microsecs

    #  Netezza stores the fraction field of TIMESTAMP_STRUCT to
    #  microsecond precision. The fraction field of a must be in
    #  billionths, per ODBC spec. Therefore, multiply by 1000.

    time = int(time / 1000000)
    #  NZ microsecs

    hour = int(time / 3600)
    time -= (hour * 3600)
    minute = int(time / 60)
    second = time - (minute * 60)

    ts.append(hour)
    ts.append(minute)
    ts.append(second)
    ts.append(fraction)

    return ts
