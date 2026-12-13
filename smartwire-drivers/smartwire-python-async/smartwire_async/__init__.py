# smartwire_async — Smart Associates async-native Python driver for IBM Netezza.
#
# What asyncpg did for PostgreSQL, this does for Netezza: a pure-asyncio
# implementation of the NPS wire protocol, so FastAPI/Quart/aiohttp services
# stream Netezza data with NO thread pools and NO blocking DB-API shims
# (nzpy is PEP-249/synchronous; wrapping it in run_in_executor burns a
# thread per query). Standard library only — asyncio, hashlib, base64, ssl —
# so it installs anywhere Python 3.9+ runs, including air-gapped hosts.
#
# Ported from Smart Associates' fully-debugged native drivers (JDBC/Rust/
# .NET/Perl/Ruby/Elixir/R/Julia/libnz) and verified live against NPS 7.2
# (CP_VERSION 3, MD5 auth) and NPS 11.2 (CP_VERSION 5, SHA-256 auth). Every
# framing rule was confirmed by raw wire capture — see the program's
# PROTOCOL.md.
#
#     import smartwire_async
#
#     conn = await smartwire_async.connect(host="nps-host", database="DEVELOPMENT",
#                                     user="admin", password="secret")
#     res = await conn.query("SELECT id, name FROM customers")
#     for row in res.rows:              # typed values (#453): int, float, bool, Decimal, date, time, datetime, str, bytes; None = SQL NULL
#         print(row)
#     res = await conn.query_params(
#         "SELECT * FROM customers WHERE name = ?", ["O'Brien"])
#     n = await conn.execute("UPDATE customers SET active = false")
#     async with conn.transaction():     # #156: commit, or roll back on error
#         await conn.execute("DELETE FROM customers WHERE active = false")
#     plans = (await conn.query("EXPLAIN SELECT * FROM customers")).notices
#     results = await conn.query_all("SELECT 1; SELECT 2")   # one Result each
#     await conn.close()
#
# One in-flight statement per connection (the protocol is strictly
# request/response) — open several connections and asyncio.gather() them
# for concurrency, exactly like asyncpg.

import asyncio
import base64
import codecs as _codecs
import contextlib
import hashlib
import inspect
import itertools
import math
import json as _json
import uuid as _uuid
import weakref
import logging
import operator
import os as _os
import numbers
import re
import socket as _socket
import ssl as _ssl
import sys as _sys
import struct
import datetime as _dt
import decimal as _decimal
from collections import deque
from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any, Callable, List, Optional, Sequence, Tuple

from smartwire_async import _kerberos
# #978: the session-settings resolver. _session.py is a byte copy of
# smartwire-python driver-src/smartwire/session.py, and session-settings.json
# of smartwire-drivers/session-settings.json (a test checks both), so every
# driver reads the shared catalog with the same rules.
from smartwire_async import _session

_log = logging.getLogger("smartwire_async")

# #188: after a cancel or a timeout, the driver sends the NPS CancelRequest
# and reads the rest of the answer for at most this many seconds. Only then,
# or when that fails, does it close the socket: NPS 7.2 aborts the backend
# and restarts the whole system when a client closes its socket while a
# query runs (measured 2026-12-07).
_FS_NEEDS_TLS = ("require_forward_secrecy needs a TLS session, but the server declined TLS"
                 " (or the security level allows cleartext); the connection was closed before"
                 " authentication.")
_DRAIN_SECONDS = 10.0
# #1024: the client version that every smartwire driver announces after
# login (the same value in every driver). NPS 11.2 sends JSON from 11.0.10,
# JSONB from 11.1.0 and JSONPATH from 11.2 (measured). Review this value
# when a new NPS release adds a type that the decoders do not know.
_CLIENT_VERSION = "Release 12.0.5.0"
# #477: the reason when the server stopped a load ('x') and then went silent.
_SERVER_ABORT = "cancelled by server (parser abort)"
_HS_ERROR_SECONDS = 5.0     # #273: one deadline for the whole read of a handshake error text
_HS_ERROR_MAX = 1024        # #273: text kept; the rest is not read
_HS_ERROR_LEN_MAX = 1 << 20  # #273: a larger length is corrupt


class _HsErrorLength(Exception):
    """#273: the length of a handshake error text is out of range."""
_CANCEL_CONNECT_SECONDS = 5.0
_CANCEL_REQUEST_CODE = 80877102
# #1051: the bounds of a held cancel (the values of smartwire-python #1025
# and Go PR #1034). A cancel request that reaches a session after its 'Z'
# finds the session idle, and NPS 11.2 then aborts an open transaction
# (measured). So when a timeout or a task cancel comes while the complete
# answer can already be on the socket, the driver holds the cancel and lets
# the reader take the bytes that are already here. The cancel goes out at
# the first of: a probe window of _LATE_CANCEL_PROBE seconds brings no new
# byte (the server still works); _LATE_CANCEL_MAX_BYTES arrive during the
# hold and no 'Z' (more than the socket buffers hold, so the server still
# sends); _LATE_CANCEL_MAX_READ seconds of hold and no 'Z' (a server that
# keeps sending does not extend the timeout). See Connection._hold_cancel.
_LATE_CANCEL_PROBE = 0.005
_LATE_CANCEL_MAX_BYTES = 8 << 20
_LATE_CANCEL_MAX_READ = 1.0
# #1051: the longest wait for the late 'E' of a cancel that went out while
# the statement ended by itself in a transaction (measured on NPS 11.2: the
# 'E' is on the socket when the server closes the cancel socket).
_LATE_CANCEL_ERROR_WAIT = 0.5
# #1051 (the Go review): the hard wall-clock cap of a held cancel, from the
# first hold of the statement (the timeout or cancel moment). The hold
# bounds above count only the time and bytes of a hold, so a stream caller
# that works slowly on each row of a still-running answer, or that stops
# reading, held the cancel for ever. A timer sends it at the cap.
_LATE_CANCEL_CAP = 30.0

# The server texts that answer a cancel request: "Query was cancelled" (NPS
# 7.2 and 11.2), "Current transaction block is aborted" (inside NZPLSQL,
# docs/session-settings.md 9.10), "Transaction rolled back by client" (NPS
# 11.2, measured for #978) and "Compiler cancelled" (NPS 11.2 when the
# cancel comes while the server compiles the plan: "ERROR:  15 : Compiler
# cancelled during N.pln (Terminated (signal 15))", measured for #1051;
# before, that timeout raised with no SQLSTATE). Only a call that sent a
# cancel reads these texts as a cancel.
_CANCEL_ANSWERS = ("Query was cancelled", "Current transaction block is aborted",
                   "Transaction rolled back by client", "Compiler cancelled")


def _is_cancel_answer(text: str) -> bool:
    return any(t in text for t in _CANCEL_ANSWERS)


__version__ = "0.3.30"
__all__ = ["connect", "create_pool", "Pool", "Connection", "Result", "Column", "SmartWireError",
           "TransactionRolledBackError"]

# ---- HSV2 handshake opcodes / auth codes / the master key -------------------

_HSV2_CLIENT_BEGIN = 1
_HSV2_DB = 2
_HSV2_USER = 3
_HSV2_REMOTE_PID = 6
_HSV2_CLIENT_TYPE = 8
_HSV2_PROTOCOL = 9
_HSV2_SSL_NEGOTIATE = 11
_HSV2_SSL_CONNECT = 12
_HSV2_64BIT_VARLENA = 17
_HSV2_CLIENT_DONE = 1000
_CP_VERSION_5 = 5

# THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
# client type and the appliance treats us as trusted on EVERY generation —
# external tables, describes and decoding all work through one code path.
# This driver announces ODBC (2); use REMOTESOURCE 'odbc' in SQL.
_CLIENT_TYPE_ODBC = 2

_AUTH_OK, _AUTH_PASSWORD, _AUTH_MD5, _AUTH_SHA256 = 0, 3, 5, 6
# Kerberos: code 2 is the legacy krb5_sendauth exchange (the path THIS
# driver actually takes — it announces CLIENT_TYPE_ODBC, same as the C
# reference driver, and the live matrix puts ODBC on code 2); code 7 is
# the PostgreSQL-style GSS-API exchange, implemented for completeness in
# case a differently configured appliance offers it instead. See
# _kerberos.py and Connection._kerberos_sendauth/_kerberos_gss.
_AUTH_KRB5, _AUTH_GSS, _AUTH_GSS_CONTINUE = 2, 7, 8
_EXTAB_DATA, _EXTAB_ERROR, _EXTAB_DONE = 1, 2, 3
# #292: the client's answer to a load that it cannot finish. NPS reads
# exactly 8 bytes after the int32 status, whatever the int16 lengths in them
# say. A longer frame (status + message + file name, as before) made the
# server read byte 13 as a new command: "FATAL 1:  Socket command type g
# unknown", and the session ended. 12 zero bytes or a 10-byte frame made the
# server wait (live raw probes, NPS 11.2). This frame (status, int16 2 "ER",
# int16 2 "OR") gets 'x', 'e', 'E' "Transaction rolled back by client", 'Z',
# and the session stays usable (live, NPS 11.2 and 7.2). The server never
# shows the two strings: the local reason stays in the local error only
# (#51). The same frame as the smartwire (sync) driver.
_EXTAB_ERROR_FRAME = b"\x00\x00\x00\x02\x00\x02ER\x00\x02OR"
_MAX_EXT_NAME = 65536       # #123: external-table file name and log dir cap, as #95/#115
_MAX_EXT_BLOCK = 16 << 20   # #71: load block size 1..16 MiB, as in C, Rust and the scripting drivers
_MAX_NOTICES = 100          # #156: notices kept per statement (the oldest dropped), as smartwire-python
_MAX_NOTICE_CHARS = 1 << 20  # #156: and at most 1 Mi characters of notice text per statement and per call

# dbos field type codes (the DBOS engine enum, not PG OIDs)
_T_DOUBLE, _T_INT, _T_FLOAT, _T_DATE, _T_NUMERIC = 2, 3, 4, 6, 7
_T_TIME, _T_TIMESTAMP, _T_INTERVAL, _T_TIMETZ, _T_BOOL = 8, 9, 10, 11, 12
_T_INT1, _T_BINARY, _T_CHAR, _T_VARCHAR, _T_UNKNOWN = 13, 14, 15, 16, 18
_T_INT2, _T_INT8, _T_VARFIXEDCHAR, _T_GEOMETRY = 19, 20, 21, 22
_T_VARBINARY, _T_NCHAR, _T_NVARCHAR = 23, 25, 26
_T_JSON, _T_JSONB, _T_JSONPATH = 30, 31, 32

# #945: Netezza stores CHAR and VARCHAR as LATIN9 and sends those bytes
# inside dbos tuples whatever the session nz_encoding is. Some sites store
# LATIN1 or UTF-8 bytes in them, so connect(char_varchar_encoding=...)
# selects the codec. Only these three: the issue and the other drivers
# support no more, and a codec that could not round-trip the stored bytes
# would only hide a wrong setting. The keys are the codecs.lookup() names,
# so every alias that smartwire-python accepts for them works here too.
_CHAR_ENCODINGS = {"iso8859-15": "latin9", "iso8859-1": "latin1", "utf-8": "utf8"}
_DEFAULT_CHAR_ENCODING = "iso8859-15"
# #945: issue spellings that Python's codec registry does not know
# (codecs.lookup("latin-9") raises LookupError).
_CHAR_ENCODING_SPELLINGS = {"latin-9": "latin9"}


def _check_char_encoding(value) -> str:
    """#945: the Python codec name of char_varchar_encoding, or raise
    SmartWireError before any network I/O. Case and the spellings
    latin9/latin-9/iso-8859-15, latin1/latin/iso-8859-1 and utf8/utf-8 do
    not matter. An unknown value never falls back to LATIN9 in silence."""
    codec = None
    if isinstance(value, str) and value.strip():
        try:
            name = value.strip().lower()
            codec = _codecs.lookup(_CHAR_ENCODING_SPELLINGS.get(name, name)).name
        except LookupError:
            codec = None
    if codec not in _CHAR_ENCODINGS:
        raise SmartWireError(
            f"char_varchar_encoding must be latin9, latin1 or utf8 (got {value!r});"
            " no connection was opened")
    return codec


# #1063 (docs/session-settings.md 9.11): NPS 11.2 has no fixed wire encoding
# for JSON, JSONB and JSONPATH. When every character of a value exists in
# LATIN9, the server sends LATIN9 bytes; else it sends the UTF-8 bytes of
# the whole value (measured). The wire has no marker. So "auto" decodes as
# UTF-8 and, when the bytes are not valid UTF-8, as LATIN9. "utf8" and
# "latin9" force one decode for a site that knows what it stores.
# Server limit: a LATIN9 value whose bytes are also valid UTF-8 ("Ã©",
# bytes c3 a9) reads as the UTF-8 character ("é") with "auto".
_JSON_ENCODINGS = {"auto": "auto", "utf-8": "utf8", "iso8859-15": "latin9"}
_JSON_OIDS = {2652: "JSON", 2653: "JSONB", 2654: "JSONPATH"}   # the 'T' type OIDs


def _check_json_encoding(value) -> str:
    """#1063: "auto", "utf8" or "latin9" for the json_encoding option, or
    raise SmartWireError before any network I/O. Case and the spellings
    utf-8, latin-9 and iso-8859-15 do not matter. An unknown value never
    falls back to "auto" in silence."""
    mode = None
    if isinstance(value, str) and value.strip():
        name = value.strip().lower()
        if name == "auto":
            mode = "auto"
        else:
            try:
                mode = _JSON_ENCODINGS.get(
                    _codecs.lookup(_CHAR_ENCODING_SPELLINGS.get(name, name)).name)
            except LookupError:
                mode = None
    if mode is None:
        raise SmartWireError(
            f"json_encoding must be auto, utf8 or latin9 (got {value!r});"
            " no connection was opened")
    return mode


def _json_text(raw: bytes, mode: str) -> str:
    """#1063: the text of a JSON, JSONB or JSONPATH value. "auto": UTF-8,
    and LATIN9 when the bytes are not valid UTF-8 (LATIN9 has a character
    for every byte, so this never fails). "utf8" raises UnicodeDecodeError
    for bad bytes; the caller turns that into 22021 after the 'Z'."""
    if mode == "latin9":
        return str(raw, "iso8859-15")
    try:
        return str(raw, "utf-8")
    except UnicodeDecodeError:
        if mode == "utf8":
            raise
        return str(raw, "iso8859-15")


class SmartWireError(Exception):
    """The server's error text (or a clear client-side message), verbatim.

    `results` holds the results of the statements that completed before
    the error, in order (#156: multi-statement SQL, see query_all).
    `sqlstate` is set for the driver's transaction errors (#156): "25P02"
    (the transaction is aborted), "40000" (rolled back, not committed),
    "25001" (a transaction is already open). #817: for a server error,
    the first active row of error-rules.json that matches the text gives
    `sqlstate`; `sqlstate_source` is then "rule" and `rule` the rule_order
    of the row. NPS sends no SQLSTATE, so a text with no match gives None."""

    def __init__(self, message: str = "", *, results: Optional[List["Result"]] = None,
                 sqlstate: Optional[str] = None):
        super().__init__(message)
        self.results: List[Result] = results if results is not None else []
        self.sqlstate = sqlstate
        # #817: set only for a server error that a row of error-rules.json
        # maps: "rule" and the rule_order of that row. None otherwise.
        self.sqlstate_source: Optional[str] = None
        self.rule: Optional[int] = None


def _load_error_rules() -> list:
    """#817: the rows of error-rules.json in rule_order. The file is a byte
    copy of the sync driver's (#337; a test checks it), so one row changes
    both drivers. A missing or broken file is an import error: a silent
    empty table would give every server error sqlstate None."""
    path = _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "error-rules.json")
    with open(path, encoding="utf8") as f:
        rows = _json.load(f)["rules"]
    return sorted(rows, key=lambda r: r["rule_order"])


# The table that _server_error reads. A caller can add a row at run time.
ERROR_RULES = _load_error_rules()


def _server_error(text: str, results: List["Result"]) -> SmartWireError:
    """#817: the error for a server error text. The text stays unchanged.
    The first active rule whose match is in the text gives the SQLSTATE, as
    in the sync driver (_server_error in core.py). No match gives None:
    a guessed code is worse than no code."""
    exc = SmartWireError(text, results=results)
    low = text.lower()
    for row in ERROR_RULES:
        if row.get("is_active") and row["match"].lower() in low:
            exc.sqlstate = row["sqlstate"]
            exc.sqlstate_source = "rule"
            exc.rule = row["rule_order"]
            break
    return exc


class CommitOutcomeUnknownError(SmartWireError):
    """#246: the connection was lost during the COMMIT round trip (EOF, a
    reset, a broken pipe) before the server's COMMIT or ROLLBACK tag
    arrived. The server may have committed before the link went down, and
    the answer was lost with it, so nobody can know the outcome. Read the
    data again before you run the transaction again. sqlstate 08007
    (connection failure during transaction resolution), the same name and
    sqlstate as smartwire-python (#242) and JDBC."""

    def __init__(self, message: str = "", *, results: Optional[List["Result"]] = None):
        super().__init__(message, results=results, sqlstate="08007")


class TransactionRolledBackError(SmartWireError):
    """The server rolled the transaction back, so it was not committed: a
    statement in it failed, or the server answered COMMIT with ROLLBACK
    (sqlstate 40000). commit() and the end of `async with
    conn.transaction()` raise it. It is a SmartWireError, so code that
    catches SmartWireError and reads `sqlstate` still works. The same name
    as smartwire-python."""

    def __init__(self, message: str = "", *, results: Optional[List["Result"]] = None,
                 sqlstate: Optional[str] = "40000"):
        super().__init__(message, results=results, sqlstate=sqlstate)


def _link_lost(exc: BaseException) -> bool:
    """#246: True for an exception that means the link to the server is
    lost: EOF (IncompleteReadError is an EOFError) or a socket error."""
    return isinstance(exc, (EOFError, OSError))


# #156: NPS answers every statement after an error in a transaction with the
# tag "*ABORT STATE*" and NO error, and answers COMMIT with the tag "COMMIT"
# while it rolls back. ReadyForQuery has no transaction-status byte. So the
# driver follows the command tags itself and refuses to let either read as
# success.
_ABORT_STATE = "*ABORT STATE*"
_TX_ABORTED = ("the transaction is aborted because an earlier statement failed; roll back"
               " (rollback() or ROLLBACK) before the next statement")
_TX_ROLLED_BACK = "the transaction was rolled back, not committed: a statement in it failed"
_COMMIT_UNKNOWN = ("the connection was lost during COMMIT ({}): the commit outcome is unknown;"
                   " the server may have committed the transaction. Read the data again before"
                   " you retry")


@dataclass
class Column:
    """#577: one result column with its declared size. precision and scale
    are set for NUMERIC; length (characters, or bytes for VARBINARY) for
    CHAR, VARCHAR, NCHAR, NVARCHAR and VARBINARY. None means the server
    sent no size, never zero."""
    name: str
    type_oid: int
    precision: Optional[int] = None
    scale: Optional[int] = None
    length: Optional[int] = None


# #577: OIDs whose atttypmod is a length (measured on NPS 7.2 and 11.2).
_LENGTH_OIDS = {1042, 1043, 2522, 2530, 2568}


def _column_info(name: str, oid: int, typmod: int, varlena64: bool) -> Column:
    """#577: decode atttypmod. NPS adds a header to it: 12 on NPS 7.2 and
    16 when the session uses 64-bit varlena (NPS 11.2, CP_VERSION 5), as
    measured: VARCHAR(7) is 19 and 23, NUMERIC(5,2) is (5 << 16) + 14 and
    + 18. A value below the header gives None, never a guess."""
    off = 16 if varlena64 else 12
    col = Column(name, oid)
    if oid == 1700 and typmod >= off:
        col.precision = typmod >> 16
        scale = (typmod & 0xFFFF) - off
        col.scale = scale if 0 <= scale <= col.precision else None
        if col.scale is None:
            col.precision = None
    elif oid in _LENGTH_OIDS and typmod >= off:
        col.length = typmod - off
    return col


@dataclass
class Result:
    """A decoded result set. `columns` is [(name, type_oid)]; `rows` holds
    lists of typed values (#453): int (BYTEINT to BIGINT), float (REAL, DOUBLE),
    bool, Decimal (NUMERIC), date, time, datetime, bytes (VARBINARY and
    ST_GEOMETRY), str for the other types (CHAR, NCHAR, INTERVAL, TIME WITH
    TIME ZONE); None = SQL NULL. A BC DATE or TIMESTAMP raises SmartWireError
    (sqlstate 22008). connect(text_values=True) gives str as the appliance's
    text format, the form of 0.3.8 and older. `update_count` is the affected-row count for DML (-1 if the
    command tag carried none). `command_tag` is the server's tag for the
    statement, for example "INSERT 0 5" or "CREATE TABLE". `notices` holds
    the server notices of the statement (EXPLAIN plans, SHOW answers,
    warnings), without the "NOTICE:" prefix, at most 100."""
    columns: List[Tuple[str, int]] = field(default_factory=list)
    rows: List[List[Any]] = field(default_factory=list)
    update_count: int = -1
    command_tag: str = ""
    notices: List[str] = field(default_factory=list)
    # #577: the columns with precision, scale and length, in column order.
    # `columns` keeps its (name, type_oid) pairs for old callers.
    column_info: List[Column] = field(default_factory=list)


_MISS = object()      # #1112: a fast reader leaves this value to the text path
_DATE_ORD_2000 = _dt.date(2000, 1, 1).toordinal()
_TS_EPOCH = _dt.datetime(2000, 1, 1)
# #1112: a context that never rounds a NUMERIC: 4 words hold 39 digits.
_EXACT = _decimal.Context(prec=100)


def _fast_reader(t: int, fsize: int, off: int):
    """#1112: a function rec -> typed value for one fixed-offset column, or
    None when the column has no fast reader. See _Dbos._build_plan."""
    if t in (_T_INT1, _T_INT2, _T_INT, _T_INT8, _T_DOUBLE):
        u = struct.Struct({_T_INT1: "<b", _T_INT2: "<h", _T_INT: "<i",
                           _T_INT8: "<q", _T_DOUBLE: "<d"}[t]).unpack_from
        return lambda rec: u(rec, off)[0]
    if t == _T_BOOL:
        return lambda rec: rec[off] != 0
    if t == _T_DATE:
        u = struct.Struct("<i").unpack_from
        fromordinal = _dt.date.fromordinal

        def date_reader(rec):
            try:
                return fromordinal(_DATE_ORD_2000 + u(rec, off)[0])
            except (ValueError, OverflowError):
                return _MISS              # BC or after 9999: the text path decides
        return date_reader
    if t == _T_TIMESTAMP:
        u = struct.Struct("<q").unpack_from
        td = _dt.timedelta

        def timestamp_reader(rec):
            try:
                return _TS_EPOCH + td(microseconds=u(rec, off)[0])
            except OverflowError:
                return _MISS
        return timestamp_reader
    if t == _T_TIME:
        u = struct.Struct("<q").unpack_from
        time = _dt.time

        def time_reader(rec):
            us = u(rec, off)[0]
            if not 0 <= us < 86_400_000_000:
                return _MISS
            s, frac = divmod(us, 1_000_000)
            return time(s // 3600, s % 3600 // 60, s % 60, frac)
        return time_reader
    if t == _T_NUMERIC:
        prec = (fsize >> 8) & 0x7F
        scale = fsize & 0xFF
        words = 1 if prec <= 9 else 2 if prec <= 18 else 4
        # The value is 1, 2 or 4 LE 32-bit words, most significant first,
        # two's complement (see _Dbos._value).
        u = struct.Struct("<" + "I" * words).unpack_from
        bits = 32 * words
        half, full = 1 << (bits - 1), 1 << bits
        scaleb = _EXACT.scaleb
        dec = Decimal

        def numeric_reader(rec):
            acc = 0
            for word in u(rec, off):
                acc = (acc << 32) | word
            if acc >= half:
                acc -= full
            # The coefficient and the exponent are those of Decimal(text).
            return scaleb(dec(acc), -scale) if scale else dec(acc)
        return numeric_reader
    return None


class _Dbos:
    """Per-statement dbos tuple descriptor ('X' message) + row decoder.

    DBOS is the appliance's storage/execution engine. Real table scans do
    NOT use the PG-style 'D' row format — they stream engine tuples:
    LITTLE-endian records, fixed fields at byte offsets, varying fields
    after fixed_fields_size each prefixed with an LE u16 that INCLUDES its
    own two bytes (padded to even length), null bitmap at record offset 2
    (bit k = PHYSICAL field k, LSB-first per byte)."""

    # #945: no __slots__, so that the class defaults below apply to a
    # descriptor that a test builds with __new__ (the older tests do).
    # One _Dbos exists for each statement, so the cost is nil.
    encoding = _DEFAULT_CHAR_ENCODING   # codec of CHAR/VARCHAR/VARFIXEDCHAR
    # #945: (field index, reason) of the first CHAR or VARCHAR value that the
    # codec cannot decode. The caller raises after the answer ends, as for
    # type_error, so the stream stays in step.
    char_error: Optional[Tuple[int, str]] = None
    # #997: (field index, type name, reason) of the first NCHAR or NVARCHAR
    # value that is not valid UTF-8 (always UTF-8, so char_varchar_encoding
    # does not apply), or of a JSON value with json_encoding "utf8" (#1063).
    utf8_error: Optional[Tuple[int, str, str]] = None
    json_encoding = "auto"              # #1063: see _json_text

    def __init__(self, body: bytes, text_values: bool = False,
                 encoding: str = _DEFAULT_CHAR_ENCODING, json_encoding: str = "auto"):
        self.json_encoding = json_encoding
        # #453: False gives typed values; True gives the str form of 0.3.8.
        self.text_values = text_values
        self.encoding = encoding
        self.char_error = None
        self.utf8_error = None
        # #453: the first value that cannot be typed (a BC date). The caller
        # raises after the answer ends, so the stream stays in step.
        self.type_error: Optional[str] = None
        hdr = struct.unpack(">9i", body[:36])
        self.nulls_allowed = hdr[1]
        self.fixed_fields_size = hdr[6]
        self.num_fields = hdr[8]
        self.ftype, self.fsize, self.foffset, self.fphys, self.ffixed = \
            [], [], [], [], []
        pos = 36
        for _ in range(self.num_fields):
            f = struct.unpack(">9i", body[pos:pos + 36])
            pos += 36
            # A Netezza row holds at most 64 KiB; the size drives CHAR padding (#56).
            if not 0 <= f[1] <= 65536:
                raise SmartWireError(
                    f"malformed row descriptor: field size {f[1]} out of range")
            self.ftype.append(f[0])
            self.fsize.append(f[1])
            self.foffset.append(f[3])
            self.fphys.append(f[4])
            self.ffixed.append(f[7] != 0)
        # trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped

    def _vpos(self, rec: bytes, idx: int, found: list) -> int:
        """#1112: the record offset of varying field `idx`. `found` holds the
        offsets that earlier fields of the same row found, so a row walks
        its length words once, not once for each field. The checks are
        those of _pos."""
        if not 0 <= idx <= self.num_fields:
            raise SmartWireError(f"malformed row descriptor: varying index {idx}")
        while len(found) <= idx:
            p = found[-1]
            if p < 0 or p + 2 > len(rec):
                raise SmartWireError("malformed dbos tuple: varying field past record end")
            ln = rec[p] | (rec[p + 1] << 8)
            if ln < 2:
                raise SmartWireError(f"malformed dbos tuple: varying length {ln}")
            found.append(p + (ln if ln % 2 == 0 else ln + 1))
        return found[idx]

    def _pos(self, rec: bytes, i: int) -> int:
        if self.ffixed[i]:
            return self.foffset[i]
        idx = self.foffset[i]                # offset holds the varying INDEX
        # #72: bound the server-chosen index, keep each step inside the record
        # and require each length word to be >= 2, so the walk always moves
        # forward. Before, a zero length word with an index of 2^31 blocked
        # the event loop for minutes per field (Perl #59 is the reference).
        if not 0 <= idx <= self.num_fields:
            raise SmartWireError(f"malformed row descriptor: varying index {idx}")
        p = self.fixed_fields_size
        for _ in range(idx):
            if p < 0 or p + 2 > len(rec):
                raise SmartWireError("malformed dbos tuple: varying field past record end")
            ln = rec[p] | (rec[p + 1] << 8)
            if ln < 2:
                raise SmartWireError(f"malformed dbos tuple: varying length {ln}")
            p += ln if ln % 2 == 0 else ln + 1   # records pad to even
        return p

    # #1112: the typed fast path. Row decoding took 40 microseconds for each
    # row of 9 columns, because every value went through text: a number was
    # printed, then parsed again; a date went through the Julian-day
    # arithmetic and a regular expression. The plan holds, for each column,
    # the null-bitmap byte and mask, and a function that reads a typed value
    # straight from the record. A function gives _MISS for a value that it
    # must not decide (a BC date, a year after 9999, a time of 24 hours or
    # more); the old text path then decides, so no value and no error
    # changes. The plan is built at the first row, from the attributes.
    _plan: Optional[list] = None

    def _build_plan(self) -> list:
        plan = []
        fast = not self.text_values
        for i in range(self.num_fields):
            ph = self.fphys[i]
            fn = None
            vkind = 0
            if fast and self.ffixed[i]:
                fn = _fast_reader(self.ftype[i], self.fsize[i], self.foffset[i])
            elif not self.ffixed[i]:
                # A VARCHAR or NVARCHAR value is a slice of the record that
                # the codec decodes. Both modes use this: the value is text.
                vkind = {_T_VARCHAR: 1, _T_NVARCHAR: 2}.get(self.ftype[i], 0)
            plan.append((2 + ph // 8, 1 << (ph % 8), fn, vkind, self.foffset[i]))
        self._plan = plan
        return plan

    def decode(self, body: bytes, cols: int) -> List[Optional[str]]:
        rec_len = struct.unpack(">i", body[:4])[0]
        rec = body[4:4 + rec_len]
        row: List[Optional[str]] = [None] * cols
        plan = self._plan
        if plan is None or len(plan) != self.num_fields:
            plan = self._build_plan()
        nulls_allowed = self.nulls_allowed
        text_values = self.text_values
        varying = [self.fixed_fields_size]   # the record offset of each varying field found so far
        for i in range(min(cols, self.num_fields)):
            byte_index, mask, fn, vkind, vidx = plan[i]
            if nulls_allowed and rec[byte_index] & mask:
                continue                      # stays None = SQL NULL
            if fn is not None:
                v = fn(rec)
                if v is not _MISS:
                    row[i] = v
                    continue
            elif vkind:
                p = self._vpos(rec, vidx, varying)
                raw = rec[p + 2:p + (rec[p] | (rec[p + 1] << 8))]   # the length includes its own 2 bytes
                if vkind == 1:
                    try:
                        row[i] = str(raw, self.encoding)
                    except UnicodeDecodeError:
                        row[i] = self._char(raw, i)   # records char_error
                else:
                    try:
                        row[i] = str(raw, "utf-8")
                    except UnicodeDecodeError:
                        row[i] = self._utf8(raw, i)   # records utf8_error
                continue
            v = self._field(rec, i)
            if not text_values and isinstance(v, str):
                conv = _TYPED_DBOS.get(self.ftype[i])
                if conv is not None:
                    try:
                        v = conv(v)
                    except _TypedValueError as exc:
                        if self.type_error is None:
                            self.type_error = str(exc)
            row[i] = v
        return row

    def _char(self, raw: bytes, i: int):
        """#945: a CHAR or VARCHAR value in the codec of the connection.
        Bytes that the codec cannot decode (only utf8 can fail) record
        char_error and stay raw bytes in the row: never NULL, an empty
        string or U+FFFD, which would read as good data."""
        try:
            return str(raw, self.encoding)
        except UnicodeDecodeError as exc:
            if self.char_error is None:
                self.char_error = (i, exc.reason)
            return bytes(raw)

    def _utf8(self, raw: bytes, i: int):
        """#997: an NCHAR or NVARCHAR value. These are always UTF-8. Before, errors="replace" turned bad bytes into U+FFFD
        with no error, so damaged data read as good data. Now bad bytes
        record utf8_error and stay raw bytes in the row; the caller raises
        22021 after the 'Z', so the connection stays in step."""
        try:
            return str(raw, "utf-8")
        except UnicodeDecodeError as exc:
            if self.utf8_error is None:
                self.utf8_error = (i, _DBOS_TYPE_NAMES.get(self.ftype[i], "text"), exc.reason)
            return bytes(raw)

    def _json(self, raw: bytes, i: int):
        """#1063: a JSON, JSONB or JSONPATH value (see _json_text). Only
        json_encoding "utf8" can fail; the error is reported as for _utf8."""
        try:
            return _json_text(raw, self.json_encoding)
        except UnicodeDecodeError as exc:
            if self.utf8_error is None:
                self.utf8_error = (i, _DBOS_TYPE_NAMES.get(self.ftype[i], "JSON"), exc.reason)
            return bytes(raw)

    def _varying(self, rec: bytes, p: int) -> bytes:
        ln = (rec[p] | (rec[p + 1] << 8)) - 2   # length includes itself
        return rec[p + 2:p + 2 + ln]

    def _field(self, rec: bytes, i: int):
        return self._value(rec, i, self._pos(rec, i))

    def _value(self, rec: bytes, i: int, p: int):
        flen = self.fsize[i]
        t = self.ftype[i]
        if t == _T_INT1:
            return str(struct.unpack_from("b", rec, p)[0])
        if t == _T_INT2:
            return str(struct.unpack_from("<h", rec, p)[0])
        if t == _T_INT:
            return str(struct.unpack_from("<i", rec, p)[0])
        if t == _T_INT8:
            return str(struct.unpack_from("<q", rec, p)[0])
        if t == _T_DOUBLE:
            return _trim_float(repr(struct.unpack_from("<d", rec, p)[0]))
        if t == _T_FLOAT:
            # #475: REAL is single precision. repr() of the value widened to
            # a double gave '1.100000023841858'. The server prints 6
            # significant digits ('1.1', '123457', '1e+30').
            f = struct.unpack_from("<f", rec, p)[0]
            return _real_text(f)
        if t == _T_BOOL:
            return "true" if rec[p] else "false"
        if t == _T_CHAR:                       # fixed width
            return self._char(rec[p:p + flen], i)
        if t in (_T_VARCHAR, _T_VARFIXEDCHAR):
            s = self._char(self._varying(rec, p), i)
            return s.ljust(flen) if t == _T_VARFIXEDCHAR and isinstance(s, str) else s
        if t in (_T_JSON, _T_JSONB, _T_JSONPATH):
            return self._json(self._varying(rec, p), i)
        if t in (_T_NCHAR, _T_NVARCHAR):
            s = self._utf8(self._varying(rec, p), i)
            # #453 (as sync #376): NCHAR(n) is fixed width, but the server
            # sends it without the trailing blanks. The field size is n
            # characters, not bytes (measured on NPS 7.2 and 11.2), so pad
            # to n code points. The old flen // 4 padded NCHAR(4) to 1.
            return s.ljust(flen) if t == _T_NCHAR and isinstance(s, str) else s
        if t in (_T_BINARY, _T_VARBINARY, _T_GEOMETRY):
            # #449: binary data is bytes. Text decoding made 0xff into 'ÿ'
            # and lost the type; the caller could not tell bytes from text.
            return bytes(self._varying(rec, p))
        if t == _T_DATE:                       # int32 days since 2000-01-01
            days = struct.unpack_from("<i", rec, p)[0]
            # #452: 4-digit year and the BC marker; see _iso_date.
            return _iso_date(days)
        if t == _T_TIME:
            return _fmt_time(struct.unpack_from("<q", rec, p)[0])
        if t == _T_TIMESTAMP:                  # int64 µs since 2000-01-01
            us = struct.unpack_from("<q", rec, p)[0]
            days, rem = divmod(us, 86_400_000_000)  # Python divmod floors
            date_text, bc = _iso_date_parts(days)
            return f"{date_text} {_fmt_time(rem)}{bc}"
        if t == _T_INTERVAL:                   # int64 µs + int32 months
            us = struct.unpack_from("<q", rec, p)[0]
            months = struct.unpack_from("<i", rec, p + 8)[0]
            return _fmt_interval(us, months)
        if t == _T_TIMETZ:                     # int64 µs + int32 zone secs (west+)
            us = struct.unpack_from("<q", rec, p)[0]
            zone = struct.unpack_from("<i", rec, p + 8)[0]
            zh, zm = abs(zone) // 3600, abs(zone) % 3600 // 60
            out = _fmt_time(us) + ("+" if zone <= 0 else "-") + f"{zh:02d}"
            return out + (f":{zm:02d}" if zm else "")
        if t == _T_NUMERIC:
            # size packs precision/scale; value is 1/2/4 LE 32-bit words,
            # MOST significant word first, two's complement. Python ints
            # are arbitrary precision — assemble directly.
            prec = (self.fsize[i] >> 8) & 0x7F
            scale = self.fsize[i] & 0xFF
            words = 1 if prec <= 9 else 2 if prec <= 18 else 4
            acc = 0
            for w in range(words):
                word = struct.unpack_from("<I", rec, p + w * 4)[0]
                acc = (acc << 32) | word
            if acc >= 1 << (32 * words - 1):   # sign
                acc -= 1 << (32 * words)
            return _fmt_decimal(acc, scale)
        if t == _T_UNKNOWN:
            # #1063 (docs/session-settings.md 9.11): NPS sends an untyped
            # literal in the database encoding, as a VARCHAR. Strict UTF-8
            # raised 22021 for 'é'.
            return self._char(self._varying(rec, p), i)
        # anything unhandled: varying text (#997: strict)
        return self._utf8(self._varying(rec, p), i)


# #997: the type names in the 22021 message of _Dbos._utf8.
_DBOS_TYPE_NAMES = {_T_NCHAR: "NCHAR", _T_NVARCHAR: "NVARCHAR", _T_JSON: "JSON",
                    _T_JSONB: "JSONB", _T_JSONPATH: "JSONPATH"}


def _block_comment_end(text: str, i: int) -> int:
    """The index after the end of the block comment that starts at text[i]
    ('/*'), or -1 when it does not end. NPS nests block comments, as
    PostgreSQL does (live on NPS 7.2 and 11.2): 'SELECT 1 /* a /* b */ c */'
    gives one row, and 'SELECT 2 /* a /* b */' gives "Unterminated /*
    comment". Every statement scanner of the driver uses this function, so
    that none of them reads the text of a comment as code (a ';', a COMMIT,
    a SET or a '?' that the server never sees)."""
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


def _line_comment_end(text: str, i: int) -> int:
    """The index of the character that ends the '--' comment that starts at
    text[i]: the first CR or LF after it, or len(text). NPS ends a '--'
    comment at a bare CR as well as at LF (live on NPS 7.2 and 11.2:
    'SELECT 1 AS a --x' CR ', 2 AS b' gives two columns). A scanner that
    waits for LF alone reads the code after the CR as comment: it misses a
    ';', a COMMIT or a SET, and it binds no '?' where the server sees one.
    Every statement scanner of the driver uses this function."""
    m = _LINE_END_RE.search(text, i + 2)
    return m.start() if m else len(text)


_LINE_END_RE = re.compile(r"[\r\n]")


def _first_keyword(sql: str) -> str:
    """#156: the first SQL word, upper case, after blanks and comments."""
    i, n = 0, len(sql)
    while i < n:
        if sql[i].isspace():
            i += 1
        elif sql.startswith("--", i):
            i = _line_comment_end(sql, i)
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


# The pool rule (as the .NET driver): the first keywords of the statements
# that cannot change the session. CREATE, ALTER, SELECT and WITH have extra
# checks in _changes_session.
_SESSION_SAFE_KEYWORDS = frozenset((
    "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "TRUNCATE",
    "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT",
    "SHOW", "EXPLAIN", "DROP", "GRANT", "REVOKE", "COMMENT", "GROOM", "GENERATE"))
_TEMP_WORDS = ("TEMP", "TEMPORARY", "GLOBAL", "LOCAL")
_SQL_WORD_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_$]*")


def _code_only(sql: str) -> str:
    """The SQL text with each literal, quoted identifier and comment
    replaced by one blank. An unterminated one raises SmartWireError."""
    out, i, n = [], 0, len(sql)
    while i < n:
        c = sql[i]
        if c in "'\"":
            j = i + 1
            while True:
                k = sql.find(c, j)
                if k < 0:
                    raise SmartWireError(f"unterminated quote at offset {i}")
                if k + 1 < n and sql[k + 1] == c:
                    j = k + 2
                    continue
                break
            out.append(" ")
            i = k + 1
        elif sql.startswith("--", i):
            out.append(" ")
            i = _line_comment_end(sql, i)
        elif sql.startswith("/*", i):
            e = _block_comment_end(sql, i)
            if e < 0:
                raise SmartWireError(f"unterminated /* comment at offset {i}")
            out.append(" ")
            i = e
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _changes_session(sql: str) -> bool:
    """True when a statement of the SQL text can change the session, so
    that a pool must not give the connection to another caller.

    This is an allowlist, and it fails closed. A statement is clean only
    when its first keyword is in _SESSION_SAFE_KEYWORDS, or it is a CREATE
    that is not CREATE TEMP, TEMPORARY, GLOBAL or LOCAL, or an ALTER that is
    not ALTER SESSION. SELECT ... INTO TEMP makes a temporary table
    (measured on NPS 7.2 and 11.2 for the .NET driver), so it is a change.
    Every other statement (SET, RESET, CALL, EXEC, EXECUTE, an unknown
    keyword, text that cannot be split) is a change. Why fail closed: a
    false change costs one new connection, but a false "clean" gives the
    next caller a changed session and wrong data with no error.
    Limit: a procedure called inside a SELECT is not seen; call
    Connection.mark_session_dirty() after such a statement."""
    try:
        code = _code_only(sql)
    except SmartWireError:
        return True
    for part in code.split(";"):
        words = [w.upper() for w in _SQL_WORD_RE.findall(part)]
        if not words:
            continue
        first, second = words[0], words[1] if len(words) > 1 else ""
        if first == "CREATE":
            if second == "" or second in _TEMP_WORDS:
                return True
        elif first == "ALTER":
            if second in ("", "SESSION"):
                return True
        elif first not in _SESSION_SAFE_KEYWORDS:
            return True
        elif first in ("SELECT", "WITH"):
            if any(w == "INTO" and nxt in _TEMP_WORDS for w, nxt in zip(words, words[1:])):
                return True
    return False


def _notice_text(body: bytes) -> str:
    """#156: a NoticeResponse body as text: no NUL, no "NOTICE:" prefix
    (as smartwire-python)."""
    text = body.split(b"\0")[0].decode("utf-8", "replace")
    if text.startswith("NOTICE:"):
        text = text[len("NOTICE:"):]
    return text.strip()


def _add_notices(keep: List[str], new: List[str]) -> None:
    """Append, then drop the oldest so at most _MAX_NOTICES notices and at
    most _MAX_NOTICE_CHARS characters remain. One notice longer than the
    cap is cut. Result.notices and Connection.notices share the same str
    objects, so a notice is stored once in memory."""
    for text in new:
        if len(text) > _MAX_NOTICE_CHARS:
            text = text[:_MAX_NOTICE_CHARS - 20] + " [notice truncated]"
        keep.append(text)
    if len(keep) > _MAX_NOTICES:
        del keep[:len(keep) - _MAX_NOTICES]
    total = sum(len(t) for t in keep)
    while total > _MAX_NOTICE_CHARS:
        total -= len(keep.pop(0))


def _real_text(f: float) -> str:
    """Shortest text that reads back to the same float32 (issue #788).

    The #475 fix used 6 significant digits. That changed the value:
    16777216 read as 16777200. A float32 needs up to 9 digits, so try 1 to 9
    and keep the first text that round-trips to the same float32.
    """
    if not math.isfinite(f):
        return repr(f)
    for digits in range(1, 10):
        t = f"{f:.{digits}g}"
        try:
            back = struct.unpack("<f", struct.pack("<f", float(t)))[0]
        except OverflowError:
            continue  # a short text can round above the float32 maximum
        if back == f:
            return t
    return f"{f:.9g}"


def _real_value(s: str) -> float:
    """Typed REAL: the float32 value as a double, as the sync driver gives it.
    The text is shortest-form ('123456.79'); float() alone would give a
    different double than the stored float32 (issue #788)."""
    return struct.unpack("<f", struct.pack("<f", float(s)))[0]


def _trim_float(s: str) -> str:
    return s[:-2] if s.endswith(".0") else s


def _fmt_decimal(v: int, scale: int) -> str:
    if scale == 0:
        return str(v)
    sign, a = ("-", -v) if v < 0 else ("", v)
    digits = str(a).rjust(scale + 1, "0")
    return f"{sign}{digits[:-scale]}.{digits[-scale:]}"


def _fmt_interval(us: int, months: int) -> str:
    """#475: an INTERVAL as the server prints it ('-1 year -1 mon',
    '1 day', '-01:00:00'). Each part keeps its own sign. The old code
    floored the months ('-1 mon' gave '-1 years 11 mons') and dropped the
    sign of the time part ('-1 hour' gave '01:00:00'). Years, months and
    days divide with truncation toward zero, as C does."""
    years = int(months / 12)
    mons = months - 12 * years
    days = int(us / 86_400_000_000)
    rem = us - days * 86_400_000_000
    parts = []
    for n, unit in ((years, "year"), (mons, "mon"), (days, "day")):
        if n:
            parts.append(f"{n} {unit}" + ("" if abs(n) == 1 else "s"))
    if rem or not parts:
        parts.append(("-" if rem < 0 else "") + _fmt_time(abs(rem)))
    return " ".join(parts)


def _fmt_time(us: int) -> str:
    s, frac = divmod(us, 1_000_000)
    t = f"{s // 3600:02d}:{s % 3600 // 60:02d}:{s % 60:02d}"
    return t + ("." + f"{frac:06d}".rstrip("0") if frac else "")


# Julian day conversions (PostgreSQL's date2j/j2date). The algorithm needs
# C-style truncation toward zero; Python's // floors, so use int(a/b) —
# every operand here is small enough for exact float division.
def _iso_date_parts(days_since_2000: int) -> Tuple[str, str]:
    """#452: the date text and the BC suffix of a dbos day number, as the
    server prints them. _j2date gives the astronomical year (0 = 1 BC,
    -43 = 44 BC). The old f"{y:04d}" gave "-043-03-15" for 44 BC, so a BC
    date read as garbage or as an AD date. The year always has 4 digits,
    and a BC year keeps the server's " BC" marker (as sync #340)."""
    y, m, d = _j2date(days_since_2000 + _date2j(2000, 1, 1))
    if y <= 0:
        return f"{1 - y:04d}-{m:02d}-{d:02d}", " BC"
    return f"{y:04d}-{m:02d}-{d:02d}", ""


def _iso_date(days_since_2000: int) -> str:
    text, bc = _iso_date_parts(days_since_2000)
    return text + bc


class _TypedValueError(ValueError):
    """#453: a value that has no Python type (a BC date)."""


def _typed_date(text: str) -> _dt.date:
    """#453: the date of an ISO date text. Python date cannot hold a BC
    date: raise, never return the AD date (as sync #342)."""
    if text.endswith(" BC"):
        raise _TypedValueError(
            f"DATE value {text!r} is BC; Python datetime.date cannot hold a BC date."
            " Select it with to_char(col, 'YYYY-MM-DD BC'), or connect with text_values=True")
    return _dt.date(int(text[:4]), int(text[5:7]), int(text[8:10]))


_TIME_RE = re.compile(r"^(\d\d):(\d\d)(?::(\d\d)(?:\.(\d{1,6}))?)?$")
_TS_RE = re.compile(r"^(\d{4,})-(\d\d)-(\d\d) (\d\d):(\d\d)(?::(\d\d)(?:\.(\d{1,6}))?)?( BC)?$")


def _typed_time(text: str) -> Any:
    """#453: the time of a TIME text. Other text stays text, as sync."""
    m = _TIME_RE.match(text)
    if m is None:
        return text
    return _dt.time(int(m.group(1)), int(m.group(2)), int(m.group(3) or 0),
                    int((m.group(4) or "").ljust(6, "0")))


def _typed_timestamp(text: str) -> Any:
    """#453: the datetime of a TIMESTAMP text of either path. The server
    text can omit the seconds ('0044-03-15 10:00 BC'). BC raises. Text of
    another form stays text, as the sync driver does."""
    m = _TS_RE.match(text.strip())
    if m is None:
        return text
    if m.group(8):
        raise _TypedValueError(
            f"TIMESTAMP value {text!r} is BC; Python datetime cannot hold a BC date."
            " Select it with to_char, or connect with text_values=True")
    return _dt.datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)),
                        int(m.group(4)), int(m.group(5)), int(m.group(6) or 0),
                        int((m.group(7) or "").ljust(6, "0")))


# #453: the Python type of each column type. Rows were all str before, so
# max() and sorted() compared text ('10.00' < '9.00'). INTERVAL and TIME
# WITH TIME ZONE stay str, as in the sync driver (#342). The dbos decoder
# prints its own text first, so both maps read text.
_TYPED_DBOS = {
    _T_INT1: int, _T_INT2: int, _T_INT: int, _T_INT8: int,
    _T_DOUBLE: float, _T_FLOAT: _real_value, _T_BOOL: lambda s: s == "true",
    _T_NUMERIC: Decimal, _T_DATE: _typed_date, _T_TIME: _typed_time,
    _T_TIMESTAMP: _typed_timestamp,
}
# The 'D' row path (a query with no table) gives the server's text by type
# OID. OIDs measured on NPS 7.2 and 11.2: BYTEINT 2500, TIMESTAMP 1184.
# #1011: OID 26 is the type "oid" (an unsigned 32-bit number: OBJID and
# ATTTYPID of the catalog views). It came back as text; the sync driver
# gives an int.
_TYPED_OID = {
    2500: int, 21: int, 23: int, 20: int, 26: int, 700: float, 701: float,
    16: lambda s: s == "t", 1700: Decimal, 1082: _typed_date,
    1083: _typed_time, 1114: _typed_timestamp, 1184: _typed_timestamp,
}


# #672: on the 'D' row path (a query with no FROM) NPS sends VARBINARY,
# ST_GEOMETRY and a hex literal as the text X'00FF'. The table path gives
# bytes (#449), so this path decodes too, also with text_values=True: the
# table path gives bytes there as well. As sync #490.
_BINARY_TEXT_OIDS = {2568, 2569, 2552}


def _binary_text(text: str) -> bytes:
    """#672: the bytes of the server text X'hex'. Another form raises: wrong
    bytes must never look like data."""
    if len(text) < 3 or text[:2] not in ("X'", "x'") or text[-1] != "'":
        raise _TypedValueError(f"VARBINARY text is not X'..': {text[:40]!r}")
    try:
        return bytes.fromhex(text[2:-1])
    except ValueError:
        raise _TypedValueError(f"VARBINARY text is not X'..': {text[:40]!r}") from None


def _typed_text(oid: int, text: str) -> Any:
    """#453: one 'D' row value as its Python type."""
    conv = _TYPED_OID.get(oid)
    return text if conv is None else conv(text)


def _tdiv(a: int, b: int) -> int:
    return int(a / b)


def _date2j(y: int, m: int, d: int) -> int:
    m12 = _tdiv(m - 14, 12)
    return (_tdiv(1461 * (y + 4800 + m12), 4)
            + _tdiv(367 * (m - 2 - 12 * m12), 12)
            - _tdiv(3 * _tdiv(y + 4900 + m12, 100), 4) + d - 32075)


def _j2date(jd: int) -> Tuple[int, int, int]:
    li = jd + 68569
    n = _tdiv(4 * li, 146097)
    li -= _tdiv(146097 * n + 3, 4)
    i = _tdiv(4000 * (li + 1), 1461001)
    li += 31 - _tdiv(1461 * i, 4)
    j = _tdiv(80 * li, 2447)
    day = li - _tdiv(2447 * j, 80)
    li = _tdiv(j, 11)
    return 100 * (n - 49) + i + li, j + 2 - 12 * li, day


class _LoadGuard:
    """#292: the state of the guard of one failed external table load."""

    def __init__(self, seq: int):
        self.seq = seq                  # the statement that started it
        self.stopped = False
        self.fired = False              # it closed the socket
        self.sending = False            # a cancel send is under way
        self.sent = 0                   # cancels sent
        self.stop_event = asyncio.Event()
        self.task: Optional[asyncio.Future] = None


class _StreamCore:
    """#816: the state and logic of one RowStream. The reader task holds
    this object, never the RowStream, so a RowStream that the caller drops
    can be collected, and its finalizer can drain the answer."""

    def __init__(self, conn: "Connection", sql: str, fetch_size: int, timeout: Optional[float]):
        if not isinstance(fetch_size, int) or isinstance(fetch_size, bool) or fetch_size < 1:
            raise ValueError(f"fetch_size must be an int of 1 or more, not {fetch_size!r}")
        if timeout is not None and (isinstance(timeout, bool) or not timeout > 0):
            raise ValueError(f"timeout must be a number above 0 or None, not {timeout!r}")
        self._conn = conn
        self._sql = sql
        self._size = fetch_size
        self._timeout = timeout
        self._waited = 0.0              # the time spent waiting for the server
        self._started = False
        self._finished = False
        self._work: Optional[asyncio.Future] = None
        self._batch: List[Any] = []      # the batch the reader fills
        self._batches: "deque" = deque()  # full batches the caller has not read
        self._rows: "deque" = deque()     # the batch the caller reads
        self._ready = asyncio.Event()     # a batch or the end is there
        self._space = asyncio.Event()     # the caller took a batch
        self._discard = False             # the caller closed early: drop rows
        self._conn_closed = False         # conn.close() ran before the end
        self._progress = 0                # messages read, rows or not
        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._drain_error: Optional[SmartWireError] = None
        self._held_cancel = False      # #1051: see _begin_stop
        self.columns: List[Tuple[str, int]] = []
        self.column_info: List[Column] = []
        self.result: Optional[Result] = None

    # -- the reader side (runs in the work task) --
    async def _push(self, row: List[Any]) -> None:
        if self._discard:
            return
        self._batch.append(row)
        # Hand the batch over when it is full, or when no more bytes wait in
        # the socket buffer: a slow server must not keep rows from the caller.
        if len(self._batch) >= self._size or not getattr(self._conn._r, "_buffer", b""):
            await self._flush()

    async def _flush(self) -> None:
        if not self._batch or self._discard:
            self._batch = []
            return
        self._batches.append(self._batch)
        self._batch = []
        self._ready.set()
        # Backpressure: with two batches waiting, stop reading the socket
        # until the caller takes one. This keeps the memory flat.
        while len(self._batches) >= 2 and not self._discard:
            self._space.clear()
            await self._space.wait()

    def _release(self) -> None:
        """Stop keeping rows and let the reader read on to the 'Z'."""
        self._discard = True
        self._batch = []
        self._batches.clear()
        self._rows.clear()
        self._space.set()

    def _buffered(self) -> int:
        return len(self._batch) + sum(len(b) for b in self._batches) + len(self._rows)

    # -- the caller side --
    async def _start(self) -> None:
        if self._started:
            return
        c = self._conn
        await c._wait_recovery()
        c._check_can_run(self._sql)
        if self._timeout is not None and c._backend_key is None:
            # Review S2 (docs/session-settings.md 9.6.1, as query()): with no
            # cancel key the driver cannot enforce a timeout. Refuse before
            # the send; never run the statement unbounded in silence.
            raise SmartWireError(
                f"a stream timeout is set ({self._timeout:g} s) but the server sent no cancel"
                " key, so the driver cannot enforce it; nothing was sent")
        self._started = True
        self._loop = asyncio.get_running_loop()
        c._busy = True
        c._stream = self
        self._work = work = asyncio.ensure_future(c._exec(self._sql, self))
        c._work = work
        work.add_done_callback(lambda _f: self._ready.set())

    def _dropped(self) -> None:
        """The weakref finalizer of the RowStream: the caller dropped the
        stream before its end (for example a `break` out of a plain
        `async for`). Drain the answer with no cancel, as aclose() does, so
        that the connection does not stay busy for ever."""
        if not self._started or self._finished or self._loop is None:
            return
        _log.warning("smartwire_async: a stream was dropped before its end; reading the rest"
                     " of the answer. Call aclose() or use 'async with'")
        try:
            running = asyncio.get_running_loop()
        except RuntimeError:
            running = None
        if running is self._loop:
            # In the loop thread (the normal case): start the drain now, so
            # that the next call on the connection waits for it.
            self._drop_now()
        elif not self._loop.is_closed():
            self._loop.call_soon_threadsafe(self._drop_now)

    def _drop_now(self) -> None:
        if self._finished:
            return
        if self._work.done():
            try:
                self._end()
            except Exception as e:
                _log.warning("smartwire_async: the dropped stream ended with: %s", e)
            return
        self._begin_stop(cancel=False)

    async def __anext__(self) -> List[Any]:
        await self._start()
        while True:
            if self._conn_closed:
                # Review rule: a close of the connection is never a normal
                # end of the rows.
                raise SmartWireError("the connection was closed before the end of the stream")
            if self._rows:
                return self._rows.popleft()
            if self._finished:
                raise StopAsyncIteration
            self._ready.clear()
            if self._batches:
                self._rows = deque(self._batches.popleft())
                self._space.set()
                continue
            if self._work.done():
                await self._check_cap_cancel()
                self._end()             # raises the error of the statement
                raise StopAsyncIteration
            await self._wait_server()

    async def _wait_server(self) -> None:
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        try:
            if self._timeout is None:
                await self._ready.wait()
            else:
                await asyncio.wait_for(self._ready.wait(), max(self._timeout - self._waited, 0))
        except asyncio.TimeoutError:
            # The server sent nothing for the rest of the time limit. Cancel,
            # drain, and raise; the time between rows never counts (#816).
            c = self._conn
            try:
                # #1051: the reader can still take bytes that are already
                # here. A batch or the end of the answer in that time means
                # that the server answered: no cancel, no timeout. The time
                # and the bytes of each hold add up for the statement, and
                # the cap timer bounds the wall-clock time.
                if not await c._hold_cancel(self._work, self._ready):
                    return
                sent_at = await c._try_cancel(self._work, held=True)
            except asyncio.CancelledError:
                self._begin_stop(cancel=not c._in_tx)
                raise
            if sent_at is None:
                # Review M1 and S2 (9.9.3, as query()): no cancel went out, so
                # the statement runs on and the stream reads on with no
                # limit. A later error of it is never a timeout.
                if not self._work.done():
                    _log.warning("smartwire_async: stream timeout (%g s): the cancel request was"
                                 " not sent, so the statement runs on", self._timeout)
                self._timeout = None
                return
            await asyncio.shield(self._begin_stop(cancel=True, sent_at=sent_at))
            # #1051: the cancel crossed the 'Z' and aborted the open
            # transaction (the drain read the late 'E'). Say so.
            late, c._late_cancel_text = c._late_cancel_text, None
            aborted = ("; the cancel request reached the server after the end of the answer: the"
                       f" server aborted the open transaction (server: {late}); call rollback()"
                       if late is not None else "")
            raise SmartWireError(f"query timeout: the server sent no answer within {self._timeout:g} s;"
                                 " the driver sent a cancel request and read the answer to its end"
                                 + aborted, sqlstate="57014") from None
        except asyncio.CancelledError:
            # The caller's task is cancelled: cancel and drain in the
            # background (outside a transaction), as query() does (#188).
            self._begin_stop(cancel=not self._conn._in_tx)
            raise
        finally:
            self._waited += loop.time() - t0

    async def _check_cap_cancel(self) -> None:
        """#1051: the cap timer sent the cancel of this stream. The answer
        ended: when it ended by itself in a transaction, the cancel can
        have reached the idle session. Read the late 'E' (the transaction
        is then failed) while the connection is still busy, and raise the
        timeout. A cancel answer of the statement is the timeout too."""
        c = self._conn
        if not c._cap_fired:
            return
        await c._wait_cap_send()
        why = (f"query timeout: the stream waited for the server longer than {self._timeout or 0:g} s,"
               f" and the held cancel request went out at the cap of {_LATE_CANCEL_CAP:g} s")
        exc = self._work.exception()
        if exc is None:
            late = await c._read_late_cancel()
            if late is None:
                return       # the cancel came after the end and changed nothing
            self._finished = True
            c._busy = False
            c._work = None
            c._stream = None
            raise SmartWireError(why + "; it reached the server after the end of the answer: the"
                                 f" server aborted the open transaction (server: {late}); call"
                                 " rollback(). The connection is usable", sqlstate="57014",
                                 results=self._work.result())
        text = str(exc)
        if isinstance(exc, SmartWireError) and _is_cancel_answer(text):
            self._finished = True
            c._busy = False
            c._work = None
            c._stream = None
            raise SmartWireError(why + ", which stopped the statement; the connection is usable",
                                 sqlstate="57014", results=exc.results) from exc

    def _end(self) -> None:
        c = self._conn
        self._finished = True
        c._busy = False
        c._work = None
        c._stream = None
        results = self._work.result()     # a server or a network error raises here
        if len(results) > 1:
            raise SmartWireError(
                f"the SQL text has {len(results)} statements and the server ran all of them;"
                " stream() reads one statement: use query_all() for multi-statement SQL",
                results=results)
        self.result = results[0] if results else Result()

    def _begin_stop(self, cancel: bool, sent_at: Optional[float] = None) -> asyncio.Future:
        c = self._conn
        if not cancel:
            # #1051: an early close reads the rest with no cancel (owner
            # decision, #816). A held cancel of an earlier timeout must not
            # go out at the cap during that drain. Remember it: when the
            # drain must end before the 'Z', the held cancel goes out before
            # the socket closes (docs/session-settings.md 9.10.1, last rule).
            self._held_cancel = c._cap_timer is not None
            c._stop_cancel_cap()
        self._finished = True
        self._release()
        if c._recovery is None or c._recovery.done():
            c._recovery = asyncio.ensure_future(self._recover(cancel, sent_at))
        return c._recovery

    async def _recover(self, cancel: bool, sent_at: Optional[float] = None) -> None:
        c = self._conn
        work = self._work
        try:
            if cancel:
                await c._cancel_and_drain(work, sent_at)    # resets _busy and _work
                return
            # An early close: read the rest and drop it. No cancel (owner
            # decision, #816: a cancel would roll back an open transaction),
            # and no close mid-answer (#188) while the server talks. Owner
            # decision: when the server sends no message for drain_timeout
            # seconds (a connection option, 60 s by default), close and
            # raise. The limit starts again at each message, and it also
            # applies before the first message (a long sort). A timer wakes
            # the wait: a check between messages never runs on a silent
            # socket.
            limit = c._drain_timeout
            try:
                while True:
                    seen = self._progress
                    try:
                        await asyncio.wait_for(asyncio.shield(work), limit)
                        break
                    except asyncio.TimeoutError:
                        if self._progress == seen:
                            _log.warning("smartwire_async: the server sent no message for %g s"
                                         " while the closed stream drained; closing the"
                                         " connection", limit)
                            if self._held_cancel:
                                # #1051: the timeout of this stream held a
                                # cancel, and the early close stopped it. A
                                # close while the statement runs restarts NPS
                                # 7.2 (#188), so the held cancel goes out
                                # first, and the answer gets the drain time.
                                self._held_cancel = False
                                if await c._try_cancel(work, held=True) is not None:
                                    with contextlib.suppress(asyncio.TimeoutError, Exception):
                                        await asyncio.wait_for(asyncio.shield(work), _DRAIN_SECONDS)
                                if work.done() and not c._closed:
                                    # The statement ended in step. The error
                                    # below says "closed": keep that true.
                                    c._abandon()
                            work.cancel()      # out of step: _run closes the connection
                            with contextlib.suppress(BaseException):
                                await work
                            # The caller must learn this; a log line only is
                            # a failure that reads as success.
                            self._drain_error = SmartWireError(
                                f"the server sent no message for {limit:g} s (drain_timeout) while"
                                " the closed stream drained: the connection is closed. The server"
                                " may still run the statement, and it rolls back an open"
                                " transaction", sqlstate="08006")
                            break
            except asyncio.CancelledError:
                raise
            except Exception as e:
                _log.info("smartwire_async: the closed stream ended with: %s", e)
            if not c._closed and not c._in_step:
                c._abandon()
        except asyncio.CancelledError:
            work.cancel()
            c._abandon()
            raise
        finally:
            c._busy = False
            c._work = None
            c._stream = None
            if c._close_after_recovery:
                c._abandon()

    async def _stop(self, cancel: bool) -> None:
        await asyncio.shield(self._begin_stop(cancel))

    async def aclose(self) -> None:
        """End the stream. Before its end: read the rest of the answer and
        drop it, with no cancel (see the class text). Safe to call twice."""
        if not self._started or self._work is None:
            self._finished = True
            return
        if self._finished:
            rec = self._conn._recovery
            if rec is not None and not rec.done() and self._conn._stream is self:
                await asyncio.shield(rec)
            self._raise_drain_error()
            return
        if self._work.done():
            # The answer is complete: free the connection. An error that the
            # caller did not read is only logged here.
            try:
                self._end()
            except Exception as e:
                _log.info("smartwire_async: the closed stream ended with: %s", e)
            return
        await self._stop(cancel=False)    # owner decision (#816): never a cancel
        self._raise_drain_error()

    def _raise_drain_error(self) -> None:
        err, self._drain_error = self._drain_error, None
        if err is not None:
            raise err


class RowStream:
    """#816: the rows of one SELECT, read from the socket as the caller
    reads them. Make it with Connection.stream(sql); use it with
    `async with conn.stream(sql) as rows: async for row in rows: ...` or a
    plain `async for row in conn.stream(sql)`.

    Memory stays flat: the driver holds at most three batches of
    fetch_size rows (two queued, one that the caller reads). When the
    caller does not read, the driver stops reading the socket, and TCP
    holds the server back.

    `columns` and `column_info` are set when the first row (or the end)
    arrives. `result` is the statement's Result when the stream ends, with
    the command tag and the notices and no rows.

    timeout (seconds, or None): the limit of the time the caller waits for
    the SERVER. The time the caller spends between two rows does not count.
    When the limit is reached, the driver cancels the statement, drains the
    answer and raises SmartWireError with sqlstate 57014.

    An early close (the end of `async with`, or aclose()) never sends a
    cancel request (owner decision, #816): it reads the rest of the answer
    and drops it. It never closes the socket in the middle of an answer
    (NPS 7.2 restarts, #188). A server that sends no message for
    drain_timeout seconds (a connect() option, 60 s by default; the limit
    starts again at each message and also applies before the first one)
    costs the connection, and aclose() raises SmartWireError with sqlstate
    08006. conn.close() with an open stream
    drains the same way. A cancel of the caller's task (outside a
    transaction) and the query timeout send the cancel request, then drain.

    The connection stays busy until the stream ends or closes. A stream
    that the caller drops (a `break` out of a plain `async for`) drains
    when Python collects it; aclose() or `async with` is the clear way."""

    def __init__(self, conn: "Connection", sql: str, fetch_size: int, timeout: Optional[float]):
        self._core = core = _StreamCore(conn, sql, fetch_size, timeout)
        self._rows_read = 0
        # The finalizer holds the core, never this object (review: a dropped
        # stream must drain, or the connection stays busy for ever).
        weakref.finalize(self, core._dropped)

    @property
    def columns(self) -> List[Tuple[str, int]]:
        return self._core.columns

    @property
    def column_info(self) -> List[Column]:
        return self._core.column_info

    @property
    def result(self) -> Optional[Result]:
        return self._core.result

    @property
    def rownumber(self) -> Optional[int]:
        """The 0-based index of the next row that the caller will read
        (CATALOG-AND-LOAD.md section 6): the number of rows read so far.
        None while the result set is not known: before the first row or the
        end arrives, and for a statement that failed or gave no result set."""
        return self._rows_read if self._core.columns else None

    def _buffered(self) -> int:
        return self._core._buffered()

    async def __aenter__(self) -> "RowStream":
        await self._core._start()
        return self

    async def __aexit__(self, exc_type, exc, tb) -> None:
        core = self._core
        if (exc_type is not None and issubclass(exc_type, asyncio.CancelledError)
                and core._started and not core._finished and not core._conn._in_tx):
            # Live review: the task cancel can land in the caller's own await
            # inside the block, not in the driver's wait. It is still a task
            # cancel: cancel and drain in the background (owner rule), never
            # the plain early close that reads every remaining row.
            core._begin_stop(cancel=True)
            return
        await core.aclose()

    def __aiter__(self) -> "RowStream":
        return self

    async def __anext__(self) -> List[Any]:
        row = await self._core.__anext__()
        self._rows_read += 1
        return row

    async def aclose(self) -> None:
        """End the stream. Before its end: read the rest of the answer and
        drop it, with no cancel. A drain that fails raises SmartWireError
        (sqlstate 08006). Safe to call twice."""
        await self._core.aclose()



def _unload_unlink(path, **kw):
    """#862: a test replaces this to make the removal fail."""
    _os.unlink(path, **kw)


def _same_file(a, b):
    """WINDOWS SAME FILE (7.5 rule 13): True only when two stat results
    name one file. The device of the two names is always compared. An inode
    (file index) of 0 proves nothing, so it never counts as the same file:
    the caller then refuses the file instead of trusting it."""
    if a.st_ino == 0 or b.st_ino == 0:
        return False
    return (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino)


def _created_unload(name, f, st):
    """#862: (name, file, fstat, parent directory fd or None) of an unload
    file that this statement created. The parent fd is opened now and checked
    to hold the same file, so a later removal cannot be redirected by a
    swapped directory component. Without dir_fd (Windows), or when the check
    fails, the fd is None and the removal uses the name."""
    import stat as _stat
    dfd = None
    if _os.stat in _os.supports_dir_fd and _os.unlink in _os.supports_dir_fd:
        try:
            dfd = _os.open(_os.path.dirname(name) or ".", _os.O_RDONLY
                           | getattr(_os, "O_DIRECTORY", 0) | getattr(_os, "O_CLOEXEC", 0))
            now = _os.stat(_os.path.basename(name), dir_fd=dfd, follow_symlinks=False)
            if not _same_file(now, st):
                _os.close(dfd)
                dfd = None
        except OSError:
            if dfd is not None:
                _os.close(dfd)
            dfd = None
    return (name, f, st, dfd)


def _forget_unloads(created):
    """#862: drop the records and close their directory fds."""
    for rec in created:
        if rec[3] is not None:
            try:
                _os.close(rec[3])
            except OSError:
                pass
    del created[:]

class Connection:
    """One NPS connection. One in-flight statement at a time — hold it in a
    pool or open one per task for concurrency."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter,
                 host: str, database: str, user: str):
        self._r = reader
        self._w = writer
        self.host = host
        self.database = database
        self.user = user
        self._dbos: Optional[_Dbos] = None
        # #453: True gives every value as str (the form of 0.3.8 and older).
        self._text_values = False
        # #945: the codec of CHAR, VARCHAR and VARFIXEDCHAR bytes. connect()
        # sets the checked value of char_varchar_encoding; LATIN9 is the
        # encoding that NPS stores.
        self._char_varchar_encoding = _DEFAULT_CHAR_ENCODING
        self._json_encoding = "auto"      # #1063: checked by connect()
        # #656: False refuses an unload to a file that exists and keeps an
        # existing log file; connect(unload_overwrite=True) replaces them.
        self._unload_overwrite = False
        self._unload_timestamp = False   # #656: NAME.YYYYMMDD-HHMMSS
        self._unload_created: list = []   # #862: (name, file, stat) of this statement
        # #577: the session uses 64-bit varlena (set by the handshake).
        self._varlena64 = False
        # (#29) A load whose client file cannot be read: the ERROR frame is
        # sent, then query() reads the server's answer and raises this. The
        # server ends the session, so _closed fails every later call at once.
        self._ext_load_error: Optional[str] = None
        self._closed = False
        # #156: the notices of the last query()/query_all() call, at most 100
        # (the oldest dropped), as cursor.notices in smartwire-python.
        self.notices: List[str] = []
        # #156: transaction state, from the command tags (see _ABORT_STATE).
        self._in_tx = False
        self._tx_failed = False
        # #246: the COMMIT and ROLLBACK tags of the last call. They show what
        # the server did when the link goes down in the middle of an answer.
        self._tx_end_tags = {"COMMIT": 0, "ROLLBACK": 0}
        # #246 review B1: the server answered a COMMIT of the last call with
        # the notice "COMMIT ignored" (it rolled back). Kept on the
        # connection, so that a link lost after the tag, before 'Z', still
        # reads as rolled back and never as committed.
        self._commit_ignored = False
        # #246 review S4: counts _exec calls, so that commit() reads the
        # tags only when its own COMMIT ran (a refused call leaves the tags
        # of an earlier call).
        self._exec_seq = 0
        # #156 (class F): one call at a time. A second task fails fast with
        # "connection busy" BEFORE it writes, so answers never interleave.
        self._busy = False
        # #816: the open RowStream, or None.
        self._stream: Optional["_StreamCore"] = None
        # #156 (class F): True when the stream is at a message boundary with
        # no answer pending: before the first send, and after the 'Z' of the
        # last query was read. Any other end of a call closes the connection.
        self._in_step = True
        # #188: cancel and drain. _work is the task that reads the answer of
        # the running call; _recovery is the task that cancels and drains it
        # after the caller was cancelled. The connection stays busy until
        # _recovery ends.
        self.port = 5480
        self._backend_key: Optional[Tuple[int, int]] = None
        self._work: Optional[asyncio.Future] = None
        self._recovery: Optional[asyncio.Future] = None
        self._rollback_after_recovery = False
        self._close_after_recovery = False
        self._tls = False
        self._cancel_tls_warned = False
        # #188: the cancel dials the CONNECTED peer address, never a new DNS
        # lookup of the host name (unbounded, and round-robin DNS can reach
        # another server).
        self._peer = writer.get_extra_info("peername")
        self.cancels_sent = 0    # counts only cancel requests really sent

    # #292: the guard of a failed load (see _start_load_guard). Class
    # defaults, so that a Connection built without __init__ (a test) works.
    _load_guard: Optional["_LoadGuard"] = None
    _exec_seq = 0
    _closed = False
    _in_step = True
    _backend_key: Optional[Tuple[int, int]] = None
    _stream: Optional["_StreamCore"] = None
    # #816: the no-message limit of a drain after an early stream end.
    _drain_timeout = 60.0
    # #978: the query_timeout (seconds, 0 = no limit) and where it comes
    # from. connect() sets them from the session setting query_timeout; the
    # pool puts them back on release.
    _query_timeout = 0.0
    _query_timeout_source = "connection.query_timeout"
    _session_query_timeout: Tuple[float, str] = (0.0, "connection.query_timeout")
    # #1051: the state of a held cancel (see _hold_cancel). Class defaults,
    # so that a Connection built without __init__ (a test) works.
    # _rx_bytes: the bytes that the reader took from the stream reader.
    # _stmt_sent: the SQL text of the current statement went out.
    # _stmt_cancel_sent: a cancel request went out during the current (or
    #   the last) statement; a late answer of it can follow the 'Z'.
    # _hold_spent, _hold_bytes: the time and the bytes of the holds of the
    #   current statement (one statement can hold more than once: a stream).
    # _ext_sending: an external-table load sends a file; the reader does
    #   not read then.
    # _late_cancel_text: the server text of a late cancel answer that the
    #   drain of the current statement read.
    _rx_bytes = 0
    _stmt_sent = False
    _stmt_cancel_sent = False
    _hold_spent = 0.0
    _hold_bytes = 0
    _ext_sending = False
    _late_cancel_text: Optional[str] = None
    # CATALOG-AND-LOAD.md section 7: during a statement of the load helper
    # (smartwire_async.load), the server may read only the helper's own
    # temporary file and write its log files only into the directory of
    # that file. _ext_expect() sets these; _ext_expect_end() clears them.
    _ext_expected_load: Optional[str] = None
    _ext_expected_dir: Optional[str] = None
    _ext_expected_served = False
    _ext_expected_token: Optional[object] = None
    # _late_unread: a cancel request went out and nothing has waited for its
    #   late answer yet (see _absorb_late_cancel).
    _late_unread = False
    # The pool rule: _pooled is set by Pool for its connections;
    # _session_dirty means that a statement changed the session (or
    # mark_session_dirty() was called), so release() closes the connection.
    _pooled = False
    _session_dirty = False
    # True inside `async with conn.transaction()`: only the end of the block
    # commits or rolls back.
    _tx_block = False
    # _cap_timer: the timer of the wall-clock cap; _cap_send: the task of
    # the cancel that the cap sent; _cap_fired: the cap sent the cancel of
    # the current statement (a stream then raises 57014).
    _cap_timer: Optional[asyncio.TimerHandle] = None
    _cap_send: Optional[asyncio.Future] = None
    _cap_fired = False

    @property
    def query_timeout(self) -> float:
        """#978: the limit in seconds of one call of query(), query_all(),
        execute() and query_params(), of each set of executemany(), and the
        default timeout of stream(). The limit covers the whole SQL text of
        the call, also when it has more than one statement. 0 means no
        limit. The session setting query_timeout (docs/session-settings.md)
        gives the value at connect; set this attribute to change it. A call
        that runs longer is cancelled with the NPS CancelRequest, its answer
        is read to its end, and the call raises SmartWireError (sqlstate
        57014). The connection stays usable. When the CancelRequest cannot
        be sent, the statement runs on, and the call gives its own result
        or error, never 57014. SQL text with BEGIN, COMMIT, ROLLBACK,
        ABORT, END or START is never timed out: a cancel there would leave
        the outcome of the transaction unknown."""
        return self._query_timeout

    @query_timeout.setter
    def query_timeout(self, value) -> None:
        self._query_timeout = _check_query_timeout(value, "connection.query_timeout")
        self._query_timeout_source = "connection.query_timeout"

    @property
    def in_transaction(self) -> bool:
        """True while a transaction (BEGIN) is open on the server."""
        return self._in_tx

    @property
    def transaction_failed(self) -> bool:
        """True when a statement of the open transaction failed: only
        ROLLBACK can run until the transaction ends."""
        return self._tx_failed

    # ---- transport (message envelope is BIG-endian) ------------------------

    async def _send(self, payload: bytes) -> None:
        # wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
        self._w.write(struct.pack(">i", len(payload) + 4) + payload)
        await self._drain()

    async def _drain(self) -> None:
        """Flush the written bytes. Every send on the session socket must
        use this, never self._w.drain() directly."""
        try:
            await self._w.drain()
        except ConnectionError as e:
            # #744: the server or the network reset the link before or during
            # the send (an appliance restart, a firewall). The client closed
            # nothing. Same handling as a reset during a read.
            self._abandon(peer_closed=True)
            raise SmartWireError(f"connection lost while sending: {e}") from e

    async def _read_n(self, n: int) -> bytes:
        try:
            data = await self._r.readexactly(n)
            self._rx_bytes += n    # #1051: a held cancel measures the progress of the reader
            return data
        except asyncio.IncompleteReadError as e:
            # #288: the server or the network closed the link. Pass that
            # cause, so the log does not blame the client for the close.
            self._abandon(peer_closed=True)    # #156: the server is gone; fail later calls at once
            raise SmartWireError("connection closed mid-message") from e
        except ConnectionError as e:
            # #744: a TCP reset (an appliance restart, a firewall) is also a
            # close by the server or the network, not by the client. Raise
            # the driver's error class, so that the caller's SmartWireError
            # handler catches it, and log the real cause.
            self._abandon(peer_closed=True)
            raise SmartWireError(f"connection lost mid-message: {e}") from e

    async def _read_byte(self) -> int:
        return (await self._read_n(1))[0]

    def _abandon(self, peer_closed: bool = False) -> None:
        """#156 (class F): the stream is out of step. Close the connection so
        that no later call reads the rest of this answer as its own. The
        server rolls back an open transaction when the connection closes.
        peer_closed=True: the server or the network closed the link (#288)."""
        if not getattr(self, "_in_step", True) and not getattr(self, "_closed", False):
            if peer_closed:
                # #288: the client closed nothing. Name the real cause, not
                # the NPS 7.2 restart that only a client close causes.
                _log.warning("smartwire_async: the server closed the connection to %s during a"
                             " query; the connection is closed", self.host)
            else:
                # #188: NPS 7.2 aborts the backend and restarts the system when a
                # socket closes while a query runs. Say so in the log.
                _log.warning("smartwire_async: closing the connection to %s while a query still runs"
                             " (NPS 7.2 restarts in this case); call 'await conn.close()' before the"
                             " event loop ends", self.host)
        self._closed = True
        self._in_tx = self._tx_failed = False
        self._ext_refused = None
        try:
            self._w.close()
        except Exception as e:   # the transport is already broken
            print(f"smartwire_async: closing a broken connection failed: {e!r}", file=_sys.stderr)

    async def _malformed(self, msg: str):
        """The stream is in an unknown state: close the connection and raise."""
        self._abandon()        # #156: later calls fail at once, never read stale data
        raise SmartWireError("malformed server message: " + msg + "; the connection is closed")

    async def _read_ext_cname(self) -> bytearray:
        """#123: a NUL-terminated external-table file name, capped at
        _MAX_EXT_NAME bytes (as #95 and #115)."""
        name = bytearray()
        while (b := await self._read_byte()) != 0:
            if len(name) >= _MAX_EXT_NAME - 1:
                await self._malformed(f"external table file name of {_MAX_EXT_NAME} bytes or more")
            name.append(b)
        return name

    async def _read_i32(self) -> int:
        return struct.unpack(">i", await self._read_n(4))[0]

    async def _read_body(self) -> bytes:
        return await self._read_n(await self._read_i32())

    async def _read_error_body(self) -> str:
        """The text after a handshake or login 'E' (#273). NPS sends it in
        three forms (live NPS 7.2 and 11.2):
          bare:        text up to a NUL, with no length (a bad password);
          framed:      a 4-byte marker (0x00000000 or 0xFFFFFFFF), an int32
                       length, the text (a wrong database name);
          length-only: an int32 length, the text.
        The old readers took one form for all. The login loop read 500 bytes
        and split at the first NUL: the framed form starts with the zero
        marker, so the reason was empty. The other sites read a length: bare
        text gave a garbage length and a blocked read. Text never starts with
        0x00 or 0xFF (0xFF is never valid UTF-8), and a length always starts
        with 0x00, so the first byte decides. The reader never reads past the
        frame. ONE deadline (_HS_ERROR_SECONDS) bounds the whole read, so a
        silent server cannot block the caller."""
        text = bytearray()
        problem = ""
        try:
            await asyncio.wait_for(self._read_error_parts(text), _HS_ERROR_SECONDS)
        except asyncio.TimeoutError:
            problem = f" (the server sent no more within {_HS_ERROR_SECONDS:g} s)"
        except _HsErrorLength as e:
            problem = f" ({e})"
        except (asyncio.IncompleteReadError, ConnectionError):
            pass                       # closed inside or after the text: keep what came
        why = bytes(text).split(b"\0")[0].decode("utf-8", "replace")
        why = why.splitlines()[0].strip() if why.strip() else ""
        # An empty text must still say that the server gave no reason.
        return (why or "the server gave no reason") + problem

    async def _read_error_parts(self, text: bytearray) -> None:
        r = self._r
        first = await r.readexactly(1)
        if first[0] not in (0x00, 0xFF):
            # bare: one byte at a time, so no byte after the NUL is read
            text += first
            while len(text) < _HS_ERROR_MAX:
                b = await r.readexactly(1)
                if b == b"\0":
                    return
                text += b
            return
        head = first + await r.readexactly(3)
        length = struct.unpack(">i", head)[0]
        if length in (0, -1):
            # A marker, then the length; or a length-only text of length 0.
            # The server ends the session after a handshake error, so a close
            # here is the length-0 form: no text.
            try:
                length = struct.unpack(">i", await r.readexactly(4))[0]
            except asyncio.IncompleteReadError as e:
                if e.partial:
                    raise
                return
        if length < 0 or length > _HS_ERROR_LEN_MAX:
            raise _HsErrorLength("the error message length is out of range")
        want = min(length, _HS_ERROR_MAX)
        # Chunks, not readexactly: when the deadline ends the read, the part
        # that came stays in `text`.
        while len(text) < want:
            chunk = await r.read(want - len(text))
            if not chunk:
                return                 # closed inside the text: keep what came
            text += chunk

    async def _expect_n(self, step: str) -> None:
        r = await self._read_byte()
        if r == ord("E"):
            msg = await self._read_error_body()
            raise SmartWireError(f"{step}: authentication failed: {msg} (frame 'E')")
        if r != ord("N"):
            raise SmartWireError(f"{step}: expected 'N' got 0x{r:02x}")

    # ---- Kerberos ------------------------------------------------------------
    # ★ THE TWO LENGTH CONVENTIONS. In the sendauth exchange below, each
    # int32 length counts ONLY the bytes that follow it. Every other
    # message on this socket (_send, and the GSS token framing in
    # _kerberos_gss) uses a length that INCLUDES its own four bytes.
    # Confusing the two corrupts every length in the sendauth exchange
    # and hangs the server waiting for bytes that never arrive — kept as
    # two separate tiny helpers rather than one "clever" shared one so
    # that mistake can't happen by accident.

    async def _write_lp(self, payload: bytes) -> None:
        self._w.write(struct.pack(">i", len(payload)) + payload)
        await self._drain()

    async def _read_lp(self) -> bytes:
        n = await self._read_i32()
        if n < 0 or n > (1 << 20):
            raise SmartWireError(f"Kerberos: implausible field length {n} from server")
        return await self._read_n(n) if n else b""

    async def _kerberos_sendauth(self) -> None:
        """AUTH_REQ_KRB5 (code 2) — the legacy krb5_sendauth exchange this
        driver actually takes. Idiomatic port of smartwire.c's
        krb_auth_sendauth, byte-for-byte identical on the wire; see that
        function's comments for the full narrative. Everything
        Kerberos-side that can fail happens before the first byte goes
        out, so a failure here never leaves a half-written token on the
        wire."""
        ctx = _kerberos.Context(self.host)
        try:
            token, _complete = ctx.step(b"")
            ap_req = _kerberos.strip_gss(token)

            # Two SEPARATE length-prefixed fields, not one blob, both
            # carrying their trailing NUL inside the counted length (19
            # and 8) — exactly what MIT's krb5_sendauth() puts on the wire.
            await self._write_lp(b"KRB5_SENDAUTH_V1.0\x00")
            await self._write_lp(b"netezza\x00")

            # ★ ONE ACK BYTE, easy to miss: the server answers the two
            # strings with a single byte (0 = accepted) before it will
            # even look at the AP-REQ. Skip it and every later read is one
            # byte out of phase — a nonsense AP-REP length, then a hang.
            ack = await self._read_byte()
            if ack != 0:
                raise SmartWireError(
                    "Kerberos: server rejected the sendauth handshake "
                    f"(ack byte 0x{ack:02x}) — the appliance may not have "
                    "Kerberos enabled for this database/user")

            await self._write_lp(ap_req)

            status = await self._read_i32()
            if status != 0:
                raise SmartWireError(
                    f"Kerberos: appliance rejected the AP-REQ (status {status}) "
                    "— the ticket is for the wrong service principal, or the "
                    "appliance's keytab does not match the KDC")

            ap_rep = await self._read_lp()
            if not ap_rep or ap_rep[0] != 0x6f:
                got = f"{len(ap_rep)} bytes starting 0x{ap_rep[0]:02x}" if ap_rep else "0 bytes"
                raise SmartWireError(
                    f"Kerberos: expected a bare AP-REP (tag 0x6f), got {got}")

            # Complete mutual auth. A failure is FATAL (#42): a rogue
            # acceptor never validates the AP-REQ and can send any blob
            # tagged 0x6f, so only a verified AP-REP authenticates the server.
            try:
                _tok, complete = ctx.step(_kerberos.wrap_gss(ap_rep))
                _kerberos.require_mutual(complete, ctx.ret_flags,
                                         "the sendauth AP-REP")
            except _kerberos.KerberosError as e:
                raise SmartWireError(str(e)) from e
        finally:
            ctx.close()

    async def _kerberos_gss(self) -> None:
        """AUTH_REQ_GSS (code 7) — PostgreSQL-style GSS-API exchange.
        Not the path this driver takes today (CLIENT_TYPE_ODBC gets code
        2 on NPS 7.2) but implemented so a differently configured
        appliance offering it still authenticates. Tokens travel in
        NORMAL message framing (length includes itself); server reply
        tokens come back [int32 len][token] with the length EXCLUDING
        itself, after an 'R' + AUTH_GSS_CONTINUE header."""
        ctx = _kerberos.Context(self.host)
        try:
            token, _complete = ctx.step(b"")
            await self._send(token)
            while True:
                tag = await self._read_byte()
                if tag == ord("E"):
                    msg = await self._read_error_body()
                    raise SmartWireError(f"GSS auth: authentication failed: {msg} (frame 'E')")
                if tag != ord("R"):
                    raise SmartWireError(
                        f"GSS auth: expected 'R' continuation, got 0x{tag:02x}")
                code = await self._read_i32()
                if code == _AUTH_OK:
                    # AUTH_OK counts only after a complete, mutually
                    # authenticated context (#42).
                    try:
                        _kerberos.require_mutual(
                            _complete, getattr(ctx, "ret_flags", 0),
                            "the GSS exchange")
                    except _kerberos.KerberosError as e:
                        raise SmartWireError(str(e)) from e
                    return
                if code != _AUTH_GSS_CONTINUE:
                    raise SmartWireError(
                        f"GSS auth: unexpected auth code {code} (expected 8 or 0)")
                token_in = await self._read_lp()
                token_out, _complete = ctx.step(token_in)
                if token_out:
                    await self._send(token_out)
        finally:
            ctx.close()

    # ---- public API ---------------------------------------------------------

    async def query(self, sql: str) -> Result:
        """Run ONE SQL statement. Row-returning statements fill columns/rows;
        DDL/DML set update_count. Raises SmartWireError on server error (the
        connection remains usable — the driver drains to ready).

        #156: SQL text with more than one statement raises SmartWireError
        (the server has run all of them; e.results holds every result).
        Use query_all() for multi-statement SQL."""
        results = await self.query_all(sql)
        if len(results) > 1:
            raise SmartWireError(
                f"the SQL text has {len(results)} statements and the server ran all of them;"
                " query() returns one result: use query_all() for multi-statement SQL",
                results=results)
        return results[0] if results else Result()

    async def query_all(self, sql: str) -> List[Result]:
        """Run SQL text with one or more statements. Returns one Result per
        statement, in order (#156). Comment-only SQL returns []. On a server
        error in statement k, SmartWireError.results holds the results of
        the statements before k; the server does not run the rest."""
        # #188: a call cancelled before this one may still drain its answer.
        # Wait for it (at most about _DRAIN_SECONDS), then run.
        await self._wait_recovery()
        self._check_can_run(sql)
        limit = self._statement_timeout(sql)
        self._busy = True
        # #188: the answer is read in its own task. When the caller is
        # cancelled (asyncio.CancelledError, also the timeout of
        # asyncio.wait_for), the caller gets the cancel AT ONCE, and the task
        # goes on reading while _cancel_and_drain sends the CancelRequest.
        work = asyncio.ensure_future(self._exec(sql))
        self._work = work
        handed_over = False
        try:
            if not limit:
                return await asyncio.shield(work)
            try:
                return await asyncio.wait_for(asyncio.shield(work), limit)
            except asyncio.TimeoutError:
                pass
            # #978: query_timeout. Cancel and read the answer to its end
            # (#188: never a close mid-query), then raise. The caller waits
            # for the drain, so the connection is free when the error comes.
            sent_at = await self._try_cancel(work)
            if sent_at is None:
                # #1051: the reader read the 'Z' while the cancel was held.
                # The answer is complete and the session is idle: a cancel
                # now would abort an open transaction. Give the answer.
                # Review M1 (docs/session-settings.md 9.9.3 and 9.10 step 3,
                # as smartwire-python): no cancel went out, so no drain
                # deadline starts. A close at a deadline would close the
                # socket mid-query, and NPS 7.2 restarts. The statement
                # runs on; its result or its own error is the answer, never
                # a timeout (57014).
                if not work.done():
                    _log.warning("smartwire_async: query_timeout (%g s): the cancel request was"
                                 " not sent, so the statement runs on", limit)
                return await asyncio.shield(work)
            handed_over = True
            self._recovery = asyncio.ensure_future(self._cancel_and_drain(work, sent_at))
            await asyncio.shield(self._recovery)
            return self._timed_out(work, limit)
        except asyncio.CancelledError:
            if not handed_over and not work.done():
                handed_over = True
                self._recovery = asyncio.ensure_future(self._cancel_and_drain(work))
            elif work.done() and not work.cancelled():
                work.exception()   # the answer came in the same step; mark it read
            raise
        finally:
            if not handed_over:
                self._busy = False
                self._work = None

    def _statement_timeout(self, sql: str) -> float:
        """#978: the query_timeout of this SQL text, or 0. Text with
        transaction control is never timed out (see query_timeout). With no
        cancel key, a timeout cannot be enforced: refuse before the send
        (docs/session-settings.md 9.6.1), never run the statement unbounded
        in silence."""
        limit = self._query_timeout
        if not limit or _has_tx_control(sql):
            return 0
        if self._backend_key is None:
            raise SmartWireError(
                f"query_timeout is set ({limit:g} s, from {self._query_timeout_source}) but the"
                " server sent no cancel key, so the driver cannot enforce it; nothing was sent")
        return limit

    def _timed_out(self, work: asyncio.Future, limit: float) -> List[Result]:
        """#978: the outcome of a statement after its query_timeout, a
        cancel request that was really sent, and the drain. query_all()
        calls this only after a sent cancel (review M1 and N1): without one
        the statement runs on, and its answer is never a timeout. A
        statement that ended by itself during the cancel returns its
        results: it ran to its end. A server error that is not the cancel
        stays that error."""
        why = (f"query timeout: the statement ran longer than {limit:g} s (query_timeout, from"
               f" {self._query_timeout_source}); the driver sent a cancel request")
        if work.cancelled():
            raise SmartWireError(why + ", and the answer did not end in time, so the connection"
                                 " is closed", sqlstate="57014")
        exc = work.exception()
        if exc is None:
            late, self._late_cancel_text = self._late_cancel_text, None
            if late is not None:
                # #1051: the statement ended by itself, but the cancel went
                # out at the same time and reached the idle session: NPS
                # aborted the open transaction. Its work is lost, so the
                # call must fail; the rows must never read as a success.
                raise SmartWireError(
                    why + "; the statement ended at the same time, and the cancel request reached"
                    f" the server after the end: the server aborted the open transaction"
                    f" (server: {late}); call rollback(). The connection is usable",
                    sqlstate="57014", results=work.result())
            return work.result()
        text = str(exc)
        # The answer to a cancel (as smartwire-python #572 and .NET #440):
        # "Query was cancelled" (NPS 7.2), "Current transaction block is
        # aborted" (NZPLSQL, section 9.10) and "Transaction rolled back by
        # client" (NPS 11.2, measured live for #978). The last text also
        # ends a failed external-table load: that is why only a sent cancel
        # may read these texts as a cancel (see _CANCEL_ANSWERS).
        if isinstance(exc, SmartWireError) and _is_cancel_answer(text):
            raise SmartWireError(why + ", which stopped it; the connection is usable",
                                 sqlstate="57014", results=exc.results) from exc
        raise exc

    def _check_can_run(self, sql: str) -> None:
        """The checks before a statement is sent (query_all and stream)."""
        if self._closed:                                   # (#29)
            self.notices = []  # #156: no stale notices from an earlier call
            raise SmartWireError("connection closed")
        if self._busy:
            # #156 (class F): the protocol has one answer in flight. Refuse
            # before the write, and leave the running call's state alone.
            if self._stream is not None:
                raise SmartWireError("connection busy: a stream is open on this connection; read"
                                     " it to its end or close it (aclose() or 'async with') first")
            raise SmartWireError("connection busy: another task is running a statement on this"
                                 " connection; use one connection per task")
        self.notices = []      # #156: also when the call is refused below
        # #156: empty or blank SQL is refused here and never sent. Nothing
        # can run, and the caller almost always has a bug upstream.
        if not sql or not sql.strip():
            raise SmartWireError("empty SQL: the statement text is empty or blank; nothing was sent")
        # #488: the driver sets DateStyle ISO at connect and reads ISO date
        # text only. Refuse SET DATESTYLE before the send.
        if not getattr(self, "_own_datestyle", False) and _sets_datestyle(sql):
            raise SmartWireError(_DATESTYLE_REFUSED)

    def stream(self, sql: str, params: Optional[Sequence] = None, *, fetch_size: int = 1000,
               timeout: Optional[float] = None) -> "RowStream":
        """#816: run ONE SELECT and give its rows as the caller reads them,
        with flat memory. query() and query_all() keep the whole result.
        See RowStream for the close, cancel and timeout rules. #978: with
        timeout None, the query_timeout of the connection applies (0: none).

        #978: `params` (a list or tuple) binds the '?' placeholders of `sql`
        exactly as query_params() does. A bad parameter raises here, and
        nothing is sent. Before, a caller had to call the private
        _render_params()."""
        if params is not None:
            if isinstance(params, (str, bytes, bytearray)) or not isinstance(params, Sequence):
                raise SmartWireError("stream(): params must be a sequence (list or tuple) of"
                                     f" values, not {type(params).__name__}; nothing was sent")
            sql = _render_params(sql, params)
        if timeout is None and self._query_timeout:
            timeout = self._query_timeout
        return RowStream(self, sql, fetch_size, timeout)

    async def _exec(self, sql: str, stream: Optional["_StreamCore"] = None,
                    own_tx_end: bool = False) -> List[Result]:
        """The transaction gate and one simple query. The caller holds _busy.
        own_tx_end=True: the driver's own ROLLBACK (after a cancel), never
        a statement of the caller."""
        # #1051: a cancel of the last statement can have reached the idle
        # session after its 'Z'. Read that late answer first: it aborted an
        # open transaction, so the gate below must see the failed state
        # (commit() then rolls back and raises; it never reports a commit).
        if self._pooled and not self._session_dirty and _changes_session(sql):
            # Before the send: the statement can change the session also
            # when the call is cancelled or its answer fails.
            self._session_dirty = True
        if self._tx_block and not own_tx_end and _ends_transaction(sql):
            # TRANSACTION GUARD RULE (review of go #1113): the guard is for
            # the caller's SQL only. The driver's own COMMIT and ROLLBACK
            # (block end, commit(), rollback(), the ROLLBACK after a cancel
            # or a timeout) never pass through it; a refused own ROLLBACK
            # left the transaction open and the connection was lost.
            # Only the end of conn.transaction() ends its transaction. A
            # COMMIT or ROLLBACK in the text would end it in the middle, and
            # the rest of the block would run in a transaction that the
            # caller did not ask for. Nothing is sent.
            raise SmartWireError("COMMIT or ROLLBACK in the SQL text inside conn.transaction():"
                                 " the block commits or rolls back at its end", sqlstate="25001")
        await self._absorb_late_cancel()
        self._stmt_cancel_sent = self._stmt_sent = self._cap_fired = False
        self._hold_spent, self._hold_bytes = 0.0, 0
        self._late_cancel_text = None
        self._late_unread = False
        self._tx_end_tags = {"COMMIT": 0, "ROLLBACK": 0}
        self._commit_ignored = False
        self._exec_seq += 1
        if self._tx_failed:
            # #156: the server would ignore the statement (*ABORT STATE*),
            # and a COMMIT would roll back. Send nothing that can read as
            # success.
            kw = _first_keyword(sql)
            if kw == "COMMIT":
                await self._run("ROLLBACK")
                raise TransactionRolledBackError(_TX_ROLLED_BACK + "; the driver sent ROLLBACK", sqlstate="40000")
            if kw != "ROLLBACK":
                raise SmartWireError(_TX_ABORTED, sqlstate="25P02")
        commits, rollbacks = _tx_end_statements(sql)
        if not commits:
            return await self._run(sql, stream)
        return await self._run_commit_text(sql, commits, rollbacks, stream)

    async def _run_commit_text(self, sql: str, commits: int, rollbacks: int,
                               stream: Optional["_StreamCore"] = None) -> List[Result]:
        """#246: SQL text with a COMMIT statement (COMMIT, COMMIT WORK, END)
        gets the checks of commit(). The server answers each COMMIT or
        ROLLBACK statement with one tag COMMIT or ROLLBACK. When the answer
        has more ROLLBACK tags than the text has ROLLBACK statements, the
        server answered a COMMIT with ROLLBACK (a server-side abort that the
        driver did not see): the transaction is rolled back, so raise
        sqlstate 40000. When the link is lost before every COMMIT and
        ROLLBACK statement got its tag, the server may have committed:
        raise CommitOutcomeUnknownError (08007), and send nothing more.

        One COMMIT statement whose tag COMMIT arrived before the link was
        lost is committed: log a WARNING and return (review S1).
        Multi-statement text keeps the raise: statements after the COMMIT
        may not have run.

        A procedure body (CREATE PROCEDURE ... END; END_PROC) counts its END
        as a COMMIT statement. That is harmless: the server sends no
        COMMIT or ROLLBACK tag for it, so only the class of a lost-link
        error changes (08007 in place of the plain error)."""
        try:
            results = await self._run(sql, stream)
        except asyncio.CancelledError:
            raise
        except Exception as e:
            # #817: only a driver code, never a code mapped from server text.
            if isinstance(e, SmartWireError) and e.sqlstate_source is None \
                    and e.sqlstate in ("40000", "08007"):
                raise
            done = getattr(e, "results", None)
            tags = self._tx_end_tags
            if self._commit_ignored:
                # Review B1: the notice "COMMIT ignored" came with the tag
                # COMMIT, then the link failed before 'Z'. The server rolled
                # back; the tag COMMIT must not read as committed.
                raise TransactionRolledBackError(_TX_ROLLED_BACK + " (the server ignored COMMIT), then the"
                                     f" answer failed ({e})", sqlstate="40000", results=done) from e
            if (commits == 1 and rollbacks == 0 and tags["COMMIT"] == 1 and tags["ROLLBACK"] == 0
                    and _statement_count(sql) == 1):
                _log.warning("smartwire_async: COMMIT in the SQL text was committed, then the"
                             " answer failed: %r", e)
                return done or [Result(command_tag="COMMIT")]
            if tags["ROLLBACK"] > rollbacks:
                raise TransactionRolledBackError(f"COMMIT was answered with ROLLBACK, then the statement failed"
                                     f" ({e}): the transaction is rolled back, not committed",
                                     sqlstate="40000", results=done) from e
            if (self._closed or _link_lost(e)) and tags["COMMIT"] + tags["ROLLBACK"] < commits + rollbacks:
                _log.warning("smartwire_async: the connection to %s was lost during COMMIT (%r):"
                             " the commit outcome is unknown", self.host, e)
                if not self._closed:
                    self._abandon()   # an OSError: the socket is dead
                raise CommitOutcomeUnknownError(_COMMIT_UNKNOWN.format(e), results=done) from e
            raise
        if self._tx_end_tags["ROLLBACK"] > rollbacks:
            raise TransactionRolledBackError("COMMIT was answered with ROLLBACK: the transaction is rolled back,"
                                 " not committed", sqlstate="40000", results=results)
        return results

    # ---- cancel and drain (#188) --------------------------------------------

    async def _wait_recovery(self) -> None:
        rec = self._recovery
        if rec is not None and not rec.done():
            await asyncio.shield(rec)   # a cancel of THIS waiter leaves the drain running

    async def _send_cancel(self) -> None:
        """The NPS CancelRequest (docs/session-settings.md section 7): a new
        plaintext TCP connection to the same host and port, 16 bytes: int32
        16, int32 80877102, int32 pid, int32 key. The server sends no reply.
        Measured on NPS 7.2 and 11.2: the running statement fails with
        "Query was cancelled." within about 10 ms, and the session stays
        usable."""
        pid, key = self._backend_key
        if self._tls and not self._cancel_tls_warned:
            self._cancel_tls_warned = True
            _log.warning("smartwire_async: the cancel request of a TLS session goes in plaintext"
                         " (NPS has no TLS on a cancel socket); an observer can learn the cancel"
                         " key of this session, not its data")
        loop = asyncio.get_running_loop()
        deadline = loop.time() + _CANCEL_CONNECT_SECONDS
        peer = self._peer
        addr, port = (peer[0], peer[1]) if peer else (self.host, self.port)
        r, w = await asyncio.wait_for(asyncio.open_connection(addr, port),
                                      _CANCEL_CONNECT_SECONDS)
        try:
            # #1051: from this write on, the server can apply the cancel.
            # A late answer of it can follow the 'Z' of the statement.
            self._stmt_cancel_sent = self._late_unread = True
            w.write(struct.pack(">iiii", 16, _CANCEL_REQUEST_CODE, pid, key))
            await w.drain()
            self.cancels_sent += 1
            # Read the cancel socket to its end, as libpq does: the server
            # closes it when it has applied the cancel. Without this wait a
            # late cancel can stop the NEXT statement of this session.
            try:
                await asyncio.wait_for(r.read(), max(deadline - loop.time(), 0.1))
            except asyncio.TimeoutError:
                _log.warning("smartwire_async: the server did not close the cancel socket within"
                             " %.0f s", _CANCEL_CONNECT_SECONDS)
        finally:
            w.close()

    async def _try_cancel(self, work: asyncio.Future, held: bool = False) -> Optional[float]:
        """Send one CancelRequest for `work`. Return the loop time at the
        start of a send that went out, or None when no cancel went out (the
        statement has ended, the server sent no cancel key, or the send
        failed). Review M1: only a sent cancel may start a drain deadline
        (docs/session-settings.md 9.9.3 and 9.10 step 3).

        #1051: the cancel waits in _hold_cancel first (held=True: the
        caller did the hold). When the reader reads the 'Z' in that time,
        no cancel goes out."""
        if work.done():
            return None
        if self._backend_key is None:
            _log.warning("smartwire_async: no BackendKeyData from the server, so no cancel"
                         " request; reading the answer to its end instead")
            return None
        cap = self._cap_send
        if cap is not None and cap is not asyncio.current_task():
            # #1051: the cap timer sent (or sends now) a cancel for this
            # statement. Use that send once; a second send could arrive
            # after the 'Z'.
            self._cap_send = None
            sent = await asyncio.shield(cap)
            if sent is not None:
                return sent
        if not held and not await self._hold_cancel(work):
            return None
        if work.done() or self._answer_read():
            return None
        started = asyncio.get_running_loop().time()
        try:
            await self._send_cancel()
        except Exception as e:
            _log.warning("smartwire_async: the cancel request was not sent: %r", e)
            return None
        return started

    # ---- the held cancel (#1051) ---------------------------------------------
    # A timeout or a task cancel can come while the complete answer, 'Z'
    # included, is already on the socket or in the stream reader buffer, and
    # the reader has not read it yet (a large answer: the reader decodes
    # slower than the network delivers). The server session is then idle. A
    # cancel request that reaches an idle session in a transaction makes NPS
    # 11.2 abort the transaction and send 'E' and 'Z' after the 'Z' of the
    # answer (measured). The caller saw success, and the next statement or
    # COMMIT failed, or the #739 check closed the connection.
    #
    # In asyncio the reader is the task that awaits the stream reader. It
    # waits on the server when it awaits a read and the event loop has no
    # more bytes for it. So: the cancel goes out at once when the reader
    # waits on the server, when a cancel already went out for the statement,
    # or while an external-table load sends a file. Else the cancel waits
    # while the reader takes the bytes that are already here, and goes out at
    # the first of: a probe window brings no new byte; the hold bounds
    # (_LATE_CANCEL_MAX_BYTES, _LATE_CANCEL_MAX_READ); the wall-clock cap
    # (_LATE_CANCEL_CAP, a timer, so that an idle caller of a stream is
    # covered too). The 'Z' voids the held cancel. A small race stays, as in
    # every PostgreSQL client: the 'Z' and the cancel can cross. Then the
    # driver reads the late 'E' (see _read_late_cancel).

    def _rx_total(self) -> int:
        """#1051: the bytes that the transport gave to the stream reader so
        far: the bytes that the reader took plus the bytes that wait."""
        return self._rx_bytes + len(getattr(self._r, "_buffer", b"") or b"")

    def _reader_waits(self) -> bool:
        """#1051: the reader awaits a read and the buffer has too few bytes."""
        waiter = getattr(self._r, "_waiter", None)
        return waiter is not None and not waiter.done()

    def _answer_read(self) -> bool:
        """#1051: the reader read the 'Z' of the current statement."""
        return self._stmt_sent and self._in_step

    async def _hold_cancel(self, work: asyncio.Future,
                           until: Optional[asyncio.Event] = None) -> bool:
        """#1051: hold the cancel of `work` while the reader takes the bytes
        that are already here. Returns True when the cancel must go out now,
        False when the reader read the 'Z' (or `until` is set: a stream got
        a batch, so the server answered). See the rule above."""
        if work.done() or self._answer_read():
            return False
        if self._stmt_cancel_sent or self._ext_sending:
            return True
        loop = asyncio.get_running_loop()
        self._start_cancel_cap(work)

        def ended() -> bool:
            return (work.done() or self._answer_read()
                    or (until is not None and until.is_set()))

        seen = self._rx_total()
        if self._reader_waits():
            # The event loop can have bytes for the reader that it has not
            # given yet. Two loop steps poll the socket and feed them.
            for _ in range(2):
                await asyncio.sleep(0)
            if ended():
                return False
            if self._rx_total() == seen and self._reader_waits():
                return True    # the reader waits on the server: the statement runs
        _log.info("smartwire_async: the cancel request waits while the driver reads the bytes"
                  " that are already here (#1051)")
        while True:
            if self._stmt_cancel_sent or self._cap_send is not None:
                return True    # the cap timer sent the cancel during this hold
            if self._hold_bytes >= _LATE_CANCEL_MAX_BYTES or self._hold_spent >= _LATE_CANCEL_MAX_READ:
                _log.info("smartwire_async: the answer did not reach 'Z' within the read bounds"
                          " (%d bytes, %.2f s): sending the cancel request",
                          self._hold_bytes, self._hold_spent)
                return True
            t0 = loop.time()
            await asyncio.wait({work}, timeout=_LATE_CANCEL_PROBE)
            self._hold_spent += loop.time() - t0
            now = self._rx_total()
            self._hold_bytes += now - seen
            if ended():
                return False
            if now == seen:
                return True    # no byte in the probe window: the server still works
            seen = now

    def _start_cancel_cap(self, work: asyncio.Future) -> None:
        """#1051: the wall-clock cap of a held cancel. The hold bounds count
        only the time and the bytes inside a hold. A stream caller that
        works slowly on each row, or that stops reading, holds the cancel
        for ever without this cap. The timer starts at the first hold of
        the statement and sends the cancel at _LATE_CANCEL_CAP seconds when
        the statement still runs."""
        if self._cap_timer is not None or self._cap_send is not None:
            return
        loop = asyncio.get_running_loop()
        self._cap_timer = loop.call_later(_LATE_CANCEL_CAP, self._cap_fire, work)
        work.add_done_callback(lambda _f: self._stop_cancel_cap())

    def _stop_cancel_cap(self) -> None:
        """#1051: stop the cap timer. A send that started runs to its end: a
        cancel that is cut off could stop the NEXT statement."""
        timer, self._cap_timer = self._cap_timer, None
        if timer is not None:
            timer.cancel()

    def _cap_fire(self, work: asyncio.Future) -> None:
        self._cap_timer = None
        if work.done() or self._answer_read() or self._stmt_cancel_sent or self._closed:
            return
        _log.warning("smartwire_async: the held cancel request reached the cap of %g s after the"
                     " timeout or cancel; sending it now (#1051)", _LATE_CANCEL_CAP)
        self._cap_send = asyncio.ensure_future(self._cap_cancel(work))

    async def _cap_cancel(self, work: asyncio.Future) -> Optional[float]:
        sent = await self._try_cancel(work, held=True)
        if sent is not None:
            self._cap_fired = True     # only a cancel that went out
        return sent

    async def _wait_cap_send(self) -> None:
        """#1051: a cap send of the last statement must end before the next
        statement goes out (see _send_cancel: a late cancel can stop it)."""
        cap, self._cap_send = self._cap_send, None
        if cap is not None:
            with contextlib.suppress(Exception):
                await asyncio.shield(cap)

    async def _read_late_frames(self, first: Optional[bytes] = None) -> str:
        """#1051: read the late answer of a cancel: 'E', then 'Z' (measured
        on NPS 11.2 when a cancel reaches a session that is idle in a
        transaction). Mark the transaction failed: the server aborted it.
        Returns the server text. Any other byte is a malformed stream."""
        self._in_step = False      # an error inside the frames closes the connection
        tag = first if first is not None else await self._read_n(1)
        if tag != b"E":
            await self._malformed(f"{tag!r} after ReadyForQuery, before the next query")
        await self._read_n(4)
        text = (await self._read_body()).split(b"\0")[0].decode("utf-8", "replace").strip()
        if await self._read_n(1) != b"Z":
            await self._malformed("late cancel error without ReadyForQuery")
        await self._read_n(4)
        await self._read_body()
        self._in_step = True
        _log.warning("smartwire_async: a cancel request reached the server after the statement had"
                     " ended; server: %s%s", text,
                     "; the open transaction is aborted" if self._in_tx else "")
        if self._in_tx:
            self._tx_failed = True
        return text

    async def _read_late_cancel(self) -> Optional[str]:
        """#1051: a cancel went out, and the statement still ended without
        an error in a transaction. When the cancel came too late, NPS
        aborted the transaction and sends 'E' and 'Z' after the 'Z' of the
        answer. Wait for it at most _LATE_CANCEL_ERROR_WAIT seconds and read
        it. Returns the server text, or None when no late answer came.
        Never a close for a late 'E': the session is in step after its 'Z'."""
        if not (self._stmt_cancel_sent and self._in_tx and self._answer_read()
                and not self._closed):
            return None
        self._late_unread = False     # this call does the wait
        try:
            first = await asyncio.wait_for(self._read_n(1), _LATE_CANCEL_ERROR_WAIT)
        except asyncio.TimeoutError:
            return None     # readexactly took no byte: the stream is unchanged
        self._in_step = False
        try:
            return await asyncio.wait_for(self._read_late_frames(first), _DRAIN_SECONDS)
        except asyncio.TimeoutError:
            self._abandon()
            raise SmartWireError("the late answer of a cancel request did not end within"
                                 f" {_DRAIN_SECONDS:g} s; the connection is closed") from None

    async def _absorb_late_cancel(self) -> None:
        """#1051: before the next statement, read a late cancel answer of
        the last statement (see _read_late_cancel). Without this, the #739
        check closed the connection at the next statement, and COMMIT
        reported an unknown outcome."""
        self._stop_cancel_cap()
        await self._wait_cap_send()
        if not self._stmt_cancel_sent or self._closed or not self._in_step:
            return
        # The event loop can have bytes that it has not given to the
        # stream reader yet. Two loop steps poll the socket and feed them.
        for _ in range(2):
            await asyncio.sleep(0)
        if (self._late_unread and self._in_tx and not self._tx_failed
                and not getattr(self._r, "_buffer", None)):
            # A cancel went out, the statement still ended without an error
            # in a transaction, and no path has waited for the late answer
            # (a send that failed after its write, or the cap timer during
            # query_all()). The late 'E' can still be on the network. Without
            # this wait, the next statement read it as its own answer, or a
            # COMMIT of the aborted transaction read as committed.
            await self._read_late_cancel()
            return
        for _ in range(2):       # at most one late answer per cancel sent
            buf = getattr(self._r, "_buffer", None)
            if not buf or buf[:1] != b"E":
                return
            try:
                await asyncio.wait_for(self._read_late_frames(), _DRAIN_SECONDS)
            except asyncio.TimeoutError:
                self._abandon()
                raise SmartWireError("the late answer of a cancel request did not end within"
                                     f" {_DRAIN_SECONDS:g} s; the connection is closed") from None

    async def _cancel_and_drain(self, work: asyncio.Future,
                                sent_at: Optional[float] = None) -> None:
        """#188: stop the running call. 1. Send the CancelRequest (the
        caller can send it first and give its start time as `sent_at`).
        2. Let `work` read the answer to 'Z' for at most _DRAIN_SECONDS
        from the start of the sent cancel. 3. Close only if that fails.
        Review M1: when no cancel went out, no deadline runs: the driver
        tries once more at half the drain time, and if that send also
        fails, it reads the answer to its end, however long the statement
        runs. A close mid-query restarts NPS 7.2. The connection stays busy
        until this ends."""
        if self._stream is not None:
            # #816: a stream reader that waits for the caller must read on,
            # or the drain cannot end.
            self._stream._release()
        try:
            loop = asyncio.get_running_loop()
            try:
                if sent_at is None:
                    sent_at = await self._try_cancel(work)
                if sent_at is None and not work.done():
                    # The cancel port can refuse for a moment: try once more.
                    try:
                        await asyncio.wait_for(asyncio.shield(work), _DRAIN_SECONDS / 2)
                    except asyncio.TimeoutError:
                        sent_at = await self._try_cancel(work)
                if sent_at is None:
                    if not work.done():
                        _log.warning("smartwire_async: no cancel request was sent; the statement"
                                     " runs on, and the driver reads its answer to the end (a"
                                     " close mid-query restarts NPS 7.2)")
                    await asyncio.shield(work)
                else:
                    deadline = sent_at + _DRAIN_SECONDS
                    # #188 (F2 addendum 4): a cancel can be lost (sent before
                    # the backend started the query, or ignored). If 'Z' has
                    # not come at half the deadline, send it once more. Close
                    # only at the full deadline: a close mid-query restarts
                    # NPS 7.2.
                    try:
                        await asyncio.wait_for(asyncio.shield(work),
                                               max(deadline - _DRAIN_SECONDS / 2 - loop.time(), 0))
                    except asyncio.TimeoutError:
                        _log.warning("smartwire_async: no answer at half the drain time; sending"
                                     " the cancel request again")
                        await self._try_cancel(work)
                        await asyncio.wait_for(asyncio.shield(work),
                                               max(deadline - loop.time(), 0.01))
            except asyncio.TimeoutError:
                _log.warning("smartwire_async: the answer did not end within %.0f s after the"
                             " cancel request; closing the connection", _DRAIN_SECONDS)
                work.cancel()        # out of step: _run closes the connection
                with contextlib.suppress(BaseException):
                    await work
            except asyncio.CancelledError:
                raise
            except Exception as e:
                # Normal: "Query was cancelled." arrives in step. A protocol or
                # decode error has already closed the connection in _run.
                _log.info("smartwire_async: the cancelled statement ended with: %s", e)
            if (work.done() and not work.cancelled() and work.exception() is None
                    and not self._close_after_recovery):
                # #1051: a cancel went out, and the statement still ended by
                # itself. In a transaction the cancel can have reached the
                # idle session: read the late 'E' now, mark the transaction
                # failed and keep the connection. query_all() raises 57014.
                self._late_cancel_text = await self._read_late_cancel()
            if not self._closed and not self._in_step:
                self._abandon()
            if self._rollback_after_recovery and self._in_tx and not self._closed:
                # The transaction() block was cancelled. A ROLLBACK that does
                # not end in time closes the connection (the server rolls back).
                try:
                    await asyncio.wait_for(self._exec("ROLLBACK", own_tx_end=True), _DRAIN_SECONDS)
                except asyncio.TimeoutError:
                    _log.warning("smartwire_async: ROLLBACK after the cancel did not end within"
                                 " %.0f s; closing the connection", _DRAIN_SECONDS)
                    self._abandon()
        except asyncio.CancelledError:
            # The event loop stops this task (for example at shutdown).
            work.cancel()
            self._abandon()
            raise
        except Exception as e:
            _log.warning("smartwire_async: cancel and drain failed, closing the connection: %r", e)
            self._abandon()
        finally:
            self._rollback_after_recovery = False
            self._busy = False
            self._work = None
            self._stream = None
            if self._close_after_recovery:
                self._abandon()

    async def _run(self, sql: str, stream: Optional["_StreamCore"] = None) -> List[Result]:
        """#862: run the SQL text; when it fails, remove each unload file
        that this statement created by an exclusive create. Before, a failed
        unload left a 0-byte or partial file, and the #656 no-overwrite rule
        then refused every retry. The caller holds _busy."""
        self._unload_created = []
        try:
            return await self._run_once(sql, stream)
        except BaseException as exc:
            self._remove_failed_unloads(exc)
            raise
        finally:
            _forget_unloads(self._unload_created)

    def _remove_failed_unloads(self, exc: BaseException) -> None:
        """#862: remove a created file only when the name still points at
        it (same st_dev and st_ino, lstat: no link follow); a swapped name
        stays. The original error stays the error; a failed removal is
        logged at WARNING and added to the error text, never hidden."""
        import stat as _stat
        problems = []
        for name, f, st, dfd in getattr(self, "_unload_created", ()):
            try:
                f.close()   # Windows cannot remove an open file
            except Exception:
                pass        # the statement error already reports the file
            # #862 review: compare and remove relative to the parent directory
            # fd opened at the create, so a swapped directory component cannot
            # redirect the removal. Without dir_fd (Windows) the name is used.
            base = _os.path.basename(name) if dfd is not None else name
            kw = {"dir_fd": dfd} if dfd is not None else {}
            try:
                now = _os.stat(base, follow_symlinks=False, **kw)
                if not _stat.S_ISREG(now.st_mode) or \
                        not _same_file(now, st):
                    if now.st_ino == 0 or st.st_ino == 0:
                        _log.warning("smartwire_async: unload failed: cannot prove"
                                     " same file: inode 0 for %r; the driver does"
                                     " not remove it (#862)", name)
                        continue
                    _log.warning("smartwire_async: unload failed: the name %r now"
                                 " points at another file; the driver does not"
                                 " remove it (#862)", name)
                    continue
                _unload_unlink(base, **kw)
                _log.warning("smartwire_async: unload failed: the driver removed"
                             " the incomplete file %r (#862)", name)
            except FileNotFoundError:
                continue
            except OSError as rm_exc:
                note = (f"the driver could not remove the incomplete unload file"
                        f" {name!r}: {rm_exc} (#862)")
                _log.warning("smartwire_async: %s", note)
                problems.append(note)
        _forget_unloads(self._unload_created)
        if not problems:
            return
        if len(exc.args) == 1 and isinstance(exc.args[0], str):
            exc.args = (f"{exc.args[0]}; {'; '.join(problems)}",)
        elif hasattr(exc, "add_note"):
            exc.add_note("; ".join(problems))

    async def _run_once(self, sql: str, stream: Optional["_StreamCore"] = None) -> List[Result]:
        """Send one simple query and read its answer. The caller holds _busy."""
        try:
            return await self._query_inner(sql, stream)
        except BaseException as exc:
            # #292: end the guard of a failed load before the checks below.
            guard_fired = await self._stop_load_guard()
            # #156 (class F): a cancel, a timeout, a decode error or any other
            # exception before the 'Z' leaves the rest of the answer in the
            # stream. Close the connection. (A server error and the driver's
            # transaction errors are raised in step, after the 'Z'.)
            if not self._in_step:
                self._abandon()
            why, self._ext_load_error = self._ext_load_error, None
            if guard_fired:
                # #292: the server did not end the failed load after the
                # cancels, and the guard closed the socket.
                raise SmartWireError(
                    f"external table load failed: {why or self._ext_refused or _SERVER_ABORT};"
                    f" the server did not"
                    f" end the failed load within {_DRAIN_SECONDS:g} s after"
                    f" {self._load_guard_sent} cancel(s), so the connection is closed"
                    f" ({exc})") from exc
            if why is not None and isinstance(exc, Exception):
                # The load failed, and then the answer failed too: both
                # reasons are real.
                _log.warning("smartwire_async: external table load failed (%s), and then the"
                             " answer failed: %r", why, exc)
            raise
        finally:
            await self._stop_load_guard()

    async def _query_inner(self, sql: str, stream: Optional["_StreamCore"] = None) -> List[Result]:
        # ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
        self._in_step = False    # #156: an answer is pending until its 'Z'
        # #292: the connection stays open after a failed load, so a reason
        # of an earlier call must never fail this statement.
        self._ext_load_error = None
        self._ext_refused = None
        await self._stop_load_guard()
        # #739: after 'Z' the server sends nothing until the next query.
        # Bytes that wait here (for example a second 'Z') would be read as
        # the start of this answer, and every later call would get the
        # answer of the call before it.
        if getattr(self._r, "_buffer", None):
            await self._malformed(f"{bytes(self._r._buffer[:1])!r} after "
                                  "ReadyForQuery, before the next query")
        self._w.write(b"P\xff\xff\xff\xff" + sql.encode() + b"\0")
        self._stmt_sent = True    # #1051: from now on, a 'Z' read is the end of this answer
        await self._drain()

        # #156: multi-statement SQL sends T/D/C for each statement before one
        # 'Z'. A CommandComplete 'C' ends one statement: it closes the
        # current Result and starts the next, so result sets never merge.
        results: List[Result] = []
        res = Result()
        self.notices = []
        abort_state = False      # #156: the server ignored a statement
        commit_ignored = False   # #156: COMMIT of an aborted transaction
        type_error = None        # #453: a value with no Python type
        char_error = None        # #945: CHAR/VARCHAR bytes the codec cannot decode
        server_abort = False     # #477: 'x' with no load error of ours
        self._dbos = None            # descriptor is per-statement
        unload = None
        try:
            while True:
                # #1112: one read for the control byte and the 4-byte marker
                # that follows it (two reads for each row before).
                head = await self._read_n(5)
                if stream is not None:
                    stream._progress += 1   # #816: any message keeps a drain alive
                r = head[0]
                ch = chr(r)
                if ch == "Z":          # ReadyForQuery: len (always 0) + body
                    await self._read_body()
                    self._in_step = True   # #156: the answer is complete
                    if stream is not None:
                        await stream._flush()   # #816: the last rows
                    await self._stop_load_guard()   # #292: the answer ended
                    # GH #5: the server is ready again, so the connection is back
                    # in sync and a recorded containment refusal can now be
                    # surfaced as this statement's failure.
                    refused = getattr(self, "_ext_refused", None)
                    load_error, self._ext_load_error = self._ext_load_error, None
                    if load_error is not None:
                        # #292: the 12-byte ERROR frame keeps the session; the
                        # server ended the load without an 'E'. Report the
                        # local reason and keep the connection.
                        if self._in_tx:
                            self._tx_failed = True
                        self._ext_refused = None
                        raise SmartWireError(f"external table load failed: {load_error}"
                                             f"{'; also: ' + refused if refused else ''};"
                                             " the server sent no error", results=results)
                    if refused is not None:
                        self._ext_refused = None
                        raise SmartWireError(refused)
                    if server_abort:
                        # #477: an abort with no 'E' must never read as a
                        # success. The answer is complete: keep the session.
                        if self._in_tx:
                            self._tx_failed = True
                        raise SmartWireError("external table: cancelled by server (parser abort);"
                                             " the server sent no error", results=results)
                    if res.columns or res.rows:    # rows with no 'C': keep them
                        results.append(res)
                    elif res.notices:              # notices after the last 'C'
                        if results:
                            _add_notices(results[-1].notices, res.notices)
                        else:                      # no statement result at all
                            results.append(res)
                    if commit_ignored:
                        raise TransactionRolledBackError(_TX_ROLLED_BACK + " (the server ignored COMMIT)",
                                             sqlstate="40000", results=results)
                    if abort_state:
                        raise SmartWireError("the server ignored the statement: " + _TX_ABORTED,
                                             sqlstate="25P02", results=results)
                    if type_error is not None:
                        # #453: raised after 'Z', so the connection stays
                        # usable. Never give the value as an AD date.
                        raise SmartWireError(type_error, sqlstate="22008", results=results)
                    if char_error is not None:
                        # #945: raised after 'Z' for the same reason. A
                        # value that is not valid in the codec must never
                        # read as NULL, an empty string or U+FFFD.
                        raise SmartWireError(char_error, sqlstate="22021", results=results)
                    return results
                if ch == "I":
                    # EmptyQueryResponse. #156: NPS 7.2 and 11.2 send it WITH a
                    # length field (1, body NUL), and a 'Z' always follows.
                    # Returning here left the body and the 'Z' in the stream,
                    # so every later query read the answer of the one before.
                    await self._read_body()
                    continue
                if ch == "T":          # row descriptor
                    body = await self._read_body()
                    n = struct.unpack(">h", body[:2])[0]
                    p = 2
                    for _ in range(n):
                        z = body.index(0, p)
                        name = body[p:z].decode()
                        p = z + 1
                        oid, typmod = struct.unpack(">i2xi", body[p:p + 10])
                        p += 4 + 2 + 4 + 1   # oid, typlen, atttypmod, format
                        res.columns.append((name, oid))
                        # #577: keep the declared size (it was skipped).
                        res.column_info.append(_column_info(name, oid, typmod, self._varlena64))
                    if stream is not None and not results:
                        stream.columns, stream.column_info = res.columns, res.column_info
                elif ch == "D":        # PG-style row: bitmap + len-prefixed values
                    body = await self._read_body()
                    n = len(res.columns)
                    bm = body[:(n + 7) // 8]
                    p = len(bm)
                    end = len(body)
                    # #739: every length comes from the server. A short
                    # bitmap, a value length below 4 or past the body, or
                    # bytes after the last value is a malformed row. Before,
                    # cut or shifted values read as a success, or a raw
                    # struct.error was raised.
                    if p < (n + 7) // 8:
                        await self._malformed("data row shorter than its null bitmap")
                    row: List[Optional[str]] = [None] * n
                    for i in range(n):
                        if not (bm[i // 8] >> (7 - i % 8)) & 1:
                            continue
                        if p + 4 > end:
                            await self._malformed(f"data row ends before column {i + 1}")
                        incl = struct.unpack(">i", body[p:p + 4])[0]
                        if incl < 4 or p + incl > end:
                            await self._malformed(f"column {i + 1} value length {incl} does "
                                                  f"not fit the row ({end - p} bytes left)")
                        p += 4
                        # on our UTF-8 session every 'D' value is UTF-8.
                        # #997: a strict decode raised UnicodeDecodeError in
                        # the middle of the answer, and the driver closed the
                        # connection. Keep the raw bytes, read on to 'Z', and
                        # raise 22021 there.
                        raw = body[p:p + incl - 4]
                        p += incl - 4
                        # #1063: a JSON, JSONB or JSONPATH value has the same
                        # bytes here as on the table path: see _json_text.
                        json_kind = _JSON_OIDS.get(res.columns[i][1])
                        try:
                            row[i] = (raw.decode() if json_kind is None
                                      else _json_text(raw, self._json_encoding))
                        except UnicodeDecodeError as exc:
                            row[i] = bytes(raw)
                            if char_error is None:
                                char_error = self._utf8_error_text(res, i, json_kind or "text",
                                                                   exc.reason)
                            continue
                        if res.columns[i][1] in _BINARY_TEXT_OIDS:
                            try:
                                row[i] = _binary_text(row[i])
                            except _TypedValueError as exc:
                                type_error = type_error or str(exc)
                        elif not self._text_values:
                            try:
                                row[i] = _typed_text(res.columns[i][1], row[i])
                            except _TypedValueError as exc:
                                type_error = type_error or str(exc)
                    if p != end:
                        await self._malformed(f"data row has {end - p} bytes after its last column")
                    # #997: a stream gets no row at or after a bad value.
                    await self._take_row(res, row, results, stream, type_error or char_error)
                elif ch == "X":        # dbos tuple descriptor (real tables)
                    self._dbos = _Dbos(await self._read_body(), self._text_values,
                                       self._char_varchar_encoding, self._json_encoding)
                elif ch == "Y":        # dbos data tuple
                    body = await self._read_body()
                    if self._dbos is None:
                        raise SmartWireError("'Y' before 'X'")
                    row = self._dbos.decode(body, len(res.columns))
                    type_error = type_error or self._dbos.type_error
                    if char_error is None and self._dbos.char_error is not None:
                        char_error = self._char_error_text(res, *self._dbos.char_error)
                    if char_error is None and self._dbos.utf8_error is not None:
                        char_error = self._utf8_error_text(res, *self._dbos.utf8_error)
                    # #945: a stream gets no row at or after a bad value.
                    await self._take_row(res, row, results, stream, type_error or char_error)
                elif ch == "C":        # CommandComplete: tag like "INSERT 0 5"
                    if getattr(self, "_ext_refused", None) is None:
                        # #862 review: this statement of the SQL text ended
                        # well, so its unload file is a good result; an error
                        # of a LATER statement must not remove it. A local
                        # file error (raised at 'Z') keeps the file listed.
                        _forget_unloads(self._unload_created)
                    res.command_tag = (await self._read_body()).split(b"\0")[0].decode("utf-8", "replace").strip()
                    tag = res.command_tag.split()
                    if len(tag) >= 3 and tag[0] == "INSERT":
                        res.update_count = int(tag[2])
                    elif len(tag) >= 2 and tag[0] in ("UPDATE", "DELETE"):
                        res.update_count = int(tag[1])
                    # #156: follow the transaction state. BEGIN WORK, COMMIT
                    # WORK and ROLLBACK WORK give the plain tags.
                    head = tag[0].upper() if tag else ""
                    if res.command_tag == _ABORT_STATE:
                        abort_state = True
                        self._in_tx = self._tx_failed = True
                    elif head == "BEGIN":
                        self._in_tx, self._tx_failed = True, False
                    elif head in ("COMMIT", "ROLLBACK"):
                        self._tx_end_tags[head] += 1   # #246: what the server did
                        if head == "COMMIT" and any("COMMIT ignored" in n for n in res.notices):
                            commit_ignored = True
                            self._commit_ignored = True   # #246 review B1
                        self._in_tx = self._tx_failed = False
                    results.append(res)        # #156: this statement is complete
                    res = Result()
                    self._dbos = None
                elif ch == "E":
                    # Server error. Drain to ReadyForQuery BEFORE raising, or
                    # the connection desyncs one message per statement.
                    emsg = (await self._read_body()).split(b"\0")[0]
                    await self._drain_to_ready(res)
                    if self._in_tx:        # #156: NPS aborts the transaction
                        self._tx_failed = True
                    text = emsg.decode("utf-8", "replace").strip()
                    # #156: a containment refusal recorded during this
                    # statement belongs to THIS error. Left set, it failed
                    # the next statement instead (GH #5 refusal at 'Z').
                    refused = getattr(self, "_ext_refused", None)
                    if refused is not None:
                        self._ext_refused = None
                        text = f"{text}; also: {refused}"
                    load_error, self._ext_load_error = self._ext_load_error, None
                    if load_error is not None:
                        # #292: the local reason with the server text. The
                        # 12-byte ERROR frame keeps the session.
                        text = f"external table load failed: {load_error}; server: {text}"
                    raise _server_error(text, results)    # #817: with its SQLSTATE
                elif ch == "N":
                    # #156: NoticeResponse. EXPLAIN and SHOW give their answer
                    # only as a notice; it must reach the caller.
                    text = _notice_text(await self._read_body())
                    _add_notices(res.notices, [text])
                    _add_notices(self.notices, [text])
                elif ch in "PL":       # portal / log
                    await self._read_body()
                # ---- external-table data channel (REMOTESOURCE 'odbc') -----
                elif ch == "u":
                    unload = await self._ext_unload_init()
                elif ch == "U":
                    if unload is None:
                        raise SmartWireError("'U' before 'u'")
                    await self._ext_unload_data(unload)
                    unload = None
                elif ch == "l":
                    await self._ext_load_file()
                elif ch == "x":
                    await self._read_n(4)
                    if self._load_guard is None and self._ext_load_error is None:
                        # #477: the server stopped the load itself (MAXERRORS
                        # reached). It sends 'e' (the log files), 'E' (the
                        # reason) and 'Z' next, as the sync driver reads
                        # them. The old raise here closed the socket while
                        # the statement ran (#188: NPS 7.2 can restart) and
                        # lost the error, the logs and the session. Read on,
                        # under the load guard: a silent server gets cancels
                        # first and a close only as the last resort.
                        _log.warning("smartwire_async: external table: the server cancelled the"
                                     " load (parser abort); reading its answer")
                        server_abort = True
                        await self._start_load_guard()
                    # #292: the answer to our ERROR frame is 'x', 'e', 'E',
                    # 'Z'. Read on only then (a guard runs): an unload refusal
                    # sends no frame and has no guard, so a silent server would
                    # block for ever. Read on: stopping here leaves the rest in the
                    # stream and costs the connection.
                elif ch == "e":
                    await self._ext_receive_log(res)
                else:
                    # #156: the stream position is unknown after an unknown
                    # message. Close the connection: never read the next
                    # statement's answer as this one's.
                    await self._malformed(f"unexpected message type 0x{r:02x}")
        finally:
            if unload is not None:
                unload.close()         # never leak the handle on an error path

    def _char_error_text(self, res: Result, i: int, reason: str) -> str:
        """#945: the message for CHAR or VARCHAR bytes that the codec of the
        connection cannot decode, with the column number and name."""
        name = f"{i + 1}"
        if i < len(res.columns):
            name += f" ({res.columns[i][0]})"
        return (f"column {name}: the bytes of a CHAR or VARCHAR value are not valid"
                f" {self._char_varchar_encoding} ({reason}); set char_varchar_encoding"
                " to the encoding of the stored data (latin9, latin1 or utf8)")

    @staticmethod
    def _utf8_error_text(res: Result, i: int, kind: str, reason: str) -> str:
        """#997: the message for a value of an always-UTF-8 type (NCHAR,
        NVARCHAR, JSON, a text row) whose bytes are not valid UTF-8, with
        the column number and name."""
        name = f"{i + 1}"
        if i < len(res.columns):
            name += f" ({res.columns[i][0]})"
        hint = ("; json_encoding is utf8: set it to auto or latin9 to read LATIN9 bytes"
                if kind in _JSON_OIDS.values() else "")
        return (f"column {name}: the bytes of a {kind} value are not valid UTF-8 ({reason});"
                " the value stays raw bytes in e.results" + hint)

    @staticmethod
    async def _take_row(res: Result, row: List[Any], results: List[Result],
                        stream: Optional["_StreamCore"], type_error: Optional[str]) -> None:
        """Keep a decoded row: in the Result, or (#816) hand it to the stream.
        A stream gets only the rows of the first statement, and no row at or
        after a value with no Python type (#453 raises after the 'Z')."""
        if stream is None:
            res.rows.append(row)
        elif not results and type_error is None:
            await stream._push(row)

    # ---- transactions (#156) --------------------------------------------
    # Without begin() every statement commits on its own (NPS auto-commit).
    # SQL text BEGIN / COMMIT / ROLLBACK works too: the driver follows the
    # command tags, so the API and the SQL text share one state.

    async def begin(self) -> None:
        """Open a transaction. Raises if one is already open."""
        if self._in_tx:
            raise SmartWireError("a transaction is already open: commit() or rollback() it first",
                                 sqlstate="25001")
        await self.query_all("BEGIN")
        if not self._in_tx:
            raise SmartWireError("BEGIN did not open a transaction")

    async def commit(self) -> None:
        """Commit the open transaction. If a statement in it failed, send
        ROLLBACK and raise (sqlstate 40000): nothing reads as committed.
        With no open transaction, do nothing (auto-commit already ran).

        #246: the server answers COMMIT with ROLLBACK (or with the notice
        "COMMIT ignored", #282) or with an error: raise sqlstate 40000. The
        connection is lost before the answer's tag arrived: raise
        CommitOutcomeUnknownError (sqlstate 08007), because the server may
        have committed. The driver never sends ROLLBACK on a dead socket.

        Inside `async with conn.transaction()` commit() raises: the block
        commits at its end."""
        self._refuse_in_tx_block("commit()")
        if self._closed:
            # #246: a lost link already ended the transaction state. Without
            # this check commit() returned as if it committed. A retry after
            # a failed commit() gets here too: never 40000 (review S4).
            raise SmartWireError("connection closed: commit() sent nothing")
        if not self._in_tx:
            return
        if self._tx_failed:
            await self.query_all("ROLLBACK")
            raise TransactionRolledBackError(_TX_ROLLED_BACK, sqlstate="40000")
        seq = self._exec_seq
        try:
            await self.query_all("COMMIT")
        except asyncio.CancelledError:
            raise
        except Exception as e:
            # _exec has classified a ROLLBACK tag or the notice "COMMIT
            # ignored" (40000) and a lost link before the tag (08007), see
            # _run_commit_text.
            # #817: only a driver code, never a code mapped from server text.
            if isinstance(e, SmartWireError) and e.sqlstate_source is None \
                    and e.sqlstate in ("40000", "08007"):
                raise
            if self._exec_seq == seq:
                # Review S4: COMMIT was not sent (the connection is busy or
                # closed). The tags belong to an earlier call; raise as is.
                raise
            if self._commit_ignored:
                raise TransactionRolledBackError(_TX_ROLLED_BACK + " (the server ignored COMMIT)",
                                     sqlstate="40000") from e
            if self._tx_end_tags["COMMIT"]:
                # The tag COMMIT arrived, then the link failed: the server
                # committed. A dead connection fails at its next use.
                _log.warning("smartwire_async: COMMIT was committed, then the answer failed: %r", e)
                return
            if self._closed:
                raise   # review S4: never 40000 for a closed connection
            if self._in_tx:
                await self.query_all("ROLLBACK")
            raise TransactionRolledBackError("COMMIT failed, the transaction is rolled back: " + str(e),
                                 sqlstate="40000") from e
        if self._in_tx:
            raise SmartWireError("COMMIT did not end the transaction", sqlstate="40000")

    async def rollback(self) -> None:
        """Roll back the open transaction. With none open, do nothing.
        Inside `async with conn.transaction()` it raises: the block rolls
        back at its end."""
        self._refuse_in_tx_block("rollback()")
        if not self._in_tx:
            return
        await self.query_all("ROLLBACK")

    def _refuse_in_tx_block(self, what: str) -> None:
        # Inside conn.transaction() only the end of the block commits or
        # rolls back. An early commit() would make the rest of the block a
        # second transaction, and an error after it could no longer undo the
        # part that was already committed.
        if self._tx_block:
            raise SmartWireError(f"{what} inside conn.transaction(): the block commits or rolls"
                                 " back at its end", sqlstate="25001")

    @contextlib.asynccontextmanager
    async def transaction(self):
        """`async with conn.transaction():` runs the block in a transaction.
        It commits when the block ends normally, and rolls back when the
        block raises; the error of the block propagates. A block that
        swallowed a failed statement does not commit: the end of the block
        rolls back and raises TransactionRolledBackError (sqlstate 40000).

        NPS has no savepoints, so a nested block raises, and so does a block
        that starts while a transaction is open or failed (its COMMIT would
        commit the work of the caller too). Inside the block, commit(),
        rollback() and SQL text with a COMMIT, END, ROLLBACK or ABORT
        statement raise: only the end of the block ends the transaction.
        A ROLLBACK that fails after an error of the block is logged as a
        WARNING; the error of the block is the one that the caller gets.
        On a pooled connection the block gives the pooled connection."""
        if self._closed:
            raise SmartWireError("connection closed: conn.transaction() sent nothing")
        if self._tx_block:
            raise SmartWireError("nested conn.transaction(): NPS has no savepoints, so a block"
                                 " cannot hold another block", sqlstate="25001")
        if self._in_tx or self._tx_failed:
            raise SmartWireError("conn.transaction(): a transaction is already open; call commit()"
                                 " or rollback() before the block", sqlstate="25001")
        self._tx_block = True
        try:
            try:
                await self.begin()
            except asyncio.CancelledError:
                # #188: BEGIN may still complete while the driver drains it. If
                # the cancel came in the same step as BEGIN's 'Z', no drain runs
                # and the transaction is already open: roll it back here.
                self._tx_block = False
                if self._recovery is not None and not self._recovery.done():
                    self._rollback_after_drain()
                elif self._in_tx and not self._closed:
                    await self.rollback()
                raise
            try:
                yield self
            except asyncio.CancelledError:
                # #188: the caller must get the cancel at once. A statement of the
                # block may still drain; roll back after it, in the drain task.
                self._tx_block = False
                if self._recovery is not None and not self._recovery.done():
                    self._rollback_after_drain()
                elif self._in_tx and not self._closed:
                    await self.rollback()
                raise
            except BaseException as exc:
                # An error in the middle of a statement has already closed the
                # connection (class F), and the server rolls back. Otherwise the
                # stream is in step: roll back here. The error of the block is the
                # one that the caller needs: a failed ROLLBACK is a WARNING.
                self._tx_block = False
                if self._in_tx and not self._closed:
                    try:
                        await self.rollback()
                    except Exception as rb_exc:
                        _log.warning("smartwire_async: conn.transaction(): the ROLLBACK after %s failed: %s",
                                     type(exc).__name__, rb_exc)
                raise
            self._tx_block = False
            try:
                # commit() rolls back a failed transaction and raises
                # TransactionRolledBackError: never a false success.
                await self.commit()
            except asyncio.CancelledError:
                # #188: COMMIT may still complete while the driver drains it.
                # If the transaction is still open after the drain, roll it back.
                self._rollback_after_drain()
                raise
        finally:
            self._tx_block = False

    def _rollback_after_drain(self) -> None:
        if self._recovery is not None and not self._recovery.done():
            self._rollback_after_recovery = True

    async def execute(self, sql: str) -> int:
        """DDL/DML helper: the affected-row count (0 when the tag has none).
        For SQL text with several statements it is the TOTAL of the INSERT,
        UPDATE and DELETE statements (#635); a text with none of them gives
        the count of its last statement."""
        # #635: execute() used query(), which raises for a text with more
        # than one statement. The owner rule is one total for one execute.
        # #716: the state before the text decides what "committed" may mean.
        was_in_tx = self._in_tx
        try:
            results = await self.query_all(sql)
        except SmartWireError as e:
            self._explain_batch_failure(e, sql, was_in_tx)
            raise
        dml = _dml_counts(results)
        if dml:
            return sum(dml)
        return max(results[-1].update_count, 0) if results else 0

    def _explain_batch_failure(self, e: "SmartWireError", sql: str, was_in_tx: bool) -> None:
        """#716: add to the error of a failed multi-statement text which
        statement failed, how many ran (and their rows), and the commit state.
        Before, the error was the bare server text: the caller could not tell
        that statements 1..k-1 had run, and whether they were committed.

        The commit state is a safety claim, so the text says "committed" ONLY
        when the session was in autocommit before and is still after the text,
        and the error is a normal statement error. It says "NOT committed" only
        when a transaction was open before and is still open (or aborted). Any
        other case keeps the plain error: a 40000, 25P02 or 08007 error, a
        closed connection, text with COMMIT, ROLLBACK, ABORT, END or BEGIN, text
        that cannot be split, and a failure of statement 1."""
        # #817: a server error can now carry a SQLSTATE from error-rules.json
        # (sqlstate_source "rule"). Only a driver code (40000, 25P02, 08007)
        # keeps the plain error.
        if (e.sqlstate is not None and e.sqlstate_source is None) or self._closed or not e.results:
            return
        count = _statement_count(sql)
        ran = len(e.results)
        if count == 0 or ran >= count or _has_tx_control(sql):
            return
        if not was_in_tx and not self._in_tx:
            fate = " and are committed"
        elif was_in_tx and self._in_tx:
            fate = (" and are NOT committed: the transaction is aborted, call rollback()"
                    if self._tx_failed else
                    " and are NOT committed: they are in the open transaction")
        else:
            return
        rows = sum(_dml_counts(e.results))
        before = "statement 1" if ran == 1 else f"statements 1-{ran}"
        e.failed_statement = ran + 1
        e.execute_rowcount = rows
        e.args = (f"{e.args[0] if e.args else ''} [statement {ran + 1} failed; {before} ran"
                  f" ({rows} row{'' if rows == 1 else 's'}){fate}]",)

    async def executemany(self, sql: str, param_sets) -> int:
        """#978: run the '?' statement `sql` once for each set of values in
        `param_sets` (an iterable of lists or tuples, read lazily). Returns
        the total affected-row count. Each set goes through the literal
        boundary of query_params(): strings quoted with every quote doubled,
        NUL refused, '?' in literals and comments untouched.

        Two or more INSERT, UPDATE or DELETE sets in autocommit run in ONE
        transaction with one COMMIT, as smartwire-python executemany (#835):
        a commit per row is slow on NPS. A failure at set k then rolls back
        every set: none is committed. One set, other statements, SQL text
        with its own transaction control and a transaction that the caller
        opened keep the plain path: each set runs as execute() runs it.

        A failure raises SmartWireError. Its text names the failed set and
        says which sets are committed. `executemany_failed_set` is the
        1-based number of that set (None when BEGIN or COMMIT failed) and
        `executemany_rowcount` the rows that stay done (0 when the batch is
        rolled back, -1 when the outcome is unknown). conn.notices holds
        the notices of every set."""
        if isinstance(param_sets, (str, bytes, bytearray)):
            raise SmartWireError("param_sets must be an iterable of parameter sets (lists or"
                                 f" tuples), not {type(param_sets).__name__}")
        _placeholder_positions(sql)    # a bad template fails before any send
        sets = iter(param_sets)
        first = list(itertools.islice(sets, 2))
        if not first:
            self.notices = []
            return 0
        # #835 (smartwire-python): one transaction for a DML batch in
        # autocommit. Text with its own COMMIT or ROLLBACK would end the
        # batch transaction in the middle: plain path.
        batch_tx = (len(first) > 1 and not self._in_tx
                    and _first_keyword(sql) in ("INSERT", "UPDATE", "DELETE")
                    and not _has_tx_control(sql))
        was_in_tx = self._in_tx
        notices: List[str] = []
        # Review S3: "begun" and "all_ran" tell a failed BEGIN and a failed
        # COMMIT apart in the error text.
        state = {"sets": 0, "rows": 0, "failed": None, "begun": False, "all_ran": False}

        async def run_sets():
            for params in itertools.chain(first, sets):
                k = state["sets"] + 1
                state["failed"] = k
                if isinstance(params, (str, bytes, bytearray)) or not isinstance(params, Sequence):
                    raise SmartWireError(f"parameter set {k} must be a sequence (list or tuple) of"
                                         f" values, not {type(params).__name__}")
                text = _render_params(sql, params)    # nothing is sent for a bad set
                try:
                    n = await self.execute(text)
                finally:
                    _add_notices(notices, self.notices)
                state["sets"], state["rows"], state["failed"] = k, state["rows"] + n, None

        try:
            if batch_tx:
                async with self.transaction():
                    state["begun"] = True
                    await run_sets()
                    state["all_ran"] = True
            else:
                await run_sets()
        except SmartWireError as e:
            self._explain_executemany_failure(e, state, batch_tx, was_in_tx, sql)
            raise
        finally:
            self.notices = notices
        return state["rows"]

    def _explain_executemany_failure(self, e: "SmartWireError", state: dict, batch_tx: bool,
                                     was_in_tx: bool, sql: str) -> None:
        """#978: add to the error which set failed and what is committed.
        The commit claim follows the rule of #716: "committed" only when it
        is sure, never as a guess."""
        k, ran, rows = state["failed"], state["sets"], state["rows"]
        e.executemany_failed_set = k
        before = ("no set ran before it" if ran == 0 else
                  "set 1 ran" if ran == 1 else f"sets 1-{ran} ran")
        where = f"set {k} failed"
        if isinstance(e, CommitOutcomeUnknownError):
            e.executemany_rowcount = -1
            fate = f"all {ran} sets ran in one transaction; the outcome of its COMMIT is unknown"
            where = "COMMIT failed"
        elif batch_tx and not state["begun"]:
            # Review S3: BEGIN failed (for example on a busy connection).
            # Before, the text said "COMMIT failed".
            e.executemany_rowcount = 0
            fate = "no set ran: nothing is committed"
            where = "BEGIN failed"
        elif batch_tx and state["all_ran"]:
            e.executemany_rowcount = 0
            fate = f"all {ran} sets ran in one transaction, and COMMIT failed: none is committed"
            where = "COMMIT failed"
        elif batch_tx:
            if self._in_tx and not self._closed:
                e.executemany_rowcount = -1
                fate = (f"{before}; the ROLLBACK of the batch transaction was not confirmed:"
                        " roll back before you go on")
            else:
                e.executemany_rowcount = 0
                fate = (f"{before}; all sets are rolled back: executemany ran them in one"
                        " transaction, none is committed")
        elif was_in_tx and self._in_tx and not _has_tx_control(sql):
            e.executemany_rowcount = rows
            fate = (f"{before} ({rows} rows) and are NOT committed: "
                    + ("the transaction is aborted, call rollback()" if self._tx_failed
                       else "they are in the open transaction"))
        elif not was_in_tx and not self._in_tx and not _has_tx_control(sql):
            # Autocommit: each earlier set got its own answer, so it is
            # committed. The failed set is not claimed.
            e.executemany_rowcount = rows
            fate = f"{before} ({rows} rows) and are committed" if ran else before
        elif ran == 0:
            e.executemany_rowcount = 0
            fate = before
        else:
            # Review S4 (the #716 rule): SQL text with its own transaction
            # control, or a transaction state that changed, gives no claim.
            e.executemany_rowcount = -1
            fate = (f"{before} ({rows} rows); executemany cannot tell which of them are"
                    " committed: the SQL text has its own transaction control, or the"
                    " transaction state changed")
        if k is None and where.startswith("set"):
            where = "reading the parameter sets failed"
        e.args = (f"{e.args[0] if e.args else ''} [executemany: {where}; {fate}]",) + e.args[1:]

    def mark_session_dirty(self) -> None:
        """Tell the pool that this session is changed, so that release()
        closes the connection and never gives it to another caller. The
        driver sees a session change only in the first keywords of each
        statement (SET, CALL, CREATE TEMP TABLE and so on). Call this after
        a statement that changes the session in a way that the driver
        cannot see, for example a procedure called inside a SELECT that
        runs SET or makes a temporary table. On a connection that is not
        from a pool, the call has no effect."""
        if self._closed:
            raise SmartWireError("mark_session_dirty(): the connection is closed")
        self._session_dirty = True

    async def callproc(self, name: str, params: Optional[Sequence] = None) -> Result:
        """Run the stored procedure `name` as `CALL name(?, ...)` with the
        params as bound values (CATALOG-AND-LOAD.md section 6; the values go
        through query_params()). `name` is an identifier with an optional
        schema: NAME, SCHEMA.NAME, or a quoted part such as "My Proc". The
        name goes into the SQL text, so it is checked: anything else
        ("p(); DROP TABLE t") raises before anything is sent. NPS has no OUT
        parameters. The Result holds what the procedure returns (its rows)
        and the tag CALL."""
        if not isinstance(name, str) or not _PROC_NAME_RE.match(name):
            raise SmartWireError(f"callproc: {name!r} is not a procedure name (NAME or SCHEMA.NAME;"
                                 " a quoted part may hold any character except NUL); nothing was sent")
        if params is None:
            params = ()
        if isinstance(params, (str, bytes, bytearray)) or not isinstance(params, (list, tuple)):
            raise SmartWireError("callproc: the params must be a list or a tuple, not"
                                 f" {type(params).__name__}; nothing was sent")
        sql = f"CALL {name}({', '.join('?' * len(params))})"
        return await (self.query_params(sql, params) if params else self.query(sql))

    async def query_params(self, sql: str, params: Sequence) -> Result:
        """Injection-safe '?' binding by client-side interpolation (NPS's
        simple-query channel has no server-side binds). Strings are
        single-quoted with every quote doubled — on NPS a backslash is a
        literal character, so quote-doubling is the complete defence.
        Placeholders inside string literals, quoted identifiers and
        comments in the template are untouched (#80)."""
        return await self.query(_render_params(sql, params))

    async def close(self) -> None:
        """Close the connection. #188: if a statement still runs, send the
        cancel request and drain its answer first (at most about
        _DRAIN_SECONDS): NPS 7.2 restarts when a socket closes mid-query."""
        st = self._stream
        if st is not None:
            # #816: the caller reads no more, and the next read of the stream
            # raises: a close is never a normal end of the rows.
            st._conn_closed = True
            if not st._finished:
                # Owner rule (review): a disconnect with an open stream reads
                # the rest of the answer, with no cancel request.
                try:
                    await st._stop(cancel=False)
                except Exception as e:     # close() never raises; the drain logged it
                    _log.warning("smartwire_async: the drain of the open stream failed: %r", e)
                st._drain_error = None
            st._finished = True
        work = self._work
        if work is not None and not work.done() and (self._recovery is None or self._recovery.done()):
            self._recovery = asyncio.ensure_future(self._cancel_and_drain(work))
        if self._recovery is not None and not self._recovery.done():
            self._close_after_recovery = True
            await asyncio.shield(self._recovery)
        # #156: a closed connection has no transaction; the server rolls an
        # open one back when the socket closes.
        self._closed = True
        self._in_tx = self._tx_failed = False
        self._w.close()
        try:
            await self._w.wait_closed()
        except Exception:      # closing a torn connection must never raise
            pass

    # After a server error: consume the stream up to ReadyForQuery so the
    # connection stays usable for the next statement.
    async def _drain_to_ready(self, res: Optional[Result] = None) -> None:
        """Read to 'Z' after a server error, for at most drain_timeout
        seconds (the limit of every other drain of this driver). A server
        that sends no 'Z' must not hold the call without end: the driver
        closes the connection and raises."""
        limit = self._drain_timeout
        try:
            await asyncio.wait_for(self._drain_to_ready_body(res), limit)
        except asyncio.TimeoutError:
            _log.warning("smartwire_async: the server sent an error and no ReadyForQuery within"
                         " %g s (drain_timeout); closing the connection", limit)
            self._abandon()    # out of step: no later call reads the rest of the answer
            raise SmartWireError(
                f"the server sent an error and no ReadyForQuery within {limit:g} s"
                " (drain_timeout): the connection is closed", sqlstate="08006") from None

    async def _drain_to_ready_body(self, res: Optional[Result] = None) -> None:
        while True:
            r = await self._read_byte()
            await self._read_n(4)
            if r == ord("x"):
                # DRAIN TYPES (CATALOG-AND-LOAD.md 7.5 rule 14): the parser
                # abort of an external table has one 4-byte field. A drain
                # that stopped here closed the socket under the answer, and
                # NPS 7.2 restarts (#188).
                await self._read_n(4)
                continue
            if r == ord("e"):
                await self._drain_log_frame()
                continue
            if r == ord("l"):
                await self._ext_late_file_request()
                continue
            # #156: 'I' (EmptyQueryResponse) has a length field too, as every
            # message except the external-table channel; read its body.
            body = await self._read_body()
            if r == ord("N"):      # #156: keep a notice that follows the error
                text = _notice_text(body)
                _add_notices(self.notices, [text])
                if res is not None:
                    _add_notices(res.notices, [text])
            if r == ord("Z"):
                self._in_step = True   # #156: back in step
                return

    async def _drain_log_frame(self) -> None:
        """An 'e' frame (a log file of an external table) in a drain: read
        it with its real layout and write it to nowhere. The statement
        already failed or was cancelled; the log must not make the drain
        stop before 'Z' (7.5 rule 16)."""
        n = await self._read_i32()
        if not 0 <= n <= _MAX_EXT_NAME:
            await self._malformed(f"external table log directory length {n} outside 0..{_MAX_EXT_NAME}")
        if n:
            await self._read_n(n)         # the log directory and its NUL (0: none)
        await self._read_ext_cname()      # the file name
        await self._read_n(4)             # the log type
        while True:
            n = await self._read_i32()
            if n == 0:
                return
            if n < 0:
                await self._malformed(f"external table log block length {n}")
            await self._read_n(n)

    async def _ext_late_file_request(self) -> None:
        """An 'l' frame (the server asks for the load file) after the
        statement failed or was cancelled (7.5 rule 19). The driver answers
        with the error frame, never with data, and reads on to 'Z'. The
        exchange is the one of the load up to the answer."""
        await self._read_n(4)                     # fixed pad
        await self._read_ext_cname()
        await self._read_n(4)                     # host version
        self._w.write(struct.pack(">i", 1))       # client version = 1
        await self._drain()
        await self._read_n(4)                     # format
        await self._read_n(4)                     # block size
        self._w.write(_EXTAB_ERROR_FRAME)
        await self._drain()

    # ---- external tables ----------------------------------------------------
    # The appliance streams table data over THIS socket; the client
    # reads/writes the local file named in the SQL's DATAOBJECT clause.
    # File I/O here is the ordinary blocking kind — these are local disk
    # writes between socket reads, the same trade asyncpg makes for COPY.

    # ---- external-table path containment (GH #5) ---------------------------

    def _ext_refuse(self, message: str) -> None:
        """Record a containment refusal without disturbing the wire.

        It cannot be raised where it happens: the external-table channel is
        mid-conversation, and abandoning it leaves the connection one message out
        of phase for every later statement (the same desync trap as surfacing a
        server 'E' without draining to 'Z'). So the refusal is recorded, the
        protocol carried to its normal end with the data discarded, and the
        statement failed once the server is ready again.
        """
        if getattr(self, "_ext_refused", None) is None:
            self._ext_refused = message          # keep the FIRST reason

    def _checked_ext_path(self, candidate: str):
        """Resolve a server-supplied exttab path; None when refused.

        Compares CANONICAL paths. A string-prefix test is worthless: it passes
        "..", an absolute path, a symlink pointing out, and a sibling directory
        that merely shares the prefix ("/allowedevil" vs "/allowed"). The path
        often does not exist yet (an unload creates it), so the PARENT is resolved
        and the file name re-attached.
        """
        root_cfg = getattr(self, "_local_data_dir", None)
        if not root_cfg:
            return candidate                     # unset: behaviour unchanged
        # WINDOWS CONTAINMENT: a server-sent path is checked only in its
        # normalised form (no \\?\ prefix; _realpath below resolves '..').
        candidate = _no_verbatim(candidate)
        try:
            root = _realpath(root_cfg)
        except OSError as e:
            self._ext_refuse(f"external-table containment: local_data_dir "
                             f"{root_cfg!r} cannot be resolved: {e}")
            return None
        base = _os.path.basename(candidate)
        if not base or base in (".", ".."):
            self._ext_refuse(f"external-table path refused: the server asked for "
                             f"{candidate!r}, whose final component is not a file name")
            return None
        # #466: a relative name resolves against local_data_dir, not the
        # process working directory. All drivers use the same rule.
        if not _os.path.isabs(candidate):
            candidate = _os.path.join(root, candidate)
        parent = _os.path.dirname(candidate) or "."
        try:
            resolved = _os.path.join(_realpath(parent), base)
        except OSError as e:
            self._ext_refuse(f"external-table path refused: the server asked for "
                             f"{candidate!r}, whose directory cannot be resolved: {e}")
            return None
        if resolved != root and not resolved.startswith(root.rstrip(_os.sep) + _os.sep):
            self._ext_refuse(
                f"external-table path refused: the server asked for {candidate!r}, "
                f"which resolves to {resolved!r}, outside the configured "
                f"local_data_dir {root!r}. This is the GH #5 containment check; it "
                f"fires when an appliance (or something impersonating one) names a "
                f"path outside the allowlist.")
            return None
        return resolved

    def _ext_expect(self, path: str) -> object:
        """Before the INSERT of the load helper: the server may read only
        the file `path` and write its log files only into the directory of
        that file. Any other file request and any unload is refused, and
        the statement fails after 'Z'. Returns a token for
        _ext_expect_end(), which ends the rule."""
        real = _realpath(path)
        token = object()
        self._ext_expected_token = token
        self._ext_expected_load = real
        self._ext_expected_dir = _os.path.dirname(real)
        self._ext_expected_served = False
        return token

    def _ext_expect_end(self, token: object = None) -> bool:
        """End _ext_expect(). True when the server read the file to its end
        (the driver sent DONE). A count from a file that the driver did not
        send is no proof of a load. With a token, only the rule of that
        token ends: a late end of an earlier load (after its cancel and
        drain) never ends the rule of a later load."""
        if token is not None and token is not self._ext_expected_token:
            return False
        served = bool(self._ext_expected_served)
        self._ext_expected_token = None
        self._ext_expected_load = None
        self._ext_expected_dir = None
        self._ext_expected_served = False
        return served

    def _in_expected_dir(self, path: str) -> bool:
        """True when the file `path` is directly in the work directory of
        _ext_expect(), after the directory part is resolved."""
        base = _os.path.basename(path)
        if not base or base in (".", ".."):
            return False
        try:
            parent = _realpath(_os.path.dirname(path) or ".")
        except OSError:
            return False
        return parent == self._ext_expected_dir

    def _inside_root(self, resolved: str) -> bool:
        root = _realpath(self._local_data_dir)
        return resolved == root or resolved.startswith(root.rstrip(_os.sep) + _os.sep)

    @staticmethod
    def _fd_real_path(fd):
        """The path of an OPEN descriptor from the kernel (#98): Linux
        /proc/self/fd/N, macOS fcntl F_GETPATH; None when neither exists."""
        try:
            return _os.readlink(f"/proc/self/fd/{fd}")
        except OSError:
            pass
        try:
            import fcntl
        except ImportError:
            return None
        getpath = getattr(fcntl, "F_GETPATH", 50 if _sys.platform == "darwin" else None)
        if getpath is None:
            return None
        try:
            raw = fcntl.fcntl(fd, getpath, bytes(1024))
        except OSError:
            return None
        return _os.fsdecode(raw.split(b"\0", 1)[0])

    @staticmethod
    def _walk_open(root, target, flags):
        """Open target relative to a descriptor of the root, one component at
        a time (#98): directories with O_DIRECTORY|O_NOFOLLOW, the leaf with
        O_NOFOLLOW. A symlink below the root, also one put in place after the
        path check, fails the open. Returns (fd, None) or (None, reason)."""
        import errno as _errno
        rel = _os.path.relpath(target, root)
        parts = rel.split(_os.sep)
        if rel in (".", "") or parts[0] == ".." or any(p in ("", ".", "..") for p in parts):
            return None, "it is not below local_data_dir"
        odir = getattr(_os, "O_DIRECTORY", 0)
        cloexec = getattr(_os, "O_CLOEXEC", 0)
        cur = _os.open(root, _os.O_RDONLY | odir | cloexec)
        try:
            for part in parts[:-1]:
                try:
                    nxt = _os.open(part, _os.O_RDONLY | odir | _os.O_NOFOLLOW | cloexec,
                                   dir_fd=cur)
                except OSError as e:
                    if e.errno in (_errno.ELOOP, _errno.ENOTDIR):
                        return None, (f"the directory component {part!r} is a "
                                      f"symlink or not a directory")
                    raise
                _os.close(cur)
                cur = nxt
            try:
                return _os.open(parts[-1], flags, 0o666, dir_fd=cur), None
            except OSError as e:
                if e.errno == _errno.ELOOP:
                    return None, ("it is a symlink; local_data_dir refuses a "
                                  "symlink at the final component")
                raise
        finally:
            _os.close(cur)

    def _open_contained(self, target, write, exclusive=False, fifo=False):
        """Open an external-table file with local_data_dir set (#37, #51, #98).

        Where os.open takes dir_fd, every component below the canonical root
        is opened relative to its parent descriptor without following a link
        (#98). The OPENED descriptor is then checked: its kernel path must be
        inside the root (#98); a FIFO passes; a regular file must have one
        link, so a hard link inside the root to a file outside it is refused.
        Without dir_fd (Windows) the name is lstat'ed first and the opened
        descriptor must match it by device and inode. Returns a file object,
        or None after recording the refusal."""
        import stat as _stat
        nofollow = getattr(_os, "O_NOFOLLOW", 0)
        flags = (_os.O_WRONLY | _os.O_CREAT | _os.O_APPEND) if write else _os.O_RDONLY
        if write and exclusive:
            flags |= _os.O_EXCL   # #656: FileExistsError for a file that exists
        if write and fifo:
            # #656 review: open a FIFO, never create it; O_NONBLOCK: no
            # reader gives ENXIO at once, not a hang.
            flags = _os.O_WRONLY | getattr(_os, "O_NONBLOCK", 0)
        flags |= nofollow | getattr(_os, "O_CLOEXEC", 0)
        root = _realpath(self._local_data_dir)
        before = None
        walk = bool(nofollow) and _os.open in _os.supports_dir_fd
        if walk:
            fd, why = self._walk_open(root, target, flags)
            if fd is None:
                self._ext_refuse(f"external-table path refused: the server asked for "
                                 f"{target!r}: {why} (#98)")
                return None
        else:
            try:
                if not nofollow:
                    try:
                        before = _os.lstat(target)
                    except FileNotFoundError:
                        before = None
                    if before is not None and _stat.S_ISLNK(before.st_mode):
                        raise IsADirectoryError("link")
                fd = _os.open(target, flags, 0o666)
            except OSError as exc:
                if isinstance(exc, FileExistsError):
                    raise
                if _os.path.islink(target):
                    self._ext_refuse(f"external-table path refused: the server asked for "
                                     f"{target!r}, which is a symlink; local_data_dir "
                                     f"refuses a symlink at the final component (#51)")
                    return None
                raise
        st = _os.fstat(fd)
        why = None
        real = self._fd_real_path(fd)
        if real is None and not walk:
            real = _realpath(target)
        if real is not None and not self._inside_root(real):
            why = f"the opened file is {real!r}, outside local_data_dir"
        elif before is not None and not _same_file(st, before):
            if st.st_ino == 0 or before.st_ino == 0:
                why = "cannot prove same file: inode 0"
            else:
                why = "the file changed between the check and the open"
        elif _stat.S_ISFIFO(st.st_mode):
            pass
        elif fifo:
            why = "it is no longer a FIFO (#656)"
        elif not _stat.S_ISREG(st.st_mode):
            why = "it is neither a regular file nor a FIFO"
        elif st.st_nlink != 1:
            why = (f"it has {st.st_nlink} hard links (a hard link may point "
                   f"outside local_data_dir)")
        if why is not None:
            _os.close(fd)
            self._ext_refuse(f"external-table path refused: the server asked for "
                             f"{target!r}: {why} (#51/#98)")
            return None
        if fifo:
            _os.set_blocking(fd, True)    # the writes block as before
        return _os.fdopen(fd, "ab" if write else "rb")

    def _open_log_file(self, asked: str, res: Optional["Result"]):
        """#513: open a log, bad-row or statistics file. The server sends it
        after it has finished the load (in autocommit it has committed the
        rows), in its default /tmp unless the SQL has a LOGDIR. A refusal
        raised after 'Z' reported a failed load for committed rows, and a
        retry loaded them twice. So a log-file problem is never an error: a
        file outside local_data_dir goes to the same name inside it, and a
        file refused there too goes to os.devnull. Both log a WARNING and add
        a notice. A refusal recorded before this frame still raises (as sync
        #230, Go #333, JDBC #350)."""
        def _notify(note):
            _log.warning("smartwire_async: %s", note)
            if res is not None:
                _add_notices(res.notices, [note])
            _add_notices(self.notices, [note])

        if self._ext_expected_dir is not None and not self._in_expected_dir(asked):
            # CATALOG-AND-LOAD.md section 7: during a load of the helper the
            # server writes its log files only into the private work
            # directory of the load (the LOGDIR of the statement). Another
            # path is refused: the stream is read to nowhere, and the
            # statement fails after 'Z', so the load fails and its own
            # transaction rolls back. The #513 rule (a log problem is never
            # an error) does not apply: the helper chose the directory.
            self._ext_refuse(f"external table: the server asked to write the log file {asked!r}"
                             f" outside the work directory {self._ext_expected_dir!r} of the"
                             " load; the driver refuses it")
            return open(_os.devnull, "ab")

        if not getattr(self, "_local_data_dir", None):
            # #656 (owner decision): the server names this file. Open it
            # exclusively and never follow a link. When the name exists,
            # write to a fresh name (T.nzlog.2, ...): never append, replace
            # or discard. The WARNING and the notice name the file.
            flags = (_os.O_WRONLY | _os.O_CREAT | _os.O_EXCL
                     | getattr(_os, "O_NOFOLLOW", 0) | getattr(_os, "O_CLOEXEC", 0)
                     | getattr(_os, "O_BINARY", 0))
            try:
                f, name = _open_unique(
                    asked, lambda n: _os.fdopen(_os.open(n, flags, 0o666), "ab"))
            except OSError as exc:
                # #513: a log problem is never an error. A missing or
                # read-only directory raised here, mid-answer, and the
                # driver closed the socket before 'Z' (a close mid-query
                # can restart NPS 7.2). Read the log to nowhere and go on.
                _notify(f"the external-table log file {asked!r} was not written: {exc}")
                return open(_os.devnull, "ab")
            if name != asked:
                _notify(f"the external-table log file {asked!r} exists; the driver"
                        f" wrote the new log to {name!r} (#656)")
            return f
        before = getattr(self, "_ext_refused", None)
        note = f = None
        why = None
        try:
            target = self._checked_ext_path(asked)
            if target is None:
                self._ext_refused = before
                root = _realpath(self._local_data_dir)
                target = self._checked_ext_path(_os.path.join(root, _os.path.basename(asked)))
                if target is not None:
                    note = (f"the server asked for the external-table log file {asked!r},"
                            f" outside local_data_dir; the driver wrote it to {target!r}")
            if target is not None:
                try:
                    first = target
                    f, target = _open_unique(            # #656: a fresh name
                        target, lambda n: self._open_contained(n, True, exclusive=True))
                    if f is not None and target != first:
                        note = ((note + "; ") if note else "") + (
                            f"the external-table log file {first!r} exists; the"
                            f" driver wrote the new log to {target!r} (#656)")
                except OSError as exc:          # a read-only directory, for example
                    why = f"{target}: {exc}"
            if why is None and before is None:
                why = getattr(self, "_ext_refused", None)
        finally:
            self._ext_refused = before
        if f is None:
            note = (f"the external-table log file {asked!r} was not written:"
                    f" {why or 'local_data_dir refuses it'}")
            f = open(_os.devnull, "ab")
        if note is not None:
            _notify(note)
        return f

    def _open_ext_new(self, target):
        """#656: create a new unload file exclusively, with no link follow."""
        if getattr(self, "_local_data_dir", None):
            f = self._open_contained(target, True, exclusive=True)
            return f if f is not None else open(_os.devnull, "ab")
        return _os.fdopen(_os.open(
            target, _os.O_WRONLY | _os.O_CREAT | _os.O_EXCL | _os.O_APPEND
            | getattr(_os, "O_NOFOLLOW", 0) | getattr(_os, "O_CLOEXEC", 0)
            | getattr(_os, "O_BINARY", 0), 0o666), "ab")

    def _open_ext_append(self, target):
        """Open an unload or log target for append. A refused target sends the
        data to os.devnull and the statement fails at 'Z'."""
        if target is None:
            return open(_os.devnull, "ab")
        import stat as _stat
        try:
            fifo = _stat.S_ISFIFO(_os.stat(target).st_mode)
        except OSError:
            fifo = False
        # #656: create the file with O_EXCL, so that a file or a link that
        # exists is never truncated, unless the caller set unload_overwrite.
        exclusive = not fifo and not getattr(self, "_unload_overwrite", False)
        if fifo:
            # #656 review: the stat above follows links and can race. Open
            # with no create, no truncate and no link follow, and require a
            # FIFO on the handle: a FIFO swapped for a file is not emptied.
            try:
                if getattr(self, "_local_data_dir", None):
                    f = self._open_contained(target, True, fifo=True)
                    return f if f is not None else open(_os.devnull, "ab")
                fd = _os.open(target, _os.O_WRONLY | getattr(_os, "O_NONBLOCK", 0)
                              | getattr(_os, "O_NOFOLLOW", 0)
                              | getattr(_os, "O_CLOEXEC", 0) | getattr(_os, "O_BINARY", 0))
            except OSError as exc:
                if exc.errno == 6:  # ENXIO: no reader; O_NONBLOCK avoids the hang
                    raise OSError(6, "the FIFO has no reader; start the reader"
                                     " before the unload", target)
                raise
            if not _stat.S_ISFIFO(_os.fstat(fd).st_mode):
                _os.close(fd)
                raise FileExistsError(17, "not a FIFO", target)  # EEXIST
            _os.set_blocking(fd, True)
            return _os.fdopen(fd, "ab")
        if not getattr(self, "_local_data_dir", None):
            if exclusive:
                return _os.fdopen(_os.open(
                    target, _os.O_WRONLY | _os.O_CREAT | _os.O_EXCL | _os.O_APPEND
                    | getattr(_os, "O_CLOEXEC", 0) | getattr(_os, "O_BINARY", 0),
                    0o666), "ab")
            # #656: unload_overwrite=True replaces a regular file or writes a
            # FIFO, never through a link. Review: the decision is on the fstat
            # of the handle; a device (a disk, a tty) is refused. O_NONBLOCK:
            # a FIFO with no reader fails at once (ENXIO); cleared after.
            try:
                fd = _os.open(target, _os.O_WRONLY | _os.O_CREAT | _os.O_APPEND
                              | getattr(_os, "O_NONBLOCK", 0)
                              | getattr(_os, "O_NOFOLLOW", 0)
                              | getattr(_os, "O_CLOEXEC", 0)
                              | getattr(_os, "O_BINARY", 0), 0o666)
            except OSError as exc:
                if exc.errno == 6:  # ENXIO
                    raise OSError(6, "the FIFO has no reader; start the reader"
                                     " before the unload", target)
                raise
            try:
                mode = _os.fstat(fd).st_mode
                if _stat.S_ISREG(mode):
                    _os.ftruncate(fd, 0)
                elif not _stat.S_ISFIFO(mode):
                    raise OSError(22, "it is neither a regular file nor a FIFO;"
                                      " the driver does not write to it", target)
                if hasattr(_os, "set_blocking"):
                    _os.set_blocking(fd, True)
            except BaseException:
                _os.close(fd)
                raise
            return _os.fdopen(fd, "ab")
        f = self._open_contained(target, True, exclusive=exclusive)
        # #466 (owner decision): an unload replaces the file; append made a
        # repeated export duplicate the rows. The truncate comes after the
        # #51 checks, so a refused file keeps its content.
        return _truncate_regular(f) if f is not None else open(_os.devnull, "ab")

    async def _ext_unload_init(self):
        await self._read_n(26)                    # 10 preamble + 16 reserved
        raw = await self._read_n(await self._read_i32())
        # path may arrive NUL-terminated with the NUL counted — strip it
        path = raw.split(b"\0")[0].decode().strip()
        if self._ext_expected_load is not None:
            # CATALOG-AND-LOAD.md section 7: the statement of the load helper
            # writes no client file. A server that asks for an unload in it
            # gets nothing written: ack, discard, and fail after 'Z'.
            self._ext_refuse(f"unload refused: the server asked to write {path!r} during a"
                             " load from the driver's own temporary file; that statement"
                             " writes no client file")
            self._w.write(b"\0\0\0\0")
            await self._drain()
            return open(_os.devnull, "ab")
        # Refused: keep speaking the protocol -- ack and stream as usual -- but
        # send the bytes to os.devnull so nothing lands outside the allowlist and
        # no temp litter is left. The statement fails at 'Z'.
        target = self._checked_ext_path(path)
        name_used = target
        try:
            try:
                f = self._open_ext_append(target)
            except FileExistsError:
                # #656 (owner decision): unload_timestamp=True writes to
                # NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ...; each
                # open is exclusive with no link follow. Overwrite wins.
                if not getattr(self, "_unload_timestamp", False) or \
                        getattr(self, "_unload_overwrite", False):
                    raise
                stamped = f"{target}.{_dt.datetime.now().strftime('%Y%m%d-%H%M%S')}"
                f, name = _open_unique(stamped, self._open_ext_new)
                name_used = name
                note = (f"unload: the file {target!r} exists; the driver wrote the"
                        f" data to {name!r} (unload_timestamp, #656)")
                _log.warning("smartwire_async: %s", note)
                _add_notices(self.notices, [note])
        except FileExistsError:
            # #656: ack and discard as for a refused path; fail at 'Z'.
            self._ext_refuse(f"unload: the file {target!r} exists; the driver does not"
                             f" overwrite it. Remove the file, or connect with"
                             f" unload_overwrite=True to replace it (#656)")
            f = open(_os.devnull, "ab")
        except OSError as exc:
            # #656: for example a link with unload_overwrite=True (O_NOFOLLOW).
            # Ack and discard; the query fails at 'Z' with the OS error.
            self._ext_refuse(f"unload: cannot open the file {target!r}: {exc}")
            f = open(_os.devnull, "ab")
        if not getattr(self, "_unload_overwrite", False):
            # #862: without overwrite, a regular file here is one that this
            # statement created exclusively; remember its identity, so that
            # a failure removes it. A FIFO and os.devnull are not regular.
            import stat as _stat
            try:
                st = _os.fstat(f.fileno())
                if _stat.S_ISREG(st.st_mode):
                    self._unload_created.append(_created_unload(name_used, f, st))
            except (OSError, AttributeError, ValueError):
                pass
        self._w.write(b"\0\0\0\0")                # ack: file open, start sending
        await self._drain()
        return f

    async def _ext_unload_data(self, f) -> None:
        await self._read_n(4)                     # leading pad
        try:
            while True:
                status = await self._read_i32()
                if status == _EXTAB_DATA:
                    f.write(await self._read_n(await self._read_i32()))
                elif status == _EXTAB_DONE:
                    return
                elif status == _EXTAB_ERROR:
                    l1 = struct.unpack(">H", await self._read_n(2))[0]
                    emsg = (await self._read_n(l1)).decode("utf-8", "replace")
                    l2 = struct.unpack(">H", await self._read_n(2))[0]
                    eobj = (await self._read_n(l2)).decode("utf-8", "replace")
                    raise SmartWireError(f"external table unload failed: {emsg} ({eobj})")
                else:
                    return                        # unknown status ends the stream
        finally:
            f.close()

    async def _ext_load_file(self) -> None:
        # #1051: the reader does not read while the driver sends the file. A
        # held cancel would wait for the whole file, so it goes out at once.
        self._ext_sending = True
        try:
            await self._ext_load_file_send()
        finally:
            self._ext_sending = False

    async def _ext_load_file_send(self) -> None:
        if self._stmt_cancel_sent:
            # LATE FILE REQUEST (7.5 rule 19): a cancel went out for this
            # statement. The driver never sends data for it.
            await self._ext_late_file_request()
            return
        await self._read_n(4)                     # fixed pad
        name = await self._read_ext_cname()
        await self._read_n(4)                     # host version
        self._w.write(struct.pack(">i", 1))       # client version = 1
        await self._drain()
        await self._read_n(4)                     # format (unused)
        block = await self._read_i32()
        asked = bytes(name).decode()
        expected = self._ext_expected_load
        if expected is not None and _realpath(asked) != expected:
            # CATALOG-AND-LOAD.md section 7: the load helper wrote exactly one
            # file for this statement. Any other file that the server names
            # is refused, also when local_data_dir is not set: a server must
            # not read other client files through the helper.
            self._ext_refuse(f"external-table path refused: the load helper sent the file"
                             f" {expected!r}, and the server asked for {asked!r}")
            await self._ext_send_load_error()
            return
        load_from = self._checked_ext_path(asked)
        if load_from is not None and not 1 <= block <= _MAX_EXT_BLOCK:
            # #71: a block size of 0 or less never gives a short read, so the
            # loop below never ended and never awaited: it froze the event
            # loop. Refuse it like a path refusal (ERROR frame, fixed text).
            self._ext_refuse(f"external-table load refused: server block size "
                             f"{block} is outside 1..{_MAX_EXT_BLOCK}")
            load_from = None
        if load_from is not None and getattr(self, "_local_data_dir", None):
            # The parent check does not follow a symlink at the final
            # component. A load reads an existing file, so resolve the full
            # path too: a link inside the root that points out is refused.
            real = _realpath(load_from)
            if not self._inside_root(real):
                self._ext_refuse(f"external-table path refused: the server asked "
                                 f"for {load_from!r}, a symlink that resolves to "
                                 f"{real!r}, outside the configured local_data_dir")
                load_from = None
        preopened = None
        open_error = None
        if load_from is not None and getattr(self, "_local_data_dir", None):
            # (#51, #98) Open without following a link and check the descriptor.
            try:
                preopened = self._open_contained(load_from, False)
            except OSError as e:
                # An ordinary open error goes to the #29 path. There is no
                # second open by path: it would skip the checks (#98).
                open_error = e
            else:
                if preopened is None:
                    load_from = None
        if load_from is None:
            # The version exchange has happened and the server is waiting for
            # data blocks. Send ERROR, never DONE: DONE reads as an empty file
            # and an autocommit load would commit 0 rows (#37). The server gets
            # a fixed text and its own file name only; the detailed reason
            # would let a hostile server probe the client file system (#51).
            # The server gets the fixed 12-byte frame only (#292).
            await self._ext_send_load_error()
            return
        try:
            if open_error is not None:
                raise open_error
            f = preopened if preopened is not None else open(load_from, "rb")
        except OSError as e:
            await self._ext_load_failed(e, load_from)
            return
        with f:
            while True:
                try:
                    data = f.read(block)
                except OSError as e:              # a read failed mid-file
                    await self._ext_load_failed(e, load_from)
                    return
                if not data:
                    break                         # EOF (#71: never spin on b"")
                self._w.write(struct.pack(">ii", _EXTAB_DATA, len(data)) + data)
                await self._drain()
                if len(data) < block:
                    break                         # short block = EOF
                # drain() does not yield while the socket takes the bytes at
                # once, so a large file held the event loop for the whole
                # send. Give the other tasks a turn after each block.
                await asyncio.sleep(0)
        self._w.write(struct.pack(">i", _EXTAB_DONE))
        await self._drain()
        if expected is not None:
            # The load helper checks that the server read its file.
            self._ext_expected_served = True

    async def _ext_load_failed(self, e: OSError, load_from: str) -> None:
        # (#29, #292) The server waits for an answer: the 12-byte ERROR frame,
        # never DONE (DONE reads as an empty file). Return, so that the caller
        # reads the rest of the server's answer ('x', 'e', 'E', 'Z').
        # _query_inner raises the file error with the server text after 'Z'
        # and keeps the connection.
        self._ext_load_error = f"load: cannot read {load_from}: {e}"
        await self._ext_send_load_error()

    async def _ext_send_load_error(self) -> None:
        """#292: send the fixed 12-byte EXTAB_ERROR frame, then guard the wait
        for the server's answer (_start_load_guard). The reason (the resolved
        path, the errno) stays in the local error: sent to a hostile server it
        would let that server probe the client file system (#51)."""
        self._w.write(_EXTAB_ERROR_FRAME)
        await self._drain()
        await self._start_load_guard()

    async def _start_load_guard(self) -> None:
        """#292: the server may wait for more frame bytes (probes E and I of
        issue #292), and a cancel alone does not end that wait: the server
        sent 'E' but no 'Z'. So the guard sends a cancel at half of
        _DRAIN_SECONDS and another at the full deadline, and only then closes
        the socket (#188: never close without a cancel first, NPS 7.2
        restarts). The guard acts only for the statement that started it.

        When no cancel can be sent (the server sent no cancel key, or both
        sends failed), the close at the full deadline is the last resort: the
        alternative is a read that waits for ever. The guard logs a WARNING
        that names the #188 risk. The deadline can also fire when the server
        needs longer for the rollback of a large failed load; the result is
        then an error and a closed connection."""
        await self._stop_load_guard()          # an old guard never acts on this statement
        guard = _LoadGuard(self._exec_seq)
        guard.task = asyncio.ensure_future(self._load_guard_run(guard))
        self._load_guard = guard

    def _guard_active(self, guard: "_LoadGuard") -> bool:
        return (not guard.stopped and not self._closed and not self._in_step
                and self._exec_seq == guard.seq)

    async def _load_guard_cancel(self, guard: "_LoadGuard", part: str) -> None:
        if not self._guard_active(guard):
            return
        if self._backend_key is None:
            _log.warning("smartwire_async: external table load: no answer at %s the drain deadline,"
                         " and the server sent no cancel key: the driver cannot cancel the"
                         " statement", part)
            return
        _log.warning("smartwire_async: external table load: no answer at %s the drain deadline"
                     " (%.0f s): sending a cancel request", part, _DRAIN_SECONDS)
        guard.sending = True
        try:
            await self._send_cancel()
            guard.sent += 1
        except Exception as e:
            _log.warning("smartwire_async: external table load: the cancel at %s the drain"
                         " deadline was not sent: %r", part, e)
        finally:
            guard.sending = False

    async def _load_guard_run(self, guard: "_LoadGuard") -> None:
        try:
            for part in ("half of", "all of"):
                with contextlib.suppress(asyncio.TimeoutError):
                    # The sleep ends at once when the guard is stopped.
                    await asyncio.wait_for(guard.stop_event.wait(), _DRAIN_SECONDS / 2.0)
                await self._load_guard_cancel(guard, part)
            if not self._guard_active(guard):
                return                         # 'Z' came, or a later statement runs
            guard.fired = True
            if guard.sent == 0:
                _log.warning("smartwire_async: external table load: no answer from the server in"
                             " %.0f s and no cancel could be sent; the driver closes the"
                             " connection as the last resort (the server may still run the"
                             " statement; NPS 7.2 can restart, #188)", _DRAIN_SECONDS)
            else:
                _log.warning("smartwire_async: external table load: no answer from the server"
                             " after %d cancel(s) in %.0f s; the connection is closed",
                             guard.sent, _DRAIN_SECONDS)
            self._abandon()                    # the reader gets EOF and raises
        except asyncio.CancelledError:
            pass

    async def _stop_load_guard(self) -> bool:
        """#292: end the guard of a failed load. Returns True when it closed
        the socket; guard.sent keeps the number of cancels that it sent. A
        cancel send that already started runs to its end first: a cancel
        that is cut off could stop the NEXT statement (see _send_cancel)."""
        guard, self._load_guard = self._load_guard, None
        if guard is None:
            return False
        guard.stopped = True
        guard.stop_event.set()
        task = guard.task
        if task is not None and task is not asyncio.current_task():
            if not guard.sending:
                task.cancel()
            with contextlib.suppress(BaseException):
                await task
        self._load_guard_sent = guard.sent
        return guard.fired

    _load_guard_sent = 0

    async def _ext_receive_log(self, res: Optional["Result"] = None) -> None:
        n = await self._read_i32()
        if not 0 <= n <= _MAX_EXT_NAME:
            await self._malformed(f"external table log directory length {n} outside 0..{_MAX_EXT_NAME}")
        raw = await self._read_n(n)
        directory = raw.split(b"\0")[0].decode().strip()   # NUL counted in len
        name = await self._read_ext_cname()
        log_type = await self._read_i32()
        suffix = {1: ".nzlog", 2: ".nzbad", 3: ".nzstats"}.get(log_type, ".log")
        # A refusal must NOT return early: the log stream is already in flight
        # and abandoning it mid-message desyncs the connection. Drain to the
        # terminator either way and write nothing.
        asked = _os.path.join(directory, bytes(name).decode() + suffix)
        f = self._open_log_file(asked, res)
        # CANCEL CLEANUP RULE (review of python-async #1112) and #513: a log
        # file that cannot be written or closed (a full disk, an I/O error)
        # is never an error. Before, the OSError left the answer half read:
        # the driver closed the socket mid-answer (that can restart NPS 7.2),
        # and a good load failed. Now the rest of the log is discarded, the
        # read goes on to the end of the stream and to 'Z', and a WARNING
        # and a notice say so.
        failed = None
        try:
            while True:
                n = await self._read_i32()
                if n == 0:
                    break                         # zero length = end of stream
                block = await self._read_n(n)
                if failed is None:
                    try:
                        f.write(block)
                    except OSError as exc:
                        failed = exc
        finally:
            try:
                f.close()
            except OSError as exc:
                if failed is None:
                    failed = exc
        if failed is not None:
            note = (f"the driver cannot write the external-table log file {asked!r}:"
                    f" {failed}; the rest of the log is discarded")
            _log.warning("smartwire_async: %s", note)
            if res is not None:
                _add_notices(res.notices, [note])
            _add_notices(self.notices, [note])


def _literal(v) -> str:
    if v is None:
        return "NULL"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        # Leading space (#46): '100-?' with -1 gives '100- -1', not '--'.
        # #476: int.__repr__, not repr(v): an IntEnum or another subclass
        # with its own __repr__ put "<E.A: 1>" into the SQL text.
        return " " + int.__repr__(v)
    if isinstance(v, float):
        if v != v or v in (float("inf"), float("-inf")):
            raise SmartWireError(f"parameter {v!r} is not a finite number")
        # #677: NPS reads a bare number as NUMERIC first. A float with 17
        # digits and a large or small exponent (1.2345678901234567e+38,
        # sys.float_info.max) then fails with "make_const: numeric value out
        # of range". The cast sends the shortest round-trip text to the
        # float8 input, which reads it back bit for bit. JDBC does the same
        # (#268/#358). #476: float.__repr__, as for int, so a subclass with
        # its own __repr__ cannot put other text into the SQL.
        return " CAST('" + float.__repr__(v) + "' AS DOUBLE PRECISION)"
    if isinstance(v, (bytes, bytearray, memoryview)):
        # #449: bytes go as a hex literal, as in the sync driver. str(v)
        # would send the text "b'..'" and store the wrong data.
        return "x'" + bytes(v).hex() + "'"
    if isinstance(v, (dict, list)):
        # #476: str(v) sent the Python repr ("{'a': 1, 'b': None}"). The
        # airbyte and singer connectors bind JSON object and array record
        # values, so a dict or list goes as JSON text. NaN has no JSON form.
        try:
            s = _json.dumps(v, ensure_ascii=False, allow_nan=False)
        except (TypeError, ValueError) as e:
            raise SmartWireError(f"parameter of type {type(v).__name__} has no JSON form: {e}")
    elif isinstance(v, _dt.datetime) and v.utcoffset() is not None:
        # #476, the sync #406 rule: NPS TIMESTAMP has no time zone, and
        # str(v) gave the offset to a cast that dropped it.
        raise SmartWireError(
            "parameter is a timezone-aware datetime; NPS TIMESTAMP has no time zone and would"
            " drop the offset. Convert it first, for example"
            " value.astimezone(datetime.timezone.utc).replace(tzinfo=None)")
    elif isinstance(v, (str, Decimal, _dt.date, _dt.time, _uuid.UUID)):
        s = str(v)
    else:
        # #476: str() of another object is its repr, never its SQL value.
        raise SmartWireError(f"unsupported parameter type {type(v).__name__}")
    # The simple-query wire message is the SQL text followed by a single
    # trailing NUL, so the appliance reads the query as a NUL-terminated
    # string. A parameter value containing '\0' would truncate the rendered
    # SQL at that byte -- silently dropping everything after it, including
    # the closing quote and any trailing predicate an application relies on
    # for authorization (e.g. "... AND owner_id = '<param>' AND deleted =
    # false"). That's a NUL-truncation injection vector, so it is refused
    # rather than passed through.
    if "\0" in s:
        raise SmartWireError("parameter value contains a NUL byte, which would truncate the query on the wire")
    s = s.replace("'", "''")
    return f"'{s}'"


# --- TLS certificate verification (GH #3) -----------------------------------

_TLS_WARNED = False


def _placeholder_positions(sql: str) -> list:
    """Indexes of each '?' outside '...' literals, "..." identifiers (both
    with doubled-quote escapes), -- comments and /* */ comments (#80).
    A block comment nests, as on NPS. An unterminated literal, identifier or
    block comment raises SmartWireError: the server lexer decides, never a
    guess."""
    return _code_positions(sql, "?")


_TX_END_WORD_RE = re.compile(r"\b(commit|end)\b", re.IGNORECASE)
_TX_ROLLBACK_WORD_RE = re.compile(r"\b(rollback|abort)\b", re.IGNORECASE)


def _statement_count(sql: str) -> int:
    """#246: the number of statements of the SQL text (pieces between ';'
    outside literals and comments that hold a keyword). 0 when the text
    cannot be split: the caller then treats it as more than one."""
    try:
        cuts = _code_positions(sql, ";")
    except SmartWireError:
        return 0
    return sum(1 for k in [0] + [k + 1 for k in cuts] if _first_keyword(sql[k:]))


def _dml_counts(results) -> List[int]:
    """The row counts of the INSERT, UPDATE and DELETE results (#635)."""
    return [r.update_count for r in results
            if r.command_tag.split(" ", 1)[0] in ("INSERT", "UPDATE", "DELETE")
            and r.update_count >= 0]


def _has_tx_control(sql: str) -> bool:
    """#716: True when a statement of the text starts with COMMIT, END,
    ROLLBACK, ABORT, BEGIN or START, or when the text cannot be split. Such
    a text can change the transaction state itself, so no commit claim is
    safe for it."""
    try:
        starts = [0] + [k + 1 for k in _code_positions(sql, ";")]
    except SmartWireError:
        return True
    return any(_first_keyword(sql[k:]) in ("COMMIT", "END", "ROLLBACK", "ABORT", "BEGIN", "START")
               for k in starts)


def _tx_end_statements(sql: str) -> Tuple[int, int]:
    """#246: (number of COMMIT statements, number of ROLLBACK statements)
    of the SQL text. COMMIT, COMMIT WORK and END count as COMMIT; ROLLBACK
    and ABORT as ROLLBACK. Statements are split at each ';' outside
    literals, quoted identifiers and comments. When the text cannot be
    split (an unterminated literal), only its first keyword counts."""
    # Fast path: most SQL has no COMMIT or END word, and a scan of a large
    # statement (a long INSERT ... VALUES) costs time on every call.
    if not _TX_END_WORD_RE.search(sql):
        return (0, 0)
    try:
        cuts = _code_positions(sql, ";")
    except SmartWireError:
        # The text cannot be split (for example an unterminated literal or
        # block comment). The count may only miss a case,
        # never invent a 40000 (review S2, as smartwire-python): the COMMIT
        # count is the first keyword only, and the ROLLBACK count is every
        # ROLLBACK or ABORT word, also in comments and literals.
        commits = 1 if _first_keyword(sql) in ("COMMIT", "END") else 0
        return (commits, len(_TX_ROLLBACK_WORD_RE.findall(sql)))
    keywords = [_first_keyword(sql[k:]) for k in [0] + [k + 1 for k in cuts]]
    commits = sum(1 for k in keywords if k in ("COMMIT", "END"))
    rollbacks = sum(1 for k in keywords if k in ("ROLLBACK", "ABORT"))
    return (commits, rollbacks)


# A procedure name: NAME or SCHEMA.NAME. A part is an unquoted identifier or a
# quoted one with each " doubled. Nothing else may reach the SQL text.
_PROC_NAME_PART = r'(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"\x00]|"")+")'
_PROC_NAME_RE = re.compile(r"\A" + _PROC_NAME_PART + r"(?:\." + _PROC_NAME_PART + r")?\Z")
_TX_ANY_END_WORD_RE = re.compile(r"\b(commit|end|rollback|abort)\b", re.IGNORECASE)


# The statement heads after which "AS BEGIN_PROC" opens a procedure body.
_PROC_HEADS = (("CREATE", "PROCEDURE"), ("CREATE", "OR", "REPLACE", "PROCEDURE"),
               ("ALTER", "PROCEDURE"))
_PROC_BODY_END_RE = re.compile(r"end_proc", re.IGNORECASE)


def _mask_proc_bodies(sql: str) -> str:
    """The SQL text with each procedure body (BEGIN_PROC ... END_PROC,
    both words included) replaced by blanks of the same length. The rest of
    the text stays as it is, so that every statement before and after a
    body is still checked.

    A body opens only at the word BEGIN_PROC outside literals, quoted
    identifiers and comments, right after the word AS, in a statement that
    starts CREATE [OR REPLACE] PROCEDURE or ALTER PROCEDURE. The body ends
    at the first END_PROC text in any letter case, also inside a literal or
    a comment of the body: the server does not lex the body (see
    catalog._check_body). The earliest end masks the least text, so the
    mask can hide too little, never too much. A body with no END_PROC
    raises SmartWireError, as other unterminated text does."""
    out, i, n = None, 0, len(sql)
    head, prev = [], ""
    while i < n:
        c = sql[i]
        if c in "'\"":
            j = i + 1
            while True:
                k = sql.find(c, j)
                if k < 0:
                    kind = "string literal" if c == "'" else "quoted identifier"
                    raise SmartWireError(f"unterminated {kind} at offset {i}")
                if k + 1 < n and sql[k + 1] == c:
                    j = k + 2
                    continue
                break
            # A literal or a quoted name is no keyword: "AS" "BEGIN_PROC"
            # opens no body.
            if len(head) < 4:
                head.append("")
            prev, i = "", k + 1
        elif sql.startswith("--", i):
            i = _line_comment_end(sql, i)
        elif sql.startswith("/*", i):
            k = _block_comment_end(sql, i)
            if k < 0:
                raise SmartWireError(f"unterminated /* comment at offset {i}")
            i = k
        elif c == ";":
            head, prev, i = [], "", i + 1
        elif c.isalnum() or c == "_":
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] in "_$"):
                j += 1
            word = sql[i:j].upper()
            if (word == "BEGIN_PROC" and prev == "AS"
                    and any(tuple(head[:len(h)]) == h for h in _PROC_HEADS)):
                m = _PROC_BODY_END_RE.search(sql, j)
                if m is None:
                    raise SmartWireError(f"procedure body without END_PROC at offset {i}")
                if out is None:
                    out = list(sql)
                out[i:m.end()] = " " * (m.end() - i)
                if len(head) < 4:
                    head.append("")
                prev, i = "", m.end()
                continue
            if len(head) < 4:
                head.append(word)
            prev, i = word, j
        else:
            if not c.isspace():
                if len(head) < 4:
                    head.append(c)
                prev = ""
            i += 1
    return sql if out is None else "".join(out)


def _ends_transaction(sql: str) -> bool:
    """True when a statement of the SQL text starts with COMMIT, END,
    ROLLBACK or ABORT, or when the text cannot be split and holds one of the
    words. Used inside conn.transaction(): the check may refuse too much,
    never too little.

    The body of a procedure (CREATE PROCEDURE ... AS BEGIN_PROC ...
    END_PROC) is raw text with its own END: only that body region is
    exempt. Review B1 of PR #1112: an exemption of the whole text let
    "CREATE TABLE begin_proc_log(a int); COMMIT" end the block in the
    middle. Every statement around a body is still checked."""
    if not _TX_ANY_END_WORD_RE.search(sql):
        return False
    try:
        code = _mask_proc_bodies(sql)
        starts = [0] + [k + 1 for k in _code_positions(code, ";")]
    except SmartWireError:
        return True
    return any(_first_keyword(code[k:]) in ("COMMIT", "END", "ROLLBACK", "ABORT") for k in starts)


def _no_verbatim(p: str) -> str:
    """A Windows path without the verbatim prefix \\\\?\\ (or \\\\?\\UNC\\).
    The prefix is for the Win32 API only. The driver puts paths into SQL,
    NPS sends them back in its file requests, and the driver compares the
    two: both sides must have one form (review of the Rust port #1118). A
    POSIX path never starts with a backslash, so this changes nothing
    there."""
    if p.startswith("\\\\?\\UNC\\"):
        return "\\\\" + p[8:]
    if p.startswith("\\\\?\\"):
        return p[4:]
    return p


def _realpath(p: str) -> str:
    """WINDOWS CONTAINMENT (review of #1126): realpath with the verbatim
    prefix stripped BEFORE and AFTER the resolve. Windows does not normalise
    a \\\\?\\ path, so '..' stays in it: \\\\?\\C:\\root\\..\\..\\evil
    resolved to itself, the strip after it gave C:\\root\\..\\..\\evil, and
    that text starts with C:\\root\\ and passed the inside-root check. With
    the strip first, the resolve removes the '..' (C:\\evil). The strip
    after the resolve removes a prefix that realpath adds (a long path).
    Every containment and file check of the driver resolves here, so every
    compare has one normalised form."""
    return _no_verbatim(_os.path.realpath(_no_verbatim(p)))


_LOG_NAME_TRIES = 1000


def _open_unique(path, opener):
    """#656 (owner decision): open a server-named log, bad-row or statistics
    file exclusively. When the name exists (a file, a link or a directory),
    try path.2, path.3 and so on: the old file is never appended to,
    replaced or followed, and no log is lost. Returns (file or None, name)."""
    last = None
    for n in range(1, _LOG_NAME_TRIES + 1):
        name = path if n == 1 else f"{path}.{n}"
        try:
            return opener(name), name
        except FileExistsError as exc:
            last = exc
    raise last


def _truncate_regular(f):
    """#466: empty an opened regular file (not a FIFO) before the unload."""
    import stat as _stat
    if _stat.S_ISREG(_os.fstat(f.fileno()).st_mode):
        f.truncate(0)
    return f


# The text of a SET DATESTYLE statement can hide in no other way than in
# these words: SET, then DATESTYLE or SESSION/LOCAL DATESTYLE.
_SET_SCOPE_WORDS = ("SESSION", "LOCAL")
_DATESTYLE_REFUSED = (
    "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in "
    "the ISO style only, and another DateStyle makes it decode dates wrongly "
    "(#488); nothing was sent. Format a date in SQL with TO_CHAR.")


def _statement_heads(sql: str, count: int) -> list:
    """The first `count` tokens of each statement of the SQL text, with the
    lexer rules of _code_positions: a ';' outside literals, quoted
    identifiers and comments ends a statement; a comment (a '--' comment
    ends at CR or LF, a block comment nests) is a separator and no token.
    A word is upper case; a quoted identifier is its name, upper case (the
    check may refuse too much, never too little); a literal is the token
    "'"; another character is itself. An unterminated literal, quoted
    identifier or block comment raises SmartWireError."""
    heads, cur, i, n = [], [], 0, len(sql)
    while i < n:
        c = sql[i]
        if c in "'\"":
            j = i + 1
            while True:
                k = sql.find(c, j)
                if k < 0:
                    kind = "string literal" if c == "'" else "quoted identifier"
                    raise SmartWireError(f"unterminated {kind} at offset {i}")
                if k + 1 < n and sql[k + 1] == c:
                    j = k + 2
                    continue
                break
            tok = "'" if c == "'" else sql[i + 1:k].replace('""', '"').upper()
            i = k + 1
        elif sql.startswith("--", i):
            i = _line_comment_end(sql, i)
            continue
        elif sql.startswith("/*", i):
            k = _block_comment_end(sql, i)
            if k < 0:
                raise SmartWireError(f"unterminated /* comment at offset {i}")
            i = k
            continue
        elif c == ";":
            heads.append(cur)
            cur = []
            i += 1
            continue
        elif c.isspace():
            i += 1
            continue
        elif c.isalnum() or c == "_":
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] in "_$"):
                j += 1
            tok = sql[i:j].upper()
            i = j
        else:
            tok = c
            i += 1
        if len(cur) < count:
            cur.append(tok)
    heads.append(cur)
    return heads


def _sets_datestyle(sql: str) -> bool:
    """#488: True when a statement of the SQL text is SET DATESTYLE (also
    SET SESSION or SET LOCAL DATESTYLE). The check reads the statements
    with the code scanner of the driver, so a comment between the words
    ('SET /* c */ DATESTYLE', 'SET --c' CR 'DATESTYLE') does not hide the
    statement: the server reads a comment as a blank. The old regular
    expression allowed comments only before SET, and ended a '--' comment
    at LF only. Text that cannot be split counts as a SET DATESTYLE when
    the words SET and DATESTYLE occur anywhere: the check may refuse too
    much, never too little."""
    upper = sql.upper()
    if "DATESTYLE" not in upper:
        return False
    try:
        heads = _statement_heads(sql, 3)
    except SmartWireError:
        return re.search(r"\bSET\b", upper) is not None
    for h in heads:
        if h[:1] != ["SET"]:
            continue
        if h[1:2] == ["DATESTYLE"] or (h[1:2] and h[1] in _SET_SCOPE_WORDS
                                       and h[2:3] == ["DATESTYLE"]):
            return True
    return False


def _code_positions(sql: str, chars: str) -> list:
    """Indexes of each character of `chars` outside literals, quoted
    identifiers and comments. The rules of _placeholder_positions."""
    pos, i, n = [], 0, len(sql)
    while i < n:
        c = sql[i]
        if c in "'\"":
            j = i + 1
            while True:
                k = sql.find(c, j)
                if k < 0:
                    kind = "string literal" if c == "'" else "quoted identifier"
                    raise SmartWireError(f"unterminated {kind} at offset {i}")
                if k + 1 < n and sql[k + 1] == c:
                    j = k + 2
                    continue
                i = k + 1
                break
        elif sql.startswith("--", i):
            i = _line_comment_end(sql, i)
        elif sql.startswith("/*", i):
            k = _block_comment_end(sql, i)
            if k < 0:
                raise SmartWireError(f"unterminated /* comment at offset {i}")
            i = k
        else:
            if c in chars:
                pos.append(i)
            i += 1
    return pos


def _render_params(sql: str, params: Sequence) -> str:
    """Render '?' placeholders as literals; see _placeholder_positions."""
    out, prev, p = [], 0, 0
    for i in _placeholder_positions(sql):
        if p >= len(params):
            raise SmartWireError(f"parameter {p + 1} not supplied")
        out.append(sql[prev:i])
        out.append(_literal(params[p]))
        p += 1
        prev = i + 1
    out.append(sql[prev:])
    if p != len(params):
        raise SmartWireError(f"{len(params)} parameters supplied but {p} placeholders")
    return "".join(out)


def _warn_unverified_tls_once() -> None:
    """Once per PROCESS, not per connection: a pool opening hundreds of
    connections must not bury the log, but the operator must still be told the
    channel is unauthenticated."""
    global _TLS_WARNED
    if _TLS_WARNED:
        return
    _TLS_WARNED = True
    print("smartwire: WARNING - TLS is encrypting this connection but NOT "
          "verifying the server certificate, so it is not protected against an "
          "active man-in-the-middle. Fix: ssl_verify=\"ca\" with "
          "ssl_root_cert=<pem>, pinning the appliance certificate from "
          "<data-dir>/security/server-cert.pem.", file=_sys.stderr)


# #179: OpenSSL reasons for a protocol-version failure. An NPS 7.x rack with
# only "ssl = true" offers SSLv3/TLS 1.0 and fails with one of these.
_TLS_VERSION_REASONS = {"UNSUPPORTED_PROTOCOL", "TLSV1_ALERT_PROTOCOL_VERSION",
                        "NO_PROTOCOLS_AVAILABLE"}
# Not a version refusal: the bytes after 'S' were not TLS at all (a
# plaintext error frame, a proxy, a wrong port).
_TLS_NOT_TLS_REASONS = {"WRONG_VERSION_NUMBER", "WRONG_SSL_VERSION", "RECORD_LAYER_FAILURE",
                        "PACKET_LENGTH_TOO_LONG", "HTTP_REQUEST", "UNKNOWN_PROTOCOL"}


def _ssl_reason(e):
    """The OpenSSL reason of an SSLError as UPPER_SNAKE text.

    Python leaves e.reason empty for a reason code it does not know (OpenSSL
    3.2+ "record layer failure" gives "[SSL] record layer failure (_ssl.c:N)").
    Then the reason comes from the message text.
    """
    reason = getattr(e, "reason", None)
    if reason:
        return reason.upper()
    text = str(e)
    if "]" in text:
        text = text.split("]", 1)[1]
    text = text.split("(", 1)[0].strip()
    return text.upper().replace(" ", "_")


def _forward_secret(protocol: str, cipher: str) -> bool:
    """#134: True when the TLS session has forward secrecy. TLS 1.3 always
    has it. Below TLS 1.3 only an ephemeral Diffie-Hellman key exchange
    has it: OpenSSL names ECDHE-*, DHE-* and the old EDH-*. A name without
    them (for example AES256-SHA256, which NPS 7.2 negotiates) is static
    RSA key transport."""
    if protocol == "TLSv1.3":
        return True
    c = (cipher or "").upper()
    return c.startswith(("ECDHE-", "DHE-", "EDH-"))


def _check_tls_options(ssl_verify, ssl_root_cert):
    """#751: check ssl_verify and ssl_root_cert before any network I/O and
    return them normalised as (mode, root_cert).

    Before, an empty value read as "not set": ssl_root_cert="" or
    ssl_verify="" (a config file with an unset variable) gave a TLS session
    with NO certificate check, and the caller did not know. A bool raised a
    raw AttributeError. A wrong value must fail, never weaken the check, so
    only None means "not set"."""
    if ssl_verify is None:
        mode = "none"
    elif isinstance(ssl_verify, str) and ssl_verify.strip().lower() in ("none", "ca", "full"):
        mode = ssl_verify.strip().lower()
    else:
        raise SmartWireError(
            f'ssl_verify must be "none", "ca" or "full" (got {ssl_verify!r}); no connection'
            ' was opened. Use "ca" with ssl_root_cert for a self-signed appliance'
            ' certificate.')
    root = ssl_root_cert
    if root is not None:
        if isinstance(root, _os.PathLike):
            root = _os.fspath(root)
        if not isinstance(root, str) or not root.strip():
            raise SmartWireError(
                f"ssl_root_cert must be the path of a PEM file, or None for no certificate"
                f" (got {ssl_root_cert!r}); no connection was opened")
        # Naming a certificate to trust and then not verifying against it is
        # never what anyone means, so a root cert on its own implies "ca".
        if mode == "none":
            mode = "ca"
    return mode, root


def _build_ssl_context(ssl_verify, ssl_root_cert):
    """Build the client SSL context for the requested verification mode."""
    mode = (ssl_verify or "none").strip().lower()
    # Naming a certificate to trust and then not verifying against it is never
    # what anyone means, so a root cert on its own implies "ca".
    if mode == "none" and ssl_root_cert:
        mode = "ca"
    if mode not in ("none", "ca", "full"):
        raise SmartWireError(
            f'ssl_verify must be none, ca or full (got {ssl_verify!r}). Use "ca" '
            'with ssl_root_cert for a self-signed appliance certificate; "full" '
            "also checks the hostname and cannot pass against a stock appliance "
            "certificate.")

    ctx = _ssl.SSLContext(_ssl.PROTOCOL_TLS_CLIENT)
    # #179 (owner decision 2026-12-07): TLS 1.2 is the floor, and the OpenSSL
    # security level is 1, never 0. AES256-SHA256 is named explicitly: NPS
    # 7.2 negotiates this static-RSA suite, and a system policy may leave it
    # out of DEFAULT. (The forward-secrecy check of #134 warns about it.)
    ctx.minimum_version = _ssl.TLSVersion.TLSv1_2
    ctx.set_ciphers("DEFAULT:AES256-SHA256@SECLEVEL=1")

    if mode == "none":
        ctx.check_hostname = False
        ctx.verify_mode = _ssl.CERT_NONE
        _warn_unverified_tls_once()
        return ctx

    # check_hostname must be cleared BEFORE verify_mode is set, or Python
    # refuses the combination.
    ctx.check_hostname = (mode == "full")
    ctx.verify_mode = _ssl.CERT_REQUIRED
    if ssl_root_cert:
        try:
            ctx.load_verify_locations(cafile=ssl_root_cert)
        except OSError as e:
            raise SmartWireError(
                f"ssl_root_cert={ssl_root_cert!r} could not be loaded as a PEM "
                f"certificate: {e}") from e
        # Treat the pinned certificate as a trust ANCHOR in its own right.
        # Appliance certificates are not necessarily self-signed (one measured
        # is a leaf CN=PSPL issued by CN=NTZA, sent with no intermediate), so
        # without this the chain cannot be built to anything trusted and pinning
        # the certificate the appliance actually presented fails. Same reason
        # the C and Rust ports set X509_V_FLAG_PARTIAL_CHAIN.
        if hasattr(_ssl, "VERIFY_X509_PARTIAL_CHAIN"):
            ctx.verify_flags |= _ssl.VERIFY_X509_PARTIAL_CHAIN
    else:
        ctx.load_default_certs()
    return ctx


# #257: TCP keepalive tuning. NPS sends no signal when a connection dies.
# SO_KEEPALIVE alone waits for the OS default before the first probe (7200 s
# on Linux and macOS), so a dead peer of an idle connection stayed unknown
# for more than 2 hours. idle 60 s + 4 probes 15 s apart find it in about
# 2 minutes. The bounds are the Linux limits; a value outside them would
# fail in setsockopt after the connect. The option names are the same as in
# the smartwire (sync) driver.
_TCP_KEEPALIVE_DEFAULTS = (("tcp_keepalive_idle", 60, 32767),
                           ("tcp_keepalive_interval", 15, 32767),
                           ("tcp_keepalive_count", 4, 127))
_MACOS_TCP_KEEPALIVE = 0x10   # <netinet/tcp.h>; Python < 3.10 lacks the name


def _keepalive_flag(value) -> bool:
    """#450: tcp_keepalive as a bool; anything unknown raises before I/O."""
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        v = value.strip().lower()
        if v in ("true", "1", "yes", "on"):
            return True
        if v in ("false", "0", "no", "off"):
            return False
    raise SmartWireError(f"tcp_keepalive must be true or false (got {value!r}); "
                         "no connection was opened")


def _bool_option(name: str, value) -> bool:
    """#656: a boolean connect option: a bool, 0/1, or the strings
    true/false, 1/0, yes/no, on/off; None is False. Anything else raises
    before I/O (as smartwire-python parse_bool_option)."""
    if value is None:
        return False
    if isinstance(value, bool):
        return value
    if isinstance(value, int) and value in (0, 1):
        return bool(value)
    if isinstance(value, str):
        v = value.strip().lower()
        if v in ("true", "1", "yes", "on"):
            return True
        if v in ("false", "0", "no", "off", ""):
            return False
    raise SmartWireError(f"{name} must be true or false (got {value!r}); "
                         "no connection was opened")


def _check_keepalive_options(values) -> List[int]:
    """#257: each option is an integer 1..max (bool and str refused), checked
    before any network I/O."""
    out = []
    for (name, _default, top), value in zip(_TCP_KEEPALIVE_DEFAULTS, values):
        if (not isinstance(value, numbers.Integral) or isinstance(value, bool)
                or not 1 <= int(value) <= top):
            raise SmartWireError(f"{name} must be an integer from 1 to {top} (got {value!r});"
                                 " no connection was opened")
        out.append(int(value))
    return out


def _set_tcp_keepalive(sock, idle: int, interval: int, count: int,
                       platform: str = _sys.platform, sockmod=_socket) -> List[str]:
    """#257: turn SO_KEEPALIVE on, then set idle (s), interval (s) and probe
    count with the platform calls. Returns the option names that the platform
    cannot set (they keep the OS default) and logs them at WARNING.

    - Linux: TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT.
    - macOS: TCP_KEEPALIVE is the idle time; TCP_KEEPINTVL and TCP_KEEPCNT.
    - Windows 10 1709+: the three socket options. Older Windows:
      SIO_KEEPALIVE_VALS sets idle and interval (in ms); the probe count is
      fixed by Windows and cannot be set."""
    sock.setsockopt(sockmod.SOL_SOCKET, sockmod.SO_KEEPALIVE, 1)
    tcp = sockmod.IPPROTO_TCP
    idle_opt = getattr(sockmod, "TCP_KEEPIDLE", None)
    if idle_opt is None and platform == "darwin":
        idle_opt = getattr(sockmod, "TCP_KEEPALIVE", _MACOS_TCP_KEEPALIVE)
    wanted = (("tcp_keepalive_idle", idle_opt, idle),
              ("tcp_keepalive_interval", getattr(sockmod, "TCP_KEEPINTVL", None), interval),
              ("tcp_keepalive_count", getattr(sockmod, "TCP_KEEPCNT", None), count))
    missing = [name for name, opt, _v in wanted if opt is None]
    vals = getattr(sockmod, "SIO_KEEPALIVE_VALS", None)
    if (platform == "win32" and vals is not None
            and ("tcp_keepalive_idle" in missing or "tcp_keepalive_interval" in missing)):
        # Older Windows: one ioctl for on/idle/interval. The asyncio socket
        # wrapper has no ioctl; use the real socket behind it.
        getattr(sock, "_sock", sock).ioctl(vals, (1, idle * 1000, interval * 1000))
        missing = [m for m in missing if m == "tcp_keepalive_count"]
        wanted = [w for w in wanted if w[0] == "tcp_keepalive_count"]
    for _name, opt, value in wanted:
        if opt is not None:
            sock.setsockopt(tcp, opt, value)
    if missing:
        _log.warning("smartwire_async: TCP keepalive: this platform (%s) cannot set %s; the OS"
                     " default applies", platform, ", ".join(missing))
    return missing


def _check_query_timeout(value, source: str) -> float:
    """#978: query_timeout must be a finite number of seconds in the range
    of the query_timeout row of the session catalog (the same limits as the
    session setting, and as smartwire-python #448). 0 means no limit."""
    try:
        row = _session.load_catalog().get("query_timeout") or {}
    except _session.SettingError as e:
        raise SmartWireError(str(e)) from None
    low, high = row.get("min", 0), row.get("max")
    if (isinstance(value, bool) or not isinstance(value, numbers.Real)
            or not math.isfinite(value) or value < low
            or (high is not None and value > high)):
        raise SmartWireError(f"query_timeout (from {source}) must be a number of seconds from"
                             f" {low} to {high} (0 means no limit), not {value!r}")
    return float(value)


async def _apply_session_settings(c: "Connection", settings: list) -> None:
    """#978: run the active 'set' rows in rule_order, one statement each
    (docs/session-settings.md section 6). A failed statement is never
    skipped: it fails connect(), which closes the socket. The server has
    answered the statement, so the close is not mid-query."""
    for row, sql, checked, source in _session.statements(settings):
        try:
            await c.query(sql)
        except SmartWireError as e:
            raise SmartWireError(f"session setting '{row['name']}' failed: {e} (from {source})",
                                 sqlstate=e.sqlstate) from e
        _log.debug("smartwire_async: session setting %s = %r applied (from %s)",
                   row["name"], checked, source)
    for row, checked, _lit, source in settings:
        if row["apply"] == "client" and _session.normalise(row["name"]) == "query_timeout":
            c._query_timeout = _check_query_timeout(checked, source)
            c._query_timeout_source = source
    c._session_query_timeout = (c._query_timeout, c._query_timeout_source)


async def connect(*, host: str, database: str, user: str, password: str = None,
                  port: int = 5480, security_level: int = 0,
                  kerberos: bool = False,
                  ssl_verify: str = "none",
                  ssl_root_cert: str = None,
                  local_data_dir: str = None,
                  require_forward_secrecy: bool = False,
                  tcp_keepalive: bool = True,
                  tcp_keepalive_idle: int = 60,
                  tcp_keepalive_interval: int = 15,
                  tcp_keepalive_count: int = 4,
                  text_values: bool = False,
                  char_varchar_encoding: str = "latin9",
                  json_encoding: str = "auto",
                  drain_timeout: float = 60.0,
                  unload_overwrite: bool = False,
                  unload_timestamp: bool = False,
                  session: Optional[dict] = None,
                  on_connect: Optional[Callable] = None) -> Connection:
    """Open a connection. security_level: 0 prefer unsecured (default),
    1 only unsecured, 2 prefer TLS, 3 only TLS. Any other value raises
    SmartWireError before any network I/O (#233). A failed or cancelled
    connect() closes its socket before the error reaches the caller.

    tcp_keepalive (#257): True (default) turns TCP keepalive on, with
      tcp_keepalive_idle 60 s, tcp_keepalive_interval 15 s and
      tcp_keepalive_count 4 probes: a dead NPS of an idle connection shows
      in about 2 minutes (the OS default is over 2 hours). False leaves the
      socket as the OS makes it. The three values are integers; a bad value
      raises SmartWireError before any network I/O. A platform that cannot
      set a value logs a WARNING and keeps its default. Same names as the
      smartwire (sync) driver.

    ssl_verify (GH #3): "none" (default), "ca" or "full".
      none -- encrypt without verifying the certificate.
      ca   -- validate the chain against ssl_root_cert, or the system trust
              store when that is not given.
      full -- "ca" plus hostname/IP checking.
    ssl_root_cert: PEM file holding the appliance certificate or its CA;
      setting it implies ssl_verify="ca" (never "full").
    A certificate check needs TLS (#752): with security_level=0 the
      driver asks for TLS as level 2 does; security_level=1 raises
      SmartWireError before any network I/O. An empty or non-text value of
      either option raises SmartWireError (#751); None means "not set".

    unload_overwrite (#656): False (the default) refuses an unload to a client
    file that exists (the file stays as it was; the query raises after the
    server answer). True replaces the file, never through a link.
    unload_timestamp (#656): True writes an unload whose file exists to
    NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ..., with a WARNING and
    a notice; unload_overwrite wins. A FIFO is always written. A log, bad-row or statistics file never replaces or
    extends a file that exists: it gets a fresh name (T.nzlog.2), and the
    WARNING and the notice name it.
    local_data_dir (GH #5): confine external-table local file I/O to this
      directory. None (the default) leaves behaviour unchanged. Honest threat
      model: the path arrives in the appliance's external-table handshake, echoed
      from the caller's OWN DATAOBJECT clause, so under the normal trust model it
      is not attacker-controlled and this is NOT a live vulnerability. It is
      defence-in-depth against a COMPROMISED OR SPOOFED appliance — a real
      scenario precisely because certificate verification is off by default,
      which lets a man-in-the-middle choose these paths.

    The default is "none" for COMPATIBILITY, not preference: appliances ship
    certificates that no trust store contains and which are, in the field,
    long expired, so verifying by default would break every working
    security_level 2/3 connection the moment someone upgraded this package.
    Unverified TLS gives confidentiality against a passive observer but NO
    protection against an active man-in-the-middle, so it warns once per
    process. A three-way rather than a boolean because a stock appliance
    certificate cannot satisfy hostname checking, so a boolean "verify" would
    offer a secure mode that is impossible to use.

    require_forward_secrecy (#134): False (default) connects to a TLS
      session without forward secrecy (TLS 1.2 with RSA key exchange, as NPS
      7.2 negotiates) and logs one WARNING for the connection. True refuses
      such a session: the driver closes the socket before the login sends
      any user name, password or Kerberos token. The option demands TLS: a
      cleartext session is worse than a TLS session without forward
      secrecy. With security_level=0 (the default) the option asks for TLS
      as level 2 does. With security_level=1 (never TLS) connect() refuses
      before any network I/O; when the server declines TLS ('N') it refuses
      before any login byte.

    kerberos=True: authenticate from the caller's Kerberos ticket cache
    (kinit) instead of a password — password is ignored in this mode. An
    explicit opt-in: a caller who did not pass kerberos=True gets a clear
    error if the server offers a Kerberos auth code anyway (never a
    silent GSSAPI attempt behind a supplied password), and a caller who
    did gets a clear error if the server does not offer one (e.g. this
    user is not Kerberos-mapped on this appliance). Kerberos is a RUNTIME
    capability only (ctypes against the system libgssapi_krb5.so.2) — it
    adds no new hard dependency; a host with no Kerberos runtime still
    connects with a password identically to before.

    char_varchar_encoding (#945, default "latin9"): the encoding of the
    bytes of CHAR, VARCHAR and VARFIXEDCHAR values. "latin9" (ISO-8859-15,
    what NPS stores), "latin1" (ISO-8859-1) or "utf8", case-insensitive;
    the spellings "latin-9", "iso-8859-15", "latin", "iso-8859-1" and
    "utf-8" work too. NCHAR and NVARCHAR stay UTF-8. Any other value
    raises SmartWireError before any network I/O. With "utf8", bytes that
    are not valid UTF-8 raise SmartWireError (sqlstate 22021) after the
    end of the answer; the connection stays usable, and the bad value stays
    raw bytes in e.results. An untyped literal (the unknown type) decodes
    with this encoding too.

    json_encoding (#1063, default "auto"): the decode of JSON, JSONB and
    JSONPATH values. NPS 11.2 sends LATIN9 bytes when every character of
    the value exists in LATIN9, and UTF-8 bytes otherwise, with no marker.
    "auto" decodes as UTF-8 and, when the bytes are not valid UTF-8, as
    LATIN9; it never raises 22021. "utf8" is strict UTF-8 (bad bytes raise
    22021 after the end of the answer). "latin9" always decodes as LATIN9.
    Any other value raises SmartWireError before any network I/O. Server
    limit: with "auto", a LATIN9 value whose bytes are also valid UTF-8
    ("Ã©", bytes c3 a9) reads as the UTF-8 character ("é").

    drain_timeout (#816, default 60 s): after an early end of a stream
    (aclose(), the end of `async with`, conn.close(), a dropped stream), the
    driver reads the rest of the answer with no cancel. When the server
    sends no message for drain_timeout seconds, the driver closes the
    connection and raises. The limit starts again at each message. It also
    applies before the first message: a sort longer than drain_timeout
    then fails. Raise it when you expect long sorts.

    session (#978): NPS session settings, as a dict such as
    {"time_zone": "Europe/Warsaw", "client_application_name": "etl",
    "query_timeout": 300}. The names and values are the rows of the shared
    catalog session-settings.json (docs/session-settings.md), the same as
    in smartwire-python. The machine file, the user file and the
    SMARTWIRE_SESSION_* environment variables apply too; this argument wins.
    A bad name, value or file raises SmartWireError before any network
    I/O. The driver runs each SET after login; a failed SET fails connect()
    and closes the socket. query_timeout becomes Connection.query_timeout.

    on_connect (CATALOG-AND-LOAD.md section 6): a callable that gets the
    new connection after the login (and after the session settings) and
    before connect() returns, for example to set the session up. It may be
    a plain function or an async function; the driver awaits an awaitable
    result. A value that is not callable raises SmartWireError before any
    network I/O. When the callable raises, the driver closes the connection
    and the error goes to the caller. It must not leave a transaction open:
    commit() or rollback() in it, or connect() closes the connection and
    raises. In a pool, the statements of on_connect belong to the base
    state of each new connection: the pool does not count them as a session
    change."""
    _check_on_connect(on_connect)
    # #233: a security option must fail closed, before any network I/O.
    # Unchecked, 9 hung for ever, -1 gave a CLEARTEXT session and "2" a
    # struct.error. Only the integers 0 to 3 pass. bool is an int subclass
    # and is refused by name; an integer type such as numpy.int64
    # (__index__) passes and becomes a plain int. Same rule as
    # smartwire-python (#231).
    level = None
    if not isinstance(security_level, (bool, str, bytes, float)):
        try:
            level = operator.index(security_level)
        except TypeError:
            level = None
    if level not in (0, 1, 2, 3):
        raise SmartWireError(f"security_level must be the integer 0, 1, 2 or 3 (got"
                             f" {security_level!r}); no connection was opened")
    security_level = int(level)
    # #447: a port outside 1..65535 wrapped modulo 65536 in the socket layer
    # (70000 dialled 4464), and a string port was accepted. Refuse both
    # before any network I/O, as for security_level above.
    pnum = None
    if not isinstance(port, (bool, str, bytes, float)):
        try:
            pnum = operator.index(port)
        except TypeError:
            pnum = None
    if pnum is None or not 1 <= pnum <= 65535:
        raise SmartWireError(f"port must be an integer from 1 to 65535 (got {port!r});"
                             " no connection was opened")
    port = int(pnum)
    # #453: a bool only. "no" is truthy, so a string would read as True.
    if not isinstance(text_values, bool):
        raise SmartWireError(f"text_values must be True or False (got {text_values!r});"
                             " no connection was opened")
    # #945: an unknown encoding fails here, never falls back to LATIN9.
    char_codec = _check_char_encoding(char_varchar_encoding)
    json_mode = _check_json_encoding(json_encoding)     # #1063
    # #257: checked before any network I/O.
    # #450: a truth test made any non-empty string ("no", "off") turn
    # keepalive ON. Accept a bool or true/false/1/0/yes/no/on/off only.
    tcp_keepalive = _keepalive_flag(tcp_keepalive)
    # #656 review: the same rule as smartwire-python parse_bool_option; a
    # typo ("ture") raises before any network I/O, never reads as False.
    unload_overwrite = _bool_option("unload_overwrite", unload_overwrite)
    unload_timestamp = _bool_option("unload_timestamp", unload_timestamp)
    # #751: an empty or a non-text TLS option must fail here, never turn
    # the certificate check off.
    ssl_verify, ssl_root_cert = _check_tls_options(ssl_verify, ssl_root_cert)
    if isinstance(drain_timeout, bool) or not isinstance(drain_timeout, (int, float)) \
            or not drain_timeout > 0 or drain_timeout != drain_timeout:
        raise ValueError(f"drain_timeout must be a number of seconds above 0, not {drain_timeout!r}")
    keepalive_tuning = _check_keepalive_options(
        (tcp_keepalive_idle, tcp_keepalive_interval, tcp_keepalive_count))
    # #978: resolved and checked before any network I/O (docs section 4): a
    # bad name, value or file fails here, and no socket is opened.
    try:
        settings = _session.resolve(host, port, database, session,
                                    log=logging.getLogger("smartwire_async.session"))
    except _session.SettingError as e:
        raise SmartWireError(str(e)) from None
    if require_forward_secrecy and security_level == 1:
        # #134 amendment: level 1 never attempts TLS. Refuse before any I/O.
        raise SmartWireError(_FS_NEEDS_TLS)
    if require_forward_secrecy and security_level == 0:
        # #134 amendment 2: at "prefer unsecured" the server answers 'N', and
        # the option would refuse a server that offers TLS. Ask for TLS, as
        # level 2 ("prefer secured") does.
        security_level = 2
    if ssl_verify != "none":
        # #752: a certificate check (ssl_verify "ca"/"full", or ssl_root_cert,
        # which implies "ca") needs a TLS session. Before, the driver sent
        # level 0 or 1, the server correctly answered 'N', and the error
        # blamed an on-path attacker. Level 1 contradicts the check: refuse
        # before any network I/O. Level 0 asks for TLS, as level 2 does (the
        # same rule as #134 above and JDBC #463). The 'N' guard in _login
        # still refuses cleartext, so this never weakens the check.
        if security_level == 1:
            raise SmartWireError(
                f"ssl_verify={ssl_verify}{' with ssl_root_cert' if ssl_root_cert else ''} needs"
                " TLS, but security_level=1 allows only cleartext; use security_level 2 or 3,"
                " or remove the certificate options. No connection was opened.")
        if security_level == 0:
            security_level = 2
    reader, writer = await asyncio.open_connection(host, port)
    c = None
    try:
        sock = writer.get_extra_info("socket")
        if sock is not None:
            sock.setsockopt(_socket.IPPROTO_TCP, _socket.TCP_NODELAY, 1)
            if tcp_keepalive:
                # #257: without the tuning the OS default applies (7200 s
                # idle on Linux): a dead NPS of an idle connection stays
                # unknown for over 2 hours.
                _set_tcp_keepalive(sock, *keepalive_tuning)
        c = Connection(reader, writer, host, database, user)
        c.port = port
        c._text_values = text_values         # #453
        c._char_varchar_encoding = char_codec   # #945, checked above
        c._json_encoding = json_mode            # #1063, checked above
        c._drain_timeout = float(drain_timeout)   # #816
        c._unload_overwrite = unload_overwrite   # #656, checked above
        c._unload_timestamp = unload_timestamp   # #656, checked above
        c._local_data_dir = local_data_dir   # GH #5; None = unrestricted
        c._ext_refused = None
        await _login(c, reader, writer, host=host, database=database, user=user,
                     password=password, security_level=security_level, kerberos=kerberos,
                     ssl_verify=ssl_verify, ssl_root_cert=ssl_root_cert,
                     require_forward_secrecy=require_forward_secrecy)
        await _apply_session_settings(c, settings)    # #978: after the bootstrap SETs
        if on_connect is not None:
            # Section 6: the setup of the caller. A failure takes the
            # except branches below: the socket closes, the error goes on.
            done = on_connect(c)
            if inspect.isawaitable(done):
                await done
            if c._in_tx or c._tx_failed:
                # The first statement of the caller would join this
                # transaction, and a pool would roll back the setup.
                raise SmartWireError("on_connect left a transaction open: call commit() or"
                                     " rollback() in on_connect", sqlstate="25001")
    except ConnectionError as e:
        # #447: a TCP reset in the login phase escaped as a raw OSError.
        # The caller catches SmartWireError, so wrap it (and still close).
        _close_failed_connect(c, writer)
        raise SmartWireError(f"connection to {host}:{port} failed during login: {e}") from e
    except BaseException:
        # #233: a cancel, a timeout (asyncio.wait_for), a handshake, TLS or
        # authentication error left the socket open: one leaked socket and
        # one half-open server session per failed attempt. Close it before
        # the error reaches the caller.
        _close_failed_connect(c, writer)
        raise
    return c


def _check_on_connect(on_connect) -> None:
    """Section 6: a wrong on_connect fails before any network I/O."""
    if on_connect is not None and not callable(on_connect):
        raise SmartWireError("on_connect must be a callable that takes the connection (got"
                             f" {on_connect!r}); no connection was opened")


def _close_failed_connect(c: Optional[Connection], writer: asyncio.StreamWriter) -> None:
    """#233: close the socket of a connect() that failed or was cancelled."""
    if c is None:
        writer.close()
    elif c._recovery is not None and not c._recovery.done():
        # #188: a session bootstrap statement (set nz_encoding, ...) was
        # cancelled and may still run. The drain task sends the cancel
        # request first and closes the socket when it ends.
        c._close_after_recovery = True
    elif not c._closed:
        c._abandon()


async def _run_kerberos(c: Connection, code: int) -> None:
    """#447: a Kerberos error before the first token (no ticket cache, an
    expired ticket, an unknown SPN) was a raw _kerberos.KerberosError that
    a caller of connect() does not catch. Wrap it."""
    try:
        if code == _AUTH_KRB5:
            await c._kerberos_sendauth()
        else:
            await c._kerberos_gss()
    except _kerberos.KerberosError as e:
        raise SmartWireError(str(e)) from e


async def _send_password_auth(c: Connection, code: int, password: Optional[str]) -> None:
    """The password answer. #447: password=None gave an AttributeError."""
    if password is None:
        raise SmartWireError("the server asks for a password but no password was provided")
    if code == _AUTH_PASSWORD:
        await c._send(password.encode() + b"\0")
        return
    salt = await c._read_n(2)
    alg = hashlib.md5 if code == _AUTH_MD5 else hashlib.sha256
    digest = alg(salt + password.encode()).digest()
    b64 = base64.b64encode(digest).decode().rstrip("=")
    await c._send(b64.encode() + b"\0")


async def _login(c: Connection, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, *,
                 host: str, database: str, user: str, password: Optional[str],
                 security_level: int, kerberos: bool, ssl_verify: str,
                 ssl_root_cert: Optional[str], require_forward_secrecy: bool) -> None:
    """The handshake, the authentication and the session bootstrap of
    connect(). connect() closes the socket when this raises (#233)."""
    # 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
    version = 6
    await c._send(struct.pack(">hh", _HSV2_CLIENT_BEGIN, version))
    while True:
        r = await c._read_byte()
        if r == ord("N"):
            hs_version = version
            break
        if r == ord("M"):
            version = await c._read_byte() - ord("0")
            await c._send(struct.pack(">hh", _HSV2_CLIENT_BEGIN, version))
        elif r == ord("E"):
            msg = await c._read_error_body()
            raise SmartWireError(f"version negotiation: authentication failed: {msg} (frame 'E')")
        else:
            raise SmartWireError(f"version negotiation: byte 0x{r:02x}")

    # 2. database (string payloads are NUL-terminated)
    await c._send(struct.pack(">h", _HSV2_DB) + database.encode() + b"\0")
    await c._expect_n("send_database")

    # 3. secure session: 'S' = server will do TLS (send SSL_CONNECT then
    # upgrade the transport in place); 'N' = proceed in the clear.
    await c._send(struct.pack(">hi", _HSV2_SSL_NEGOTIATE, security_level))
    sec = await c._read_byte()
    # The answer byte arrives in CLEARTEXT, before any TLS exists: an on-path
    # attacker can flip 'S' to 'N' and strip the encryption the caller
    # demanded. Level 3 means "only secured session" -- accepting 'N' under
    # it silently voided that guarantee (and any ssl_verify with it).
    if sec == ord("N") and security_level >= 3:
        raise SmartWireError(
            "server (or an on-path attacker) refused TLS ('N') but "
            "security_level=3 requires a secured session; refusing to "
            "continue in cleartext")
    # GH #61: a caller who asked for certificate verification asked for TLS;
    # 'N' would skip the check entirely. Same rule as the C/Rust/Go drivers.
    if sec == ord("N") and ((ssl_verify or "none").strip().lower() != "none"
                            or ssl_root_cert):
        raise SmartWireError(
            "server (or an on-path attacker) refused TLS ('N') but "
            "ssl_verify/ssl_root_cert requires a verified TLS session; "
            "refusing to continue in cleartext")
    if sec == ord("N") and require_forward_secrecy:
        # #134 amendment: the caller asked for forward secrecy, so cleartext
        # is refused. Close before any login byte (user, password, token).
        c._abandon()
        raise SmartWireError(_FS_NEEDS_TLS)
    if sec == ord("S"):
        await c._send(struct.pack(">hi", _HSV2_SSL_CONNECT, 0))
        ctx = _build_ssl_context(ssl_verify, ssl_root_cert)
        loop = asyncio.get_event_loop()
        transport = writer.transport
        protocol = transport.get_protocol()
        try:
            new_transport = await loop.start_tls(transport, protocol, ctx,
                                                 server_hostname=host)
        except _ssl.SSLError as e:
            # Never go on in cleartext: the connection is closed.
            c._abandon()
            reason = _ssl_reason(e)
            if reason in _TLS_VERSION_REASONS:
                raise SmartWireError(
                    f"TLS handshake failed: the server offers no TLS 1.2 or newer ({e});"
                    " set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart") from e
            if reason in _TLS_NOT_TLS_REASONS:
                raise SmartWireError(
                    f"TLS handshake failed: the server answered with non-TLS bytes after"
                    f" accepting TLS ({e}); check the host and port") from e
            raise SmartWireError(f"TLS handshake failed: {e}") from e
        except BaseException:
            # #179 review: a reset, an EOF or a cancel in the handshake must
            # close the transport too.
            c._abandon()
            raise
        # Python 3.9 has no StreamWriter.start_tls(); repointing the
        # transports is the documented recipe for stream-level STARTTLS.
        writer._transport = new_transport          # noqa: SLF001
        reader._transport = new_transport          # type: ignore[attr-defined]
        c._tls = True
        # #134: a session without forward secrecy can be decrypted later by
        # anyone who gets the server's RSA key. Check it BEFORE the login.
        ssl_obj = new_transport.get_extra_info("ssl_object")
        proto = ssl_obj.version() if ssl_obj is not None else None
        cipher = ssl_obj.cipher()[0] if ssl_obj is not None and ssl_obj.cipher() else None
        if not _forward_secret(proto, cipher):
            if require_forward_secrecy:
                c._abandon()
                raise SmartWireError(
                    f"TLS session without forward secrecy ({proto} {cipher}) refused:"
                    " require_forward_secrecy=True; nothing of the login was sent")
            _log.warning("smartwire_async: TLS session without forward secrecy (%s %s) to %s:"
                         " a recorded session can be decrypted later with the server's RSA key;"
                         " set require_forward_secrecy to refuse such sessions", proto, cipher, host)
    elif sec == ord("E"):
        msg = await c._read_error_body()
        raise SmartWireError(f"secure_session: authentication failed: {msg} "
                           f"(frame 'E', security_level {security_level})")
    elif sec != ord("N"):
        raise SmartWireError(f"secure_session: byte 0x{sec:02x} "
                           f"(security_level {security_level})")

    # 4. HSV2 handshake
    await c._send(struct.pack(">h", _HSV2_USER) + user.encode() + b"\0")
    await c._expect_n("USER")
    await c._send(struct.pack(">hhh", _HSV2_PROTOCOL, 3, 5))
    await c._expect_n("PROTOCOL")
    import os
    await c._send(struct.pack(">hi", _HSV2_REMOTE_PID, os.getpid()))
    await c._expect_n("REMOTE_PID")
    await c._send(struct.pack(">hh", _HSV2_CLIENT_TYPE, _CLIENT_TYPE_ODBC))
    await c._expect_n("CLIENT_TYPE")
    if hs_version == _CP_VERSION_5:
        await c._send(struct.pack(">hh", _HSV2_64BIT_VARLENA, 1))
        await c._expect_n("64BIT_VARLENA")
        c._varlena64 = True                       # #577: typmod header is 16
    await c._send(struct.pack(">h", _HSV2_CLIENT_DONE) + b"\0")  # no ack

    # 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
    # base64 with trailing '=' stripped.
    t = await c._read_byte()
    if t == ord("N"):
        t = await c._read_byte()
    if t == ord("E"):
        msg = await c._read_error_body()
        raise SmartWireError(f"auth: authentication failed: {msg} (frame 'E')")
    if t != ord("R"):
        raise SmartWireError(f"auth: expected 'R' got 0x{t:02x}")
    code = await c._read_i32()
    # A Kerberos-mapped user is offered code 2 or 7, which one depending
    # on the CLIENT_TYPE this connect() announced above (see the _AUTH_KRB5
    # comment). Handle these BEFORE the password branches: doing a
    # GSSAPI exchange for a caller who explicitly passed a password (and
    # didn't ask for Kerberos) would silently discard that password.
    if code in (_AUTH_KRB5, _AUTH_GSS):
        if not kerberos:
            # #786: NPS sends the same code for a user name that does not
            # exist; a mistyped name must not read as "use Kerberos" only.
            raise SmartWireError(
                f"the server asks for Kerberos login for user '{user}'"
                f" (authentication code {code}). NPS sends this code also"
                " when the user name does not exist: check the user name,"
                " or connect with kerberos=True to use Kerberos")
        await _run_kerberos(c, code)
        # Both exchanges consume their own 'R'+AUTH_OK on success; the
        # post-auth drain loop below resumes exactly as it does for
        # password auth.
    elif kerberos and code == _AUTH_OK:
        # (#42) A bare AUTH_OK with no Kerberos exchange proves nothing
        # about the server: any rogue server or on-path peer can send it.
        raise SmartWireError(
            "kerberos=True was requested but the server sent AUTH_OK with "
            "no Kerberos exchange; the server is not authenticated, "
            "refusing to continue")
    elif kerberos:
        # Asked for Kerberos, offered a password code: there is no
        # ticket-based path here at all — say so instead of silently
        # trying a password that may not even have been supplied.
        raise SmartWireError(
            f"kerberos=True was requested but the server offered password "
            f"auth code {code} for user '{user}' — this user is not "
            "Kerberos-mapped on this appliance")
    elif code in (_AUTH_PASSWORD, _AUTH_MD5, _AUTH_SHA256):
        await _send_password_auth(c, code, password)
    elif code != _AUTH_OK:
        raise SmartWireError(f"unsupported auth code {code}")
    # consume the auth response stream up to ReadyForQuery
    while True:
        r = await c._read_byte()
        if r not in (ord("R"), ord("N"), ord("E")):
            await c._read_n(8)
        if r == ord("R"):
            await c._read_n(4)
        elif r == ord("K"):
            # #188: BackendKeyData: int32 pid, int32 secret key. Kept for the
            # CancelRequest (docs/session-settings.md section 7).
            c._backend_key = struct.unpack(">ii", await c._read_n(8))
        elif r == ord("Z"):
            break
        elif r == ord("E"):
            # #273: a wrong database name gives the framed form, a bad
            # password the bare form: _read_error_body reads both.
            raise SmartWireError("authentication failed: " + await c._read_error_body())

    # 6. session bootstrap. #1024 (owner decision 2026-12-11): first the
    # client version, as the Go driver does. NPS 11.2 refuses JSON, JSONB
    # and JSONPATH ("Client does not support JSON datatype") to a session
    # with no or an old CLIENT_VERSION. NPS 7.2 accepts the statement.
    await c.query(f"SET CLIENT_VERSION = '{_CLIENT_VERSION}'")
    # Then UTF-8 for frontend-computed text (dbos tuples keep the stored
    # encoding — see decode paths) + ISO dates.
    await c.query("set nz_encoding to 'utf8'")
    # #488: the one SET DATESTYLE the driver sends itself.
    c._own_datestyle = True
    try:
        await c.query("set DateStyle to 'ISO'")
    finally:
        c._own_datestyle = False


# ---- connection pool (#978) ---------------------------------------------------

def _pool_size(name: str, value, low: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < low:
        raise SmartWireError(f"{name} must be an integer of {low} or more, not {value!r};"
                             " no connection was opened")
    return value


def _pool_seconds(name: str, value, zero_ok: bool) -> Optional[float]:
    if value is None:
        return None
    if (isinstance(value, bool) or not isinstance(value, numbers.Real) or not math.isfinite(value)
            or value < 0 or (value == 0 and not zero_ok)):
        raise SmartWireError(f"{name} must be a number of seconds {'of 0 or more' if zero_ok else 'above 0'}"
                             f" or None, not {value!r}; no connection was opened")
    return float(value)


class _PoolAcquire:
    """The result of Pool.acquire(): `await` it for a connection that you
    release yourself, or use it with `async with` to release at the end."""

    def __init__(self, pool: "Pool", timeout):
        self._pool = pool
        self._timeout = timeout
        self._conn: Optional[Connection] = None

    def __await__(self):
        return self._pool._acquire(self._timeout).__await__()

    async def __aenter__(self) -> Connection:
        self._conn = await self._pool._acquire(self._timeout)
        return self._conn

    async def __aexit__(self, exc_type, exc, tb) -> None:
        conn, self._conn = self._conn, None
        if conn is not None:
            await self._pool.release(conn)


class Pool:
    """#978: a pool of NPS connections for one asyncio event loop. Make it
    with create_pool(). One connection runs one statement at a time, so a
    pool is the way to run statements of several tasks at once.

    acquire() gives an idle connection (the most recently released first)
    or opens a new one up to max_size. At max_size it waits for a release;
    after acquire_timeout seconds it raises SmartWireError. A connection
    that was idle for health_check_after seconds or more gets "SELECT 1"
    first; when that fails, the pool closes it and takes another one.

    release() makes the connection clean for the next caller: it reads an
    open stream to its end (no cancel, never a close mid-query: NPS 7.2
    restarts), waits for a cancel drain, rolls back an open or failed
    transaction, and puts query_timeout back to the session value. A
    connection that cannot be made clean (closed, still running a statement
    of another task, a ROLLBACK that fails) is closed, with a cancel and
    drain first when a statement still runs.

    The pool cannot undo other session state. So a connection that ran
    SET, ALTER SESSION, CALL, EXEC, EXECUTE, CREATE TEMP TABLE, SELECT ...
    INTO TEMP or a statement that the driver does not know is closed at
    release(), and the next caller gets a new connection (see
    _changes_session; the rule fails closed). After a statement that
    changes the session in a way the driver cannot see (a procedure called
    inside a SELECT), call conn.mark_session_dirty(). Use
    connect(session=...) through create_pool() for settings that every
    connection needs.

    close() closes the idle connections at once. A connection in use
    closes when its caller releases it. acquire() after close() raises."""

    def __init__(self, *, min_size: int = 1, max_size: int = 10,
                 acquire_timeout: Optional[float] = 60.0,
                 health_check_after: Optional[float] = 30.0,
                 health_check_timeout: float = 10.0,
                 reset_timeout: float = 10.0,
                 **connect_kwargs):
        self._min = _pool_size("min_size", min_size, 0)
        self._max = _pool_size("max_size", max_size, 1)
        if self._min > self._max:
            raise SmartWireError(f"min_size ({min_size}) must not be above max_size ({max_size});"
                                 " no connection was opened")
        self._acquire_timeout = _pool_seconds("acquire_timeout", acquire_timeout, False)
        self._health_after = _pool_seconds("health_check_after", health_check_after, True)
        self._health_timeout = _pool_seconds("health_check_timeout", health_check_timeout, False) or 10.0
        self._reset_timeout = _pool_seconds("reset_timeout", reset_timeout, False) or 10.0
        _check_on_connect(connect_kwargs.get("on_connect"))
        self._connect_kwargs = connect_kwargs
        # Section 6: acquire() calls that waited for a connection, acquire()
        # calls that ended with the pool timeout, and connections that
        # release() closed instead of keeping.
        self._waits = 0
        self._timeouts = 0
        self._discarded = 0
        self._idle: "deque" = deque()          # (connection, loop time of the release)
        self._in_use: set = set()
        self._size = 0                         # idle + in use + opening + resetting
        self._waiters: "deque" = deque()       # futures of acquire() calls that wait
        self._closing: set = set()             # background close tasks
        self._opened = False
        self._closed = False

    # -- state, for monitoring --
    @property
    def size(self) -> int:
        """The connections of the pool: idle, in use, and opening."""
        return self._size

    @property
    def idle(self) -> int:
        return len(self._idle)

    @property
    def in_use(self) -> int:
        return len(self._in_use)

    @property
    def closed(self) -> bool:
        return self._closed

    def stats(self) -> dict:
        """The state of the pool as one dict (CATALOG-AND-LOAD.md section
        6): size (connections idle, in use and opening), idle, in_use,
        min_size, max_size, waits (acquire() calls that had to wait for a
        connection), timeouts (acquire() calls that raised the pool
        timeout), discarded (connections that release() closed instead of
        keeping) and closed. The counts only grow; read them twice to see a
        rate."""
        return {"size": self._size, "idle": len(self._idle), "in_use": len(self._in_use),
                "min_size": self._min, "max_size": self._max, "waits": self._waits,
                "timeouts": self._timeouts, "discarded": self._discarded,
                "closed": self._closed}

    # -- open and close --
    async def open(self) -> "Pool":
        """Open min_size connections. A failure closes the ones opened and
        raises: a pool that cannot log in fails at the start."""
        if self._opened:
            return self
        self._check_open()
        self._opened = True
        try:
            while self._size < self._min:
                self._size += 1
                try:
                    conn = await connect(**self._connect_kwargs)
                except BaseException:
                    self._size -= 1
                    raise
                conn._pooled = True      # after the connect statements: they are the base state
                self._idle.append((conn, asyncio.get_running_loop().time()))
        except BaseException:
            await self.close()
            raise
        return self

    def __await__(self):
        return self.open().__await__()

    async def __aenter__(self) -> "Pool":
        return await self.open()

    async def __aexit__(self, exc_type, exc, tb) -> None:
        await self.close()

    async def close(self) -> None:
        """Close the idle connections now; a connection in use closes when
        it is released. Safe to call twice."""
        self._closed = True
        while self._waiters:
            fut = self._waiters.popleft()
            if not fut.done():
                fut.set_result(None)       # the waiter sees the closed pool
        idle, self._idle = list(self._idle), deque()
        for conn, _since in idle:
            self._size -= 1
            await self._close_quietly(conn)
        if self._closing:
            await asyncio.gather(*list(self._closing), return_exceptions=True)

    def _check_open(self) -> None:
        if self._closed:
            raise SmartWireError("the pool is closed")

    # -- acquire and release --
    def acquire(self, *, timeout: Optional[float] = None) -> _PoolAcquire:
        """A connection of the pool: `async with pool.acquire() as conn:`,
        or `conn = await pool.acquire()` and later `await
        pool.release(conn)`. timeout (seconds) replaces acquire_timeout for
        this call."""
        return _PoolAcquire(self, _pool_seconds("timeout", timeout, False)
                            if timeout is not None else self._acquire_timeout)

    async def _acquire(self, timeout: Optional[float]) -> Connection:
        loop = asyncio.get_running_loop()
        deadline = None if timeout is None else loop.time() + timeout
        waited = False
        while True:
            self._check_open()
            if self._idle:
                conn, since = self._idle.pop()
                self._in_use.add(conn)          # reserved during the check
                try:
                    ok = await self._usable(conn, loop.time() - since)
                except BaseException:
                    self._in_use.discard(conn)
                    self._drop(conn)
                    raise
                if ok:
                    return conn
                self._in_use.discard(conn)
                self._drop(conn)
                continue
            if self._size < self._max:
                self._size += 1
                try:
                    conn = await connect(**self._connect_kwargs)
                except BaseException:
                    self._size -= 1
                    self._wake()
                    raise
                if self._closed:
                    self._size -= 1
                    await self._close_quietly(conn)
                    self._check_open()
                conn._pooled = True      # after the connect statements: they are the base state
                self._in_use.add(conn)
                return conn
            fut = loop.create_future()
            self._waiters.append(fut)
            if not waited:
                waited = True
                self._waits += 1            # one wait for each acquire() call
            try:
                if deadline is None:
                    await fut
                else:
                    await asyncio.wait_for(fut, max(deadline - loop.time(), 0))
            except asyncio.TimeoutError:
                # Review S1: since Python 3.12, wait_for raises TimeoutError
                # also when a release woke this waiter in the same loop step.
                # Give that wake-up to the next waiter, or it waits in vain
                # while a connection is idle.
                if fut.done() and not fut.cancelled():
                    self._wake()
                self._timeouts += 1
                raise SmartWireError(
                    f"the pool has no connection free within {timeout:g} s (max_size {self._max},"
                    f" {len(self._in_use)} in use); release connections or raise max_size") from None
            except asyncio.CancelledError:
                # A wake-up that came with the cancel goes to the next waiter.
                if fut.done() and not fut.cancelled():
                    self._wake()
                raise
            finally:
                with contextlib.suppress(ValueError):
                    self._waiters.remove(fut)

    async def _usable(self, conn: Connection, idle_for: float) -> bool:
        """False for a closed connection, and for one that fails the health
        check after health_check_after seconds of idle time."""
        if conn._closed:
            return False
        if self._health_after is None or idle_for < self._health_after:
            return True
        try:
            await asyncio.wait_for(conn.query("SELECT 1"), self._health_timeout)
            return not conn._closed
        except (SmartWireError, OSError, asyncio.TimeoutError) as e:
            _log.warning("smartwire_async pool: the health check of an idle connection failed;"
                         " closing it and taking another one: %s", e)
            return False

    async def release(self, conn: Connection) -> None:
        """Give a connection back. See the class text for the reset."""
        if conn not in self._in_use:
            raise SmartWireError("release(): this connection is not in use from this pool"
                                 " (released twice, or from another pool)")
        self._in_use.discard(conn)
        try:
            ok = await self._reset(conn)
        except BaseException:
            self._discarded += 1
            self._drop(conn)
            raise
        if ok and not self._closed:
            self._idle.append((conn, asyncio.get_running_loop().time()))
            self._wake()
        elif self._closed:
            # Review N2: the pool is closed, so the caller waits for the
            # close: after release() returns, the connection is closed.
            await asyncio.shield(self._drop(conn))
        else:
            self._discarded += 1        # the reset found a reason to close it
            self._drop(conn)

    async def _reset(self, conn: Connection) -> bool:
        if conn._closed:
            return False
        st = conn._stream
        if st is not None and not st._finished:
            try:
                await st.aclose()        # #816: reads the rest, no cancel
            except SmartWireError as e:
                _log.warning("smartwire_async pool: the open stream of a released connection"
                             " did not drain: %s", e)
                return False
        await conn._wait_recovery()
        if conn._closed:
            return False
        if conn._busy:
            _log.warning("smartwire_async pool: a connection was released while a statement"
                         " of another task still runs on it; closing it (cancel and drain)")
            return False
        if conn._session_dirty:
            # A statement changed the session (SET, CALL, a temporary
            # table, ...). The next caller must not get that state, and the
            # pool cannot undo it: close the connection. See _changes_session.
            _log.info("smartwire_async pool: a statement changed the session of a released"
                      " connection; closing it")
            return False
        if conn._in_tx:
            try:
                await asyncio.wait_for(conn.rollback(), self._reset_timeout)
            except (SmartWireError, OSError, asyncio.TimeoutError) as e:
                _log.warning("smartwire_async pool: ROLLBACK on release failed; closing the"
                             " connection: %s", e)
                return False
            if conn._in_tx or conn._closed:
                return False
            _log.info("smartwire_async pool: rolled back the open transaction of a released"
                      " connection")
        conn._query_timeout, conn._query_timeout_source = conn._session_query_timeout
        conn.notices = []
        return True

    # -- helpers --
    def _wake(self) -> None:
        while self._waiters:
            fut = self._waiters.popleft()
            if not fut.done():
                fut.set_result(None)
                return

    def _drop(self, conn: Connection) -> asyncio.Future:
        """Take a connection out of the pool and close it in the
        background: close() cancels and drains a running statement first.
        Returns the close task."""
        self._size -= 1
        task = asyncio.ensure_future(self._close_quietly(conn))
        self._closing.add(task)
        task.add_done_callback(self._closing.discard)
        self._wake()
        return task

    @staticmethod
    async def _close_quietly(conn: Connection) -> None:
        try:
            await conn.close()
        except Exception as e:      # close() itself never raises; a log is enough
            _log.warning("smartwire_async pool: closing a connection failed: %r", e)


def create_pool(*, min_size: int = 1, max_size: int = 10,
                acquire_timeout: Optional[float] = 60.0,
                health_check_after: Optional[float] = 30.0,
                health_check_timeout: float = 10.0,
                reset_timeout: float = 10.0,
                **connect_kwargs) -> Pool:
    """#978: a connection pool. The other keyword arguments go to connect()
    for each new connection (host, database, user, password, session, ...).

        async with smartwire_async.create_pool(host=..., database=..., user=...,
                                               password=..., max_size=5) as pool:
            async with pool.acquire() as conn:
                rows = (await conn.query("SELECT 1")).rows

    `pool = await create_pool(...)` works too; then `await pool.close()`.
    The size and time options are checked before any network I/O. See Pool."""
    return Pool(min_size=min_size, max_size=max_size, acquire_timeout=acquire_timeout,
                health_check_after=health_check_after,
                health_check_timeout=health_check_timeout, reset_timeout=reset_timeout,
                **connect_kwargs)
