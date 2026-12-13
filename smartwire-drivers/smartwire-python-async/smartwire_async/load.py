"""Bulk load for NPS: load_rows() and load_csv() as coroutines
(CATALOG-AND-LOAD.md section 7; the Python sync driver's smartwire.load is
the reference, this module follows its rules).

    import smartwire_async
    from smartwire_async import load

    conn = await smartwire_async.connect(...)
    res = await load.load_rows(conn, "orders", [(1, "a"), (2, "b")],
                               columns=["id", "name"])
    res.inserted, res.rejected
    await load.load_csv(conn, "orders", "/data/orders.csv")

Both functions load through ONE external-table statement
``INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (...)`` from a
private temporary client file, with the driver's REMOTESOURCE handling, so
the load works on NPS 7.2 and NPS 11.2.

Every rule is DATA: the file ``bulk-load.json`` in this package, a
byte-equal copy of ``smartwire-drivers/bulk-load.json``. The SQL text, the
USING options, the type of a new column, the CSV reading of a value, the
encoding of a column and the escaping of a value come from the file. The
only list in this module is the map from a Python value to a kind
(value_kind()).

Rules:

* Names follow the SQL identifier rules: a plain table, schema or column
  name folds to the identifier_case of the server (upper case on default
  NPS), so "orders" loads ORDERS. A name in double quotes ('"orders"')
  keeps its case; "" inside it is one double quote. The fold is the one of
  the catalog (catalog.fold_name); the SQL quotes every resolved name.
* ``inserted`` comes from the command tag of the INSERT, never from the
  number of rows sent. ``rejected`` is sent - inserted, and ``bad_rows``
  lists the bad rows that the server logged.
* ``max_errors=0`` (the default): one bad row fails the whole load and
  nothing is inserted. ``max_errors=n``: up to n bad rows are left out, and
  the result counts and names them. A row is never dropped in silence.
* The load runs in the caller's transaction. When a transaction is open
  (begin() or ``async with conn.transaction()``), the helper never commits.
  With no open transaction the helper runs CREATE TABLE and the INSERT in
  one transaction of its own. A table that the helper created does not
  stay after a failed load.
* The temporary directory (mode 0700) and file (mode 0600) are deleted in
  every case. With local_data_dir set they are inside it. During the load
  statement the driver serves exactly that file, takes log files only into
  that directory, and refuses every other file and any unload.
* The event loop: the reading of the rows or of the CSV file and the
  writing of the temporary file run in a worker thread
  (asyncio.to_thread). The driver sends the file one server block at a
  time and gives the other tasks a turn after each block.
"""
import asyncio
import collections.abc
import contextlib
import datetime
import decimal
import json
import logging
import numbers
import os
import re
import shutil
import tempfile
import threading
from array import array

import smartwire_async as _sa
from smartwire_async import catalog

__all__ = ["load_rows", "load_csv", "LoadResult", "BadRowsError",
           "LoadRulesError", "ProgrammingError", "DataError",
           "OperationalError", "ClientFileError", "document", "value_kind",
           "FILE_NAME", "SUPPORTED_FILE_VERSION"]

_log = logging.getLogger("smartwire_async.load")

FILE_NAME = "bulk-load.json"
# The 'version' of the file layout that this reader knows.
SUPPORTED_FILE_VERSION = 1
_CREATE_VALUES = ("if_missing", "never")
# The Python codec of each encoding name of column_encodings.
_CODECS = {"latin9": "iso8859_15", "utf-8": "utf-8", "ascii": "ascii"}
# A column type that a caller gives in `columns` goes into the SQL text:
# words, and an optional (n) or (n,m). Nothing else.
_SQL_TYPE_RE = re.compile(
    r"\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*"
    r"(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\Z")
_TAG_RE = re.compile(r"\AINSERT [0-9]+ ([0-9]+)\Z")
_PLACEHOLDER_RE = re.compile(r"\{([a-z_]+)\}")
# A line of the "Found bad records" list of an .nzlog file:
#   1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]
_BAD_RE = re.compile(r"^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$")


class ProgrammingError(_sa.SmartWireError):
    """A wrong argument of load_rows or load_csv (a name, a column list, a
    row shape, max_errors, create). Nothing is sent."""


class DataError(_sa.SmartWireError):
    """A value that cannot load (a row and a column are named). Nothing is
    sent."""


class OperationalError(_sa.SmartWireError):
    """The server did not do what the load needs (no current schema, no
    file read, a wrong command tag or count)."""


class ClientFileError(OperationalError):
    """A local file of the load (the CSV file, the temporary directory or
    file) cannot be opened or written. `cause` is the OSError."""

    def __init__(self, message, cause=None):
        OperationalError.__init__(self, message)
        self.cause = cause


class LoadRulesError(_sa.SmartWireError):
    """The bulk-load.json file is not usable, or it has no rule for a case
    (for example no type rule for the values of a new column)."""


class BadRowsError(DataError):
    """The server refused rows of the load. With max_errors=0 one bad row
    fails the load; nothing is inserted. bad_rows lists the rows that the
    server logged: dicts with row, line (CSV only), column, type and
    reason. sent is the number of rows that the helper sent."""

    def __init__(self, message, bad_rows=(), sent=0):
        DataError.__init__(self, message)
        self.bad_rows = list(bad_rows)
        self.sent = sent


class LoadResult(object):
    """The result of a load. table is "SCHEMA"."TABLE"; sent is the number
    of rows written to the file; inserted comes from the INSERT command
    tag; rejected = sent - inserted; created is True when the helper
    created the table; bad_rows lists the rows that the server logged as
    bad (see BadRowsError)."""

    __slots__ = ("table", "sent", "inserted", "rejected", "created",
                 "bad_rows")

    def __init__(self, table, sent, inserted, created, bad_rows):
        self.table = table
        self.sent = sent
        self.inserted = inserted
        self.rejected = sent - inserted
        self.created = created
        self.bad_rows = list(bad_rows)

    def __repr__(self):
        return ("<LoadResult %s sent=%d inserted=%d rejected=%d created=%s>"
                % (self.table, self.sent, self.inserted, self.rejected,
                   self.created))


# ---------------------------------------------------------------- the file

_doc_lock = threading.Lock()
_doc_cache = {}


def _file_path():
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), FILE_NAME)


def _check_document(doc, path):
    """The structure that this reader relies on. The full validation is
    the packaging gate packaging/bulk_load.py; this check makes a damaged
    or newer file an error at load time, not a KeyError in a load."""
    if not isinstance(doc, dict) or doc.get("version") != SUPPORTED_FILE_VERSION:
        raise LoadRulesError("%s: file version %r is not supported (this "
                             "driver reads version %d)"
                             % (path, isinstance(doc, dict) and doc.get("version"),
                                SUPPORTED_FILE_VERSION))
    for name in ("statements", "using_options", "kind_merge", "type_rules",
                 "text_rules", "column_encodings", "float_text_rules",
                 "value_refusals", "target_relation_types"):
        if not isinstance(doc.get(name), list):
            raise LoadRulesError("%s: %r must be a list" % (path, name))
    for name in ("escape_rules", "csv_rules"):
        if not isinstance(doc.get(name), dict):
            raise LoadRulesError("%s: %r must be an object" % (path, name))
    _check_rule_keys(doc, path)
    return doc


# RULE KEYS: what this reader implements. A key or a value of bulk-load.json
# that is not here is an error when the file loads.
_CSV_KEYS = frozenset(("encoding", "strip_bom", "unquoted_empty",
                       "quoted_empty", "record_ends", "skip_empty_lines",
                       "conflict_kind", "about"))
_ESCAPE_KEYS = frozenset(("delimiter", "escape", "null_marker", "record_end",
                          "escaped_characters", "refused_characters", "about",
                          "proof"))
_RECORD_ENDS = frozenset(("\r\n", "\n", "\r"))
_FLOAT_FORMS = frozenset(("positional", "shortest"))
_STATS = frozenset(("min_value", "max_value", "precision", "scale",
                    "max_chars", "max_bytes"))
_OPTION_PLACEHOLDERS = frozenset(("maxerrors", "logdir"))


def _check_rule_keys(doc, path):
    """RULE KEYS (review of jdbc #1117): every key of csv_rules and
    escape_rules, and every encoding, form, kind, limit and placeholder of
    the rule rows, is one that this reader implements. Any other key or
    value is a LoadRulesError when the file loads. Before, the reader read
    an unknown value with a hard-coded behaviour in silence (for example a
    csv_rules.unquoted_empty other than null still gave NULL)."""
    def bad(what):
        return LoadRulesError("%s: %s; this driver does not implement it"
                              % (path, what))
    def on(rows):
        # RULE KEYS AND is_active (7.5 rule 11): the strict check applies
        # to active rows. A row that is switched off may name a value that
        # this driver does not implement yet.
        return [r for r in rows if r.get("is_active")]
    csv = doc["csv_rules"]
    for key in csv:
        if key not in _CSV_KEYS:
            raise bad("csv_rules has the key %r" % key)
    # The reader opens the file as UTF-8 and reads the record ends of
    # _csv_records only.
    if csv.get("encoding") != "utf-8":
        raise bad("csv_rules.encoding is %r (only utf-8 is known)"
                  % (csv.get("encoding"),))
    if csv.get("unquoted_empty") != "null":
        raise bad("csv_rules.unquoted_empty is %r (only null is known)"
                  % (csv.get("unquoted_empty"),))
    if csv.get("quoted_empty") != "empty_string":
        raise bad("csv_rules.quoted_empty is %r (only empty_string is known)"
                  % (csv.get("quoted_empty"),))
    for key in ("strip_bom", "skip_empty_lines"):
        if not isinstance(csv.get(key), bool):
            raise bad("csv_rules.%s is not true or false" % key)
    ends = csv.get("record_ends")
    if not isinstance(ends, list) or set(ends) != _RECORD_ENDS or \
            len(ends) != len(_RECORD_ENDS):
        raise bad("csv_rules.record_ends is not [CR LF, LF, CR] (the only "
                  "record ends that the reader knows)")
    kinds = set(r.get("kind") for r in doc.get("value_kinds") or ()
                if isinstance(r, dict))
    for where, kind in (("csv_rules.conflict_kind", csv.get("conflict_kind")),
                        ("null_kind", doc.get("null_kind"))):
        if kind not in kinds:
            raise bad("%s is %r, not a value kind" % (where, kind))
    esc = doc["escape_rules"]
    for key in esc:
        if key not in _ESCAPE_KEYS:
            raise bad("escape_rules has the key %r" % key)
    for key in ("delimiter", "escape", "null_marker", "record_end"):
        v = esc.get(key)
        if not isinstance(v, str) or not v or not v.isascii():
            raise bad("escape_rules.%s is not an ASCII text" % key)
    if len(esc["escape"]) != 1:
        raise bad("escape_rules.escape is not one character")
    for key in ("escaped_characters", "refused_characters"):
        v = esc.get(key)
        if not isinstance(v, list) or not all(
                isinstance(c, str) and len(c) == 1 for c in v):
            raise bad("escape_rules.%s is not a list of single characters"
                      % key)
    for row in on(doc["column_encodings"]):
        if row.get("encoding") not in _CODECS and \
                row.get("encoding") != "binary":
            raise bad("column_encodings has the encoding %r (known: %s, "
                      "binary)" % (row.get("encoding"),
                                   ", ".join(sorted(_CODECS))))
    for row in on(doc["float_text_rules"]):
        if row.get("form") not in _FLOAT_FORMS:
            raise bad("float_text_rules has the form %r (known: %s)"
                      % (row.get("form"), ", ".join(sorted(_FLOAT_FORMS))))
    for row in on(doc["text_rules"]):
        if row.get("kind") not in _TEXT_CHECKS:
            raise bad("text_rules has the kind %r, which cannot come from "
                      "CSV text" % (row.get("kind"),))
    for row in on(doc["value_refusals"]):
        if not isinstance(row.get("ignore_case"), bool):
            raise bad("value_refusals.ignore_case is not true or false")
    for row in on(doc["type_rules"]):
        for lim in row.get("limits") or ():
            if not isinstance(lim, dict) or lim.get("stat") not in _STATS or \
                    not set(lim) <= {"stat", "min", "max"}:
                raise bad("type_rules has the limit %r (known stats: %s; "
                          "keys stat, min, max)"
                          % (lim, ", ".join(sorted(_STATS))))
        for name in _PLACEHOLDER_RE.findall(row.get("template") or ""):
            if name not in _STATS:
                raise bad("type_rules has the template placeholder {%s}"
                          % name)
    for row in on(doc["using_options"]):
        for name in _PLACEHOLDER_RE.findall(str(row.get("value", ""))):
            if name not in _OPTION_PLACEHOLDERS:
                raise bad("using_options has the placeholder {%s}" % name)


def document(path=None):
    """The parsed bulk-load file. The shipped file loads once per
    process. A file that cannot be read or parsed raises LoadRulesError."""
    shipped = path is None
    path = _file_path() if shipped else path
    with _doc_lock:
        if shipped and path in _doc_cache:
            return _doc_cache[path]
        try:
            with open(path, encoding="utf-8") as handle:
                doc = json.load(handle)
        except (OSError, ValueError) as exc:
            raise LoadRulesError("cannot read %s: %s" % (path, exc)) from None
        _check_document(doc, path)
        if shipped:
            _doc_cache[path] = doc
        return doc


def _in_range(row, version):
    # A bound compares on as many numbers as it has: max_nps "7.2" holds
    # 7.2.1.11. A row with no bounds holds every version.
    lo, hi = row.get("min_nps"), row.get("max_nps")
    if lo is not None:
        bound = catalog.parse_version(lo)
        if version[:len(bound)] < bound:
            return False
    if hi is not None:
        bound = catalog.parse_version(hi)
        if version[:len(bound)] > bound:
            return False
    return True


def _active(rows, version):
    """The active rows in the version range, in rule_order."""
    return [r for r in sorted(rows, key=lambda r: r["rule_order"])
            if r["is_active"] and _in_range(r, version)]


def _statement(doc, key, version, values):
    for row in _active(doc["statements"], version):
        if row["key"] == key:
            def fill(m):
                try:
                    return values[m.group(1)]
                except KeyError:
                    raise LoadRulesError("statement %r: unknown placeholder "
                                         "{%s}" % (key, m.group(1))) from None
            return _PLACEHOLDER_RE.sub(fill, row["sql"])
    raise LoadRulesError("bulk-load.json has no active statement %r for NPS "
                         "%s" % (key, ".".join(map(str, version))))


def _first_match(rows, version, field, text, what):
    for row in _active(rows, version):
        if re.match(row[field], text, re.S):
            return row
    raise LoadRulesError("bulk-load.json has no active %s row for %r"
                         % (what, text))


def _first_per_option(rows, version):
    seen, out = set(), []
    for row in _active(rows, version):
        if row["option"] not in seen:
            seen.add(row["option"])
            out.append(row)
    return out


# ---------------------------------------------------------------- names and SQL

def _check_name(what, name):
    if not isinstance(name, str) or not name or "\x00" in name:
        raise ProgrammingError("%s must be a non-empty name with no NUL "
                               "character (got %r)" % (what, name))
    return name


async def _identifier_fold(conn):
    """The fold of a plain name. Contract section 5.1: ONE source for the
    rule. The load takes the section identifier_folds of
    catalog-queries.json and the function catalog.fold_name, the same ones
    the catalog uses, and reads identifier_case once for each connection
    through catalog.identifier_case (a connection that the catalog already
    asked costs no second query). A second copy of the rule would let the
    catalog and the load fold one name to two tables. An unknown
    identifier_case raises catalog.CatalogError here, before any CREATE,
    INSERT or BEGIN."""
    case = await catalog.identifier_case(conn)
    catalog_doc = catalog.document()

    def fold(name):
        return catalog.fold_name(catalog_doc, case, name)
    return fold


def _resolve_name(what, name, fold):
    """The name as NPS stores it. ONE parser: catalog.fold_name (through
    fold) folds a plain name, and reads a name in double quotes (the quotes
    go, "" is one quote). The load is stricter than the catalog on three
    inputs and refuses them BEFORE the call: an empty quoted name (""), a
    plain name with a double quote inside (a"b, abc"), and a quoted name
    that is not complete (a lone quote). The catalog gives a name for each
    of the first two. A fourth refusal: a plain name with a dot
    (sales.orders); a quoted "a.b" stays allowed. The SQL then quotes the result with _ident()."""
    _check_name(what, name)
    if name.startswith('"'):
        inner = name[1:-1] if len(name) >= 2 and name.endswith('"') else None
        if inner is None or inner.replace('""', "").count('"'):
            raise ProgrammingError(
                "%s %r: a quoted name must start and end with a double "
                "quote, with \"\" for a double quote inside" % (what, name))
        if not inner:
            raise ProgrammingError("%s %r: a quoted name must not be empty"
                                   % (what, name))
    elif '"' in name:
        raise ProgrammingError(
            "%s %r: a plain name must not hold a double quote; write the "
            "name in double quotes, with \"\" for a double quote inside"
            % (what, name))
    elif "." in name:
        # Review of PR #1118 (all drivers): a caller who writes sales.orders
        # means the table ORDERS in the schema SALES. The load quotes the
        # name it gets, so it would create or fill one table that is named
        # "SALES.ORDERS". Refuse it before any statement: pass schema=, or
        # quote the name when the dot is part of it.
        raise ProgrammingError(
            "%s %r: a plain name must not hold a dot; give the schema with "
            "schema=, or write the name in double quotes when the dot is "
            "part of it" % (what, name))
    return fold(name)


def _ident(name):
    return '"' + name.replace('"', '""') + '"'


def _sql_path(path):
    """A client path for the SQL text of the load: no Windows verbatim
    prefix. os.path.realpath on Windows can give \\\\?\\C:\\... (or
    \\\\?\\UNC\\host\\share\\...) for a long path, and the server
    gives that text back in its file request. Rule from the review of PR
    #1118: the SQL holds the plain form (C:\\... or \\\\host\\share\\...);
    the driver compares paths in the same form (smartwire_async._realpath)."""
    return _sa._no_verbatim(path)


def _literal(text):
    return "'" + text.replace("'", "''") + "'"


def _parse_columns(columns):
    """None, or [(name, TYPE or None)] from names and (name, type) pairs."""
    if columns is None:
        return None
    if isinstance(columns, (str, bytes)) or not isinstance(
            columns, collections.abc.Iterable):
        raise ProgrammingError("columns must be a list of names or (name, "
                               "type) pairs")
    out, seen = [], set()
    for item in columns:
        if isinstance(item, str):
            name, sql_type = item, None
        elif (isinstance(item, (list, tuple)) and len(item) == 2
              and (item[1] is None or isinstance(item[1], str))):
            name, sql_type = item
        else:
            raise ProgrammingError("columns: %r is not a name or a (name, "
                                   "type) pair" % (item,))
        _check_name("a column name", name)
        if sql_type is not None:
            sql_type = " ".join(sql_type.split())
            if not _SQL_TYPE_RE.match(sql_type):
                raise ProgrammingError(
                    "columns: %r is not a column type such as INTEGER, "
                    "NUMERIC(12,2) or NVARCHAR(40)" % (sql_type,))
            sql_type = sql_type.upper()
        if name in seen:
            raise ProgrammingError("columns: %r is given twice" % name)
        seen.add(name)
        out.append((name, sql_type))
    if not out:
        raise ProgrammingError("columns must not be empty")
    return out


# ---------------------------------------------------------------- value kinds

def value_kind(value):
    """The kind of a Python value (bulk-load.json value_kinds), or None for
    None. The only list of types in this module. A value of another type
    raises ProgrammingError."""
    if value is None:
        return None
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, numbers.Integral):
        return "integer"
    if isinstance(value, decimal.Decimal):
        return "decimal"
    if isinstance(value, numbers.Real):
        return "float"
    if isinstance(value, datetime.datetime):
        return "timestamp"
    if isinstance(value, datetime.date):
        return "date"
    if isinstance(value, datetime.time):
        return "time"
    if isinstance(value, str):
        return "text"
    if isinstance(value, (bytes, bytearray, memoryview)):
        return "bytes"
    raise ProgrammingError("a %s value cannot load; give int, float, "
                           "Decimal, bool, date, datetime, time, str or "
                           "bytes" % type(value).__name__)


def _python_text(value, kind, float_form):
    """The text form of a Python value (bulk-load.json value_kinds), or
    bytes for the kind bytes. ValueError says why a value cannot load."""
    if kind == "boolean":
        return "1" if value else "0"
    if kind == "integer":
        return str(int(value))
    if kind == "decimal":
        if not value.is_finite():
            raise ValueError("a NaN or infinite Decimal cannot load")
        return format(value, "f")
    if kind == "float":
        f = float(value)
        if float_form == "positional":
            if f != f or f in (float("inf"), float("-inf")):
                raise ValueError("NaN or infinity cannot load into a NUMERIC "
                                 "column")
            return format(decimal.Decimal(repr(f)), "f")
        return repr(f)
    if kind == "timestamp":
        if value.tzinfo is not None:
            raise ValueError("a datetime with a time zone: NPS TIMESTAMP has "
                             "none; give a naive datetime")
        if getattr(value, "nanosecond", 0):
            raise ValueError("a timestamp with nanoseconds: NPS keeps "
                             "microseconds")
        return value.isoformat(sep=" ")
    if kind == "date":
        return value.isoformat()
    if kind == "time":
        if value.tzinfo is not None:
            raise ValueError("a time with a time zone; give a naive time")
        return value.isoformat()
    if kind == "bytes":
        return bytes(value)
    return value


def _strptime(fmt_plain, fmt_fraction):
    def parse(text):
        return datetime.datetime.strptime(
            text, fmt_fraction if "." in text else fmt_plain)
    return parse


# CSV: after a text_rules pattern matches, the value must also convert to
# its kind; otherwise the next rule is tried ("2024-13-45" is text).
_TEXT_CHECKS = {
    "integer": int,
    "decimal": decimal.Decimal,
    "float": float,
    "boolean": lambda t: {"1": 1, "0": 0}[t],
    "date": _strptime("%Y-%m-%d", "%Y-%m-%d"),
    "timestamp": _strptime("%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M:%S.%f"),
    "time": _strptime("%H:%M:%S", "%H:%M:%S.%f"),
    "text": str,
}


class _TextRules(object):
    def __init__(self, doc, version):
        self.rules = []
        for row in _active(doc["text_rules"], version):
            if row["kind"] not in _TEXT_CHECKS:
                raise LoadRulesError("text_rules: the kind %r cannot come "
                                     "from CSV text" % row["kind"])
            self.rules.append((re.compile(row["pattern"], re.S), row["kind"]))

    def kind(self, text):
        for pattern, kind in self.rules:
            if pattern.fullmatch(text):
                try:
                    _TEXT_CHECKS[kind](text)
                except (ValueError, ArithmeticError, KeyError):
                    continue
                return kind
        # EXCEPTION PRIVACY: the length, not the value.
        raise LoadRulesError("text_rules: no rule reads a value of %d "
                             "characters" % len(text))


# ---------------------------------------------------------------- columns

class _Col(object):
    """One loaded column: its name, its SQL type, how its values are
    written, and (for a new column) the statistics of its values."""

    def __init__(self, name, sql_type):
        self.name = name
        # The name that the caller gave (a key of a mapping row).
        self.key = name
        self.sql_type = sql_type
        self.kinds = set()
        self.min_value = self.max_value = None
        self.int_digits = 0
        self.scale = 0
        self.max_chars = 0
        self.max_bytes = 0
        self.encoding = self.float_form = None
        self.refusals = ()

    def observe(self, kind, value, csv_text=None):
        """Collect the kind and the statistics of one value (pass 1)."""
        self.kinds.add(kind)
        if csv_text is not None:
            # load_csv: a conflict of kinds makes the column text, so the
            # length of every value counts.
            self.max_chars = max(self.max_chars, len(csv_text))
        if kind == "integer":
            v = int(value)
            self.min_value = v if self.min_value is None else min(self.min_value, v)
            self.max_value = v if self.max_value is None else max(self.max_value, v)
            self.int_digits = max(self.int_digits, len(str(abs(v))))
        elif kind == "decimal":
            whole, _dot, frac = format(abs(value), "f").partition(".")
            self.int_digits = max(self.int_digits, len(whole.lstrip("0")))
            self.scale = max(self.scale, len(frac))
        elif kind == "text":
            self.max_chars = max(self.max_chars, len(value))
        elif kind == "bytes":
            self.max_bytes = max(self.max_bytes, len(value))

    def stats(self):
        return {"min_value": self.min_value, "max_value": self.max_value,
                "precision": max(1, self.int_digits + self.scale),
                "scale": self.scale, "max_chars": max(1, self.max_chars),
                "max_bytes": max(1, self.max_bytes)}

    def bind_rules(self, doc, version):
        """The write rules of the column type (column_encodings,
        float_text_rules, value_refusals)."""
        t = self.sql_type.upper()
        self.encoding = _first_match(doc["column_encodings"], version,
                                     "format_type_pattern", t,
                                     "column_encodings")["encoding"]
        self.float_form = _first_match(doc["float_text_rules"], version,
                                       "format_type_pattern", t,
                                       "float_text_rules")["form"]
        self.refusals = [
            (re.compile(r["text_pattern"],
                        re.S | (re.I if r["ignore_case"] else 0)), r["reason"])
            for r in _active(doc["value_refusals"], version)
            if re.match(r["format_type_pattern"], t, re.S)]


def _merge_kind(doc, version, col, conflict_kind, label):
    kinds = sorted(col.kinds - {None})
    if not kinds:
        return doc["null_kind"]
    kind = kinds[0]
    for other in kinds[1:]:
        merged = None
        for row in _active(doc["kind_merge"], version):
            if set(row["kinds"]) == {kind, other}:
                merged = row["result"]
                break
        if merged is None:
            if conflict_kind is None:
                raise ProgrammingError(
                    "%s: column %s holds %s and %s values; give its type in "
                    "columns" % (label, col.name, kind, other))
            return conflict_kind
        kind = merged
    return kind


def _type_for(doc, version, col, kind, label):
    stats = col.stats()
    for row in _active(doc["type_rules"], version):
        if row["kind"] != kind:
            continue
        ok = True
        for lim in row["limits"]:
            value = stats.get(lim["stat"])
            if value is None or ("min" in lim and value < lim["min"]) or \
                    ("max" in lim and value > lim["max"]):
                ok = False
                break
        if ok:
            return _PLACEHOLDER_RE.sub(lambda m: str(stats[m.group(1)]),
                                       row["template"])
    raise LoadRulesError(
        "%s: no type rule of bulk-load.json fits the %s values of column %s "
        "(%s); give its type in columns"
        % (label, kind, col.name, ", ".join(
            "%s=%s" % kv for kv in sorted(stats.items()))))


# ---------------------------------------------------------------- the writer

class _Writer(object):
    """Escapes and encodes the fields of one record (escape_rules)."""

    def __init__(self, rules):
        self.null = rules["null_marker"].encode("ascii")
        self.delim = rules["delimiter"].encode("ascii")
        self.end = rules["record_end"].encode("ascii")
        escape = rules["escape"]
        chars = "".join(re.escape(c) for c in rules["escaped_characters"])
        text_re = re.compile("[" + chars + "]")
        self.text_sub = lambda s: text_re.sub(lambda m: escape + m.group(0), s)
        bchars = b"".join(re.escape(c.encode("ascii"))
                          for c in rules["escaped_characters"])
        bytes_re = re.compile(b"[" + bchars + b"]")
        bescape = escape.encode("ascii")
        self.bytes_sub = lambda b: bytes_re.sub(lambda m: bescape + m.group(0), b)
        self.refused = rules["refused_characters"]
        self.refused_bytes = [c.encode("latin-1") for c in self.refused]

    def field(self, col, value):
        """The bytes of one field. value is None, str or bytes. ValueError
        says why the value cannot load."""
        if value is None:
            return self.null
        if col.encoding == "binary":
            if not isinstance(value, bytes):
                raise ValueError("the column type %s takes bytes, not text"
                                 % col.sql_type)
            for c in self.refused_bytes:
                if c in value:
                    raise ValueError("the byte 0x%02x cannot load (the "
                                     "server refuses it)" % ord(c))
            return self.bytes_sub(value)
        if isinstance(value, bytes):
            raise ValueError("bytes cannot load into the column type %s"
                             % col.sql_type)
        for c in self.refused:
            if c in value:
                raise ValueError("the character U+%04X cannot load (the "
                                 "server refuses it)" % ord(c))
        for pattern, reason in col.refusals:
            if pattern.fullmatch(value):
                # EXCEPTION PRIVACY: the rule's reason, not the value.
                raise ValueError("the value cannot load into %s: %s"
                                 % (col.sql_type, reason))
        text = self.text_sub(value)
        try:
            return text.encode(_CODECS[col.encoding])
        except UnicodeEncodeError as exc:
            # Never replace a character: the caller must see the value.
            # EXCEPTION PRIVACY: the code point and the position name it;
            # the text of the value stays out of the message.
            raise ValueError(
                "%s cannot hold the character U+%04X at character %d of the "
                "value" % (col.encoding.upper(), ord(exc.object[exc.start]),
                           exc.start + 1)) from None


# ---------------------------------------------------------------- CSV reader

def _csv_records(path, delimiter, quote, rules):
    """Yield (line number, [field]) of a CSV file (csv_rules). A field is
    None for an unquoted empty field and '' for a quoted empty field. The
    caller runs it in a worker thread: it reads the file."""
    start_field, unquoted, quoted, after_quote = 0, 1, 2, 3
    try:
        handle = open(path, encoding=rules["encoding"], newline="")
    except OSError as exc:
        raise ClientFileError("load_csv: cannot open %r: %s" % (path, exc),
                              exc) from exc
    with handle:
        fields, buf, state, rec_line, line_no = [], [], start_field, 0, 0
        was_quoted = False
        try:
            for line in handle:
                line_no += 1
                if line_no == 1 and rules["strip_bom"] and line.startswith("﻿"):
                    line = line[1:]
                if state == start_field and not fields:
                    rec_line = line_no
                    if rules["skip_empty_lines"] and line in ("\n", "\r", "\r\n", ""):
                        continue
                    if quote is None or quote not in line:
                        # The fast path: a record on one line with no quote.
                        yield rec_line, [f if f != "" else None for f in
                                         line.rstrip("\r\n").split(delimiter)]
                        continue
                i, n = 0, len(line)
                while i < n:
                    ch = line[i]
                    i += 1
                    if state == quoted:
                        if ch == quote:
                            state = after_quote
                        else:
                            buf.append(ch)
                        continue
                    if state == after_quote and ch == quote:
                        buf.append(ch)          # "" inside a quoted field
                        state = quoted
                        continue
                    if ch == delimiter or ch in "\r\n":
                        value = "".join(buf)
                        fields.append(value if (value or was_quoted) else None)
                        buf, was_quoted, state = [], False, start_field
                        if ch != delimiter:
                            yield rec_line, fields
                            fields = []
                            if ch == "\r" and i < n and line[i] == "\n":
                                i += 1
                            rec_line = line_no + 1
                        continue
                    if state == after_quote:
                        raise ProgrammingError(
                            "load_csv: line %d: the character U+%04X follows "
                            "a closing quote" % (line_no, ord(ch)))
                    if state == start_field and ch == quote:
                        state, was_quoted = quoted, True
                        continue
                    state = unquoted
                    buf.append(ch)
        except UnicodeDecodeError as exc:
            raise DataError("load_csv: line %d of %r is not %s: %s"
                            % (line_no + 1, path, rules["encoding"],
                               exc)) from None
        if state == quoted:
            raise ProgrammingError(
                "load_csv: the quoted field that starts on line %d has no "
                "closing quote" % rec_line)
        if buf or fields or was_quoted:
            value = "".join(buf)
            fields.append(value if (value or was_quoted) else None)
            yield rec_line, fields


# ---------------------------------------------------------------- worker thread

class _Stopped(Exception):
    """The load task was cancelled: the worker thread stops."""


async def _in_thread(fn, *args):
    """Run fn(stop, *args) in a worker thread, so that the file I/O and the
    work on every row never hold the event loop. When the task is
    cancelled, the thread gets the stop signal, and the cancel waits for
    the thread: the temporary directory is removed only after the last
    write (a second cancel does not end that wait)."""
    stop = threading.Event()
    fut = asyncio.ensure_future(asyncio.to_thread(fn, stop, *args))
    try:
        return await asyncio.shield(fut)
    except asyncio.CancelledError:
        stop.set()
        while not fut.done():
            try:
                await asyncio.wait({fut})
            except asyncio.CancelledError:
                pass
        if not fut.cancelled():
            fut.exception()     # retrieved: no "never retrieved" warning
        raise


def _checkpoint(stop):
    if stop.is_set():
        raise _Stopped()


# ---------------------------------------------------------------- the load

def _check_common(table, schema, create, max_errors):
    _check_name("table", table)
    if schema is not None:
        _check_name("schema", schema)
    if create not in _CREATE_VALUES:
        raise ProgrammingError("create must be one of %s (got %r)"
                               % (", ".join(_CREATE_VALUES), create))
    if isinstance(max_errors, bool) or not isinstance(max_errors, int) \
            or max_errors < 0:
        raise ProgrammingError("max_errors must be an integer of 0 or more "
                               "(got %r)" % (max_errors,))


async def _resolve(conn, doc, version, table, schema):
    """(schema, [(name, FORMAT_TYPE)] or None when the table does not
    exist). The columns come from the catalog 'columns' query."""
    if schema is None:
        res = await conn.query(_statement(doc, "current_schema", version, {}))
        row = res.rows[0] if res.rows else None
        if not row or not isinstance(row[0], str) or not row[0]:
            raise OperationalError("load: the server gave no current schema "
                                   "(%r)" % (row,))
        schema = row[0]
    try:
        rows = await catalog.query(conn, "columns", schema=schema,
                                   relation=table)
    except catalog.ObjectNotFoundError:
        return schema, None
    kind = rows[0]["relation_type"]
    if kind not in doc["target_relation_types"]:
        raise ProgrammingError("load: %s.%s is a %s, not a table"
                               % (schema, table, kind))
    return schema, [(r["attname"], r["format_type"].upper()) for r in rows]


def _plan(label, names, given, existing, schema, table):
    """The _Col list in load order. names is None when only the table or
    `columns` can give them."""
    given_types = dict(given) if given else {}
    if given:
        names = [n for n, _t in given]
    # Two names that are one column must never reach the server: the CSV
    # header a,a into an existing table gave INSERT ("A","A") in the
    # reference before its review. Same check for a new and an existing
    # table, and before any temporary file exists.
    seen = set()
    for n in names or ():
        _check_name("a column name", n)
        if n in seen:
            raise ProgrammingError("%s: the column %r is given twice"
                                   % (label, n))
        seen.add(n)
    if existing is not None:
        by_name = dict(existing)
        if names is None:
            names = [n for n, _t in existing]
        cols = []
        for n in names:
            if n not in by_name:
                raise ProgrammingError(
                    "%s: %s.%s has no column %r (a plain name folds to the "
                    "case of the server; the columns are %s)"
                    % (label, schema, table, n,
                       ", ".join(c for c, _t in existing)))
            # The type of the table decides, also when columns gives one.
            cols.append(_Col(n, by_name[n]))
        return cols
    if names is None:
        raise ProgrammingError(
            "%s: %s.%s does not exist, and the rows give no column names: "
            "pass columns" % (label, schema, table))
    return [_Col(n, given_types.get(n)) for n in names]


def _bad_rows(work, cols, line_of):
    """The bad rows that the server logged in the .nzlog file of the load
    ("Found bad records"): row is the 1-based record of the file."""
    bad = []
    try:
        names = sorted(os.listdir(work))
    except OSError as exc:
        _log.warning("load: cannot list the work directory %r: %s", work, exc)
        return bad
    for name in names:
        if not name.endswith(".nzlog") and ".nzlog." not in name:
            continue
        with open(os.path.join(work, name), encoding="utf-8",
                  errors="replace") as handle:
            for line in handle:
                hit = _BAD_RE.match(line)
                if hit:
                    row, colno = int(hit.group(1)), int(hit.group(2))
                    item = {"row": row,
                            "column": (cols[colno - 1].name
                                       if 0 < colno <= len(cols) else colno),
                            "type": hit.group(3).strip(),
                            "reason": hit.group(4).strip()}
                    if line_of is not None and 0 < row <= len(line_of):
                        item["line"] = line_of[row - 1]
                    bad.append(item)
    return bad


def _describe_bad(bad, reasons=False):
    """The first 10 bad rows as text: row, CSV line, column, type and the
    error class. LOG PRIVACY and EXCEPTION PRIVACY (security review of jdbc
    #1117): the server reason can quote the field content, so a WARNING or
    INFO line and an exception text never hold it. reasons=True gives the
    full reason, for DEBUG only; the caller has it in bad_rows."""
    def one(b):
        # SERVER REASON CLASS (7.5 rule 8): no part of the reason, not even
        # a letters-only prefix, goes into a message. A letters-only prefix
        # still leaks a letters-only field value such as a name.
        why = ": " + b["reason"] if reasons else " refused by the server"
        return "row %d%s (column %s, %s)%s" % (
            b["row"], " line %d" % b["line"] if "line" in b else "",
            b["column"], b["type"], why)
    shown = "; ".join(one(b) for b in bad[:10])
    return shown + ("; and %d more" % (len(bad) - 10) if len(bad) > 10 else "")


async def _drop_created(conn, sql, qualified, label, exc):
    """A table that the helper created in the caller's transaction must
    not stay after a failed load."""
    if getattr(conn, "_closed", False):
        return  # the server rolls back the transaction of a closed session
    if isinstance(exc, asyncio.CancelledError):
        _log.warning("%s: the load was cancelled; rollback() removes the "
                     "table %s that the load created", label, qualified)
        return
    if conn.transaction_failed:
        _log.warning("%s: the load failed and the transaction is aborted; "
                     "rollback() removes the table %s that the load created "
                     "(it cannot commit)", label, qualified)
        return
    if not conn.in_transaction:
        return
    try:
        await conn.query(sql)
    except Exception as drop_exc:
        _log.warning("%s: DROP TABLE %s after the failed load failed: %s; "
                     "rollback() removes it", label, qualified, drop_exc)


def _kept(own_tx):
    """The end of an error message that tells where the rows of a failed
    load are. In the caller's transaction the INSERT already ran: the text
    must say so and name rollback(), never "nothing is loaded"."""
    return ("; the load is rolled back" if own_tx else
            "; the INSERT ran in your open transaction: call rollback()")


async def _load(conn, label, table, schema, create, max_errors, given, names,
                pass1, pass2, conflict_kind, line_of):
    """The common load. pass1(stop, cols) collects the statistics of every
    value and returns the number of rows; pass2(stop, cols, writer, out)
    writes the records and returns the count. Both run in a worker thread.
    Returns LoadResult."""
    doc = document()
    version = await catalog.server_version(conn)
    # Every name is resolved before any statement of the load.
    fold = await _identifier_fold(conn)
    table = _resolve_name("table", table, fold)
    if schema is not None:
        schema = _resolve_name("schema", schema, fold)
    given_by = {}

    def column(n):
        r = _resolve_name("a column name", n, fold)
        if given_by.get(r, n) != n:
            raise ProgrammingError(
                "%s: the column names %r and %r are the same name %s"
                % (label, given_by[r], n, _ident(r)))
        given_by[r] = n
        return r
    if given:
        given = [(column(n), t) for n, t in given]
    elif names is not None:
        names = [column(n) for n in names]
    schema, existing = await _resolve(conn, doc, version, table, schema)
    if existing is None and create == "never":
        raise catalog.ObjectNotFoundError(
            "%s: the table %s.%s does not exist and create='never'"
            % (label, schema, table))
    cols = _plan(label, names, given, existing, schema, table)
    for col in cols:
        col.key = given_by.get(col.name, col.name)
    qualified = _ident(schema) + "." + _ident(table)
    create_sql = None
    if existing is None:
        if any(c.sql_type is None for c in cols):
            # Every value of the file or of the rows, never a sample.
            seen = await _in_thread(pass1, cols)
            for col in cols:
                if col.sql_type is None and not seen:
                    # The load has no row, so no rule can choose the type;
                    # the null_kind rule would make an NVARCHAR(1) column
                    # in silence.
                    raise ProgrammingError(
                        "%s: the load has no row, so column %s has no value "
                        "to take its type from; give its type in columns, "
                        "for example (%r, 'INTEGER')"
                        % (label, col.name, col.name))
            for col in cols:
                if col.sql_type is None:
                    kind = _merge_kind(doc, version, col, conflict_kind, label)
                    col.sql_type = _type_for(doc, version, col, kind, label)
        create_sql = _statement(doc, "create_table", version, {
            "table": qualified,
            "columns": ", ".join(_ident(c.name) + " " + c.sql_type
                                 for c in cols)})
    for col in cols:
        col.bind_rules(doc, version)
    writer = _Writer(doc["escape_rules"])

    root = getattr(conn, "_local_data_dir", None)
    try:
        # A private directory (mode 0700), inside local_data_dir when it
        # is set, so that the driver's containment checks pass unchanged.
        work = tempfile.mkdtemp(prefix="smartwire-load-",
                                dir=_sa._realpath(root) if root else None)
    except OSError as exc:
        raise ClientFileError("%s: cannot create the temporary directory: %s"
                              % (label, exc), exc) from exc
    try:
        # WINDOWS CONTAINMENT: the work directory in the one form that the
        # SQL, the file rule and the containment checks share.
        work = _sa._realpath(work)
        data = os.path.join(work, "rows.txt")

        def write(stop):
            try:
                fd = os.open(data, os.O_WRONLY | os.O_CREAT | os.O_EXCL |
                             getattr(os, "O_NOFOLLOW", 0) |
                             getattr(os, "O_CLOEXEC", 0) |
                             getattr(os, "O_BINARY", 0), 0o600)
            except OSError as exc:
                raise ClientFileError("%s: cannot create the data file: %s"
                                      % (label, exc), exc) from exc
            with os.fdopen(fd, "wb") as out:
                return pass2(stop, cols, writer, out)
        sent = await _in_thread(write)
        result = await _execute(conn, doc, version, label, qualified, cols,
                                create_sql, data, work, sent, max_errors,
                                line_of)
    finally:
        rec = conn._recovery
        if rec is not None and not rec.done():
            # Review round 2 of PR #1112: the task was cancelled while a
            # statement ran, and the cancel-and-drain task still reads the
            # server answer. That answer can hold the .nzlog frame for
            # LOGDIR (this directory). A directory removed now makes the log
            # open fail during the drain. So remove it when the drain ends
            # (after the file rule ends: that callback was added first).
            rec.add_done_callback(lambda _f: _remove_work(label, work))
        else:
            _remove_work(label, work)
    return result


def _remove_work(label, work):
    """Delete the temporary directory of a load; a failure is a WARNING."""
    try:
        shutil.rmtree(work)
    except OSError as exc:
        _log.warning("%s: cannot remove the temporary directory %r: %s",
                     label, work, exc)


async def _execute(conn, doc, version, label, qualified, cols, create_sql,
                   data, work, sent, max_errors, line_of):
    insert_sql = _statement(doc, "insert", version, {
        "table": qualified,
        "target_columns": ", ".join(_ident(c.name) for c in cols),
        "file": _literal(_sql_path(data)),
        "external_columns": ", ".join(_ident(c.name) + " " + c.sql_type
                                      for c in cols),
        "options": " ".join(
            "%s %s" % (r["option"], _PLACEHOLDER_RE.sub(
                lambda m: {"maxerrors": str(max_errors + 1),
                           "logdir": _literal(_sql_path(work))}[m.group(1)],
                r["value"]))
            for r in _first_per_option(doc["using_options"], version)),
    })
    # With no open transaction the helper owns one transaction for CREATE
    # TABLE and the INSERT, so that a failure leaves neither a table nor
    # rows. In the caller's transaction it never commits.
    own_tx = not conn.in_transaction and not conn.transaction_failed
    created = False
    insert_sent = False
    bad = []
    try:
        async with conn.transaction() if own_tx else _no_transaction():
            if create_sql is not None:
                await conn.query(create_sql)
                created = True
            if sent == 0:
                inserted = 0
            else:
                # An earlier cancelled statement may still drain its answer.
                # Wait for it, so that its file rule ends before this one
                # starts (conn.query() waits for it too).
                await conn._wait_recovery()
                token = conn._ext_expect(data)
                insert_sent = True
                try:
                    res = await conn.query(insert_sql)
                except _sa.SmartWireError as exc:
                    bad = _bad_rows(work, cols, line_of)
                    # Review of PR #1118 (all drivers): the statement failed
                    # at the MAXERRORS limit only when the server logged
                    # more bad rows than max_errors. Any other error (a
                    # cancel, a lost disk) keeps its own SQLSTATE; the bad
                    # rows ride along on it.
                    exc.bad_rows = bad
                    if len(bad) > max_errors:
                        raise BadRowsError(
                            "%s: the server refused %d of %d rows, and "
                            "max_errors is %d, so nothing is loaded: %s"
                            % (label, len(bad), sent, max_errors,
                               _describe_bad(bad)), bad, sent) from exc
                    raise
                finally:
                    rec = conn._recovery
                    if rec is not None and not rec.done():
                        # Review S4 of PR #1112: the task was cancelled while
                        # the INSERT ran, and query() handed the statement to
                        # the cancel-and-drain task. The server answer is
                        # still read, and in it the server can ask for a
                        # file. The rule "only the helper's own file" must
                        # hold until that drain ends, so it ends with the
                        # drain, not here.
                        rec.add_done_callback(
                            lambda _f: conn._ext_expect_end(token))
                        served = False
                    else:
                        served = conn._ext_expect_end(token)
                if not served:
                    # A count from a file that the driver did not send is
                    # no proof of a load.
                    raise OperationalError(
                        "%s: the server did not read the client file of the "
                        "load%s" % (label, _kept(own_tx)))
                tag = res.command_tag or ""
                m = _TAG_RE.match(tag)
                if m is None:
                    raise OperationalError(
                        "%s: the INSERT gave the command tag %r, not "
                        "'INSERT 0 <rows>'%s" % (label, tag, _kept(own_tx)))
                inserted = int(m.group(1))
                if inserted > sent:
                    raise OperationalError(
                        "%s: the server inserted %d rows, but %d were sent%s"
                        % (label, inserted, sent, _kept(own_tx)))
                bad = _bad_rows(work, cols, line_of)
                if sent - inserted > max_errors:
                    # MAXERRORS should have failed the statement; a load
                    # never drops a row in silence.
                    raise BadRowsError(
                        "%s: the server inserted %d of %d rows, and "
                        "max_errors is %d: %s%s" % (
                            label, inserted, sent, max_errors,
                            _describe_bad(bad) or "no bad row is logged",
                            _kept(own_tx)),
                        bad, sent)
    except BaseException as exc:
        if insert_sent and not own_tx and not getattr(conn, "_closed", False):
            # FAILED LOAD IN CALLER TX (7.5 rule 18): the server's INSERT
            # may have run in the caller's open transaction, and the driver
            # fails the load (log outside the work dir, MAXERRORS ignored,
            # file never read, count above rows sent). The transaction must
            # not commit those rows by accident: only ROLLBACK may end it.
            conn._in_tx = True
            conn._tx_failed = True
        if created and not own_tx:
            await _drop_created(conn, _statement(doc, "drop_table", version,
                                                 {"table": qualified}),
                                qualified, label, exc)
        raise
    result = LoadResult(qualified, sent, inserted, created, bad)
    _log.info("%s: %s: %d rows sent, %d inserted, %d rejected", label,
              qualified, sent, inserted, result.rejected)
    if result.rejected:
        # LOG PRIVACY: the row, the column, the type and the error class at
        # WARNING; the server reason (it can quote the field) at DEBUG.
        _log.warning("%s: %s: %d rows rejected (max_errors %d): %s",
                     label, qualified, result.rejected, max_errors,
                     _describe_bad(bad) or "no bad row is logged")
        if bad:
            _log.debug("%s: %s: the server reasons: %s", label, qualified,
                       _describe_bad(bad, reasons=True))
    return result


@contextlib.asynccontextmanager
async def _no_transaction():
    yield None


def _row_error(label, where, col, exc):
    return DataError("%s: %s, column %s: %s" % (label, where, col, exc))


# ---------------------------------------------------------------- load_rows

async def load_rows(conn, table, rows, columns=None, schema=None,
                    create="if_missing", max_errors=0):
    """Load rows from memory into a table (CATALOG-AND-LOAD.md 7.1).

    rows: sequences (lists, tuples) or mappings (dicts); an iterator is read
    once into a list, in the worker thread, so it must allow a read from
    another thread (pass list(cursor) for a database cursor). With mappings the column names are the keys of the
    first row, and every row must have exactly these keys. columns: names,
    or (name, type) pairs; for a new table a pair gives the type, a bare
    name takes the type from the type rules of bulk-load.json (every value
    counts). For an existing table the table's types decide. schema None
    is the current schema. create: 'if_missing' (the default) or 'never'.
    max_errors: the number of bad rows that the load may leave out
    (default 0: one bad row fails the load). Returns LoadResult. The rows
    are read and the file is written in a worker thread: do not change the
    rows until the call returns."""
    label = "load_rows"
    _check_common(table, schema, create, max_errors)
    given = _parse_columns(columns)
    if rows is None or isinstance(rows, (str, bytes, bytearray)) or \
            isinstance(rows, collections.abc.Mapping) or \
            not isinstance(rows, collections.abc.Iterable):
        raise ProgrammingError("load_rows: rows must be a list of rows")
    if not isinstance(rows, (list, tuple)):
        # Review N6 of PR #1112: an iterator runs the caller's code and can
        # read a large source. Read it in the worker thread, never on the
        # event loop; a cancel stops the read at the next row.
        source = rows

        def read_all(stop):
            out = []
            try:
                for row in source:
                    _checkpoint(stop)
                    out.append(row)
            except _Stopped:
                raise
            except Exception as exc:
                # Review round 2 of PR #1112: some iterables work only in
                # the thread that made them (a sqlite3 cursor, for
                # example). Give a load error that says what to do, with
                # the iterable's own error as the cause.
                raise ProgrammingError(
                    "load_rows: reading the rows failed in the worker "
                    "thread (%s: %s). An iterable that is not a list or a "
                    "tuple is read in a worker thread and must allow that; "
                    "pass a list, for example list(cursor)"
                    % (type(exc).__name__, exc)) from exc
            return out
        rows = await _in_thread(read_all)
    mapping = bool(rows) and isinstance(rows[0], collections.abc.Mapping)
    names = None
    if mapping and not given:
        names = list(rows[0].keys())

    def values_of(k, row, cols):
        if mapping:
            if not isinstance(row, collections.abc.Mapping):
                raise ProgrammingError("load_rows: row %d is not a mapping "
                                       "like row 1" % k)
            if set(row.keys()) != set(c.key for c in cols):
                # An extra key would be a value that the load drops.
                raise ProgrammingError(
                    "load_rows: row %d has the keys %s, and the loaded "
                    "columns are %s" % (k, sorted(row.keys()),
                                        [c.key for c in cols]))
            return [row[c.key] for c in cols]
        if isinstance(row, (str, bytes, bytearray)) or \
                isinstance(row, collections.abc.Mapping) or \
                not isinstance(row, collections.abc.Sequence):
            raise ProgrammingError("load_rows: row %d is not a list or a "
                                   "tuple" % k)
        if len(row) != len(cols):
            raise ProgrammingError(
                "load_rows: row %d has %d values, and %d columns are loaded"
                % (k, len(row), len(cols)))
        return row

    def kind_of(k, col, value):
        try:
            return value_kind(value)
        except ProgrammingError as exc:
            raise _row_error(label, "row %d" % k, col.name, exc) from None

    def pass1(stop, cols):
        k = 0
        for k, row in enumerate(rows, 1):
            _checkpoint(stop)
            for col, value in zip(cols, values_of(k, row, cols)):
                kind = kind_of(k, col, value)
                if kind is not None:
                    col.observe(kind, value)
        return k

    def pass2(stop, cols, writer, out):
        n = 0
        for k, row in enumerate(rows, 1):
            _checkpoint(stop)
            fields = []
            for col, value in zip(cols, values_of(k, row, cols)):
                kind = kind_of(k, col, value)
                try:
                    text = None if kind is None else _python_text(
                        value, kind, col.float_form)
                    fields.append(writer.field(col, text))
                except ValueError as exc:
                    raise _row_error(label, "row %d" % k, col.name,
                                     exc) from None
            out.write(writer.delim.join(fields) + writer.end)
            n += 1
        return n

    return await _load(conn, label, table, schema, create, max_errors, given,
                       names, pass1, pass2, None, None)


# ---------------------------------------------------------------- load_csv

async def load_csv(conn, table, path, header=True, delimiter=",", quote='"',
                   columns=None, schema=None, create="if_missing",
                   max_errors=0):
    """Load a CSV file into a table (CATALOG-AND-LOAD.md 7.1).

    The file is UTF-8 (csv_rules of bulk-load.json). header=True: the
    first record names the columns; `columns` (names, or (name, type)
    pairs) replaces those names. An unquoted empty field is NULL and a
    quoted empty field ("") is the empty string. For a new table the type
    of each column comes from the text rules and the type rules: the
    helper reads EVERY row of the file before it decides. The values go
    to the server as their CSV text. The file is read in a worker thread.
    Returns LoadResult; a bad row names its CSV line."""
    label = "load_csv"
    _check_common(table, schema, create, max_errors)
    given = _parse_columns(columns)
    path = os.fspath(path)
    for what, ch, may_be_none in (("delimiter", delimiter, False),
                                  ("quote", quote, True)):
        if ch is None and may_be_none:
            continue
        if not isinstance(ch, str) or len(ch) != 1 or ch in "\r\n":
            raise ProgrammingError("load_csv: %s must be one character, not "
                                   "CR or LF (got %r)" % (what, ch))
    if quote == delimiter:
        raise ProgrammingError("load_csv: the quote and the delimiter must "
                               "differ")
    doc = document()
    rules = doc["csv_rules"]

    def records():
        it = _csv_records(path, delimiter, quote, rules)
        if header:
            first = next(it, None)
            if first is None:
                raise ProgrammingError("load_csv: %r has no header line"
                                       % path)
        return it

    def read_header(stop):
        return next(_csv_records(path, delimiter, quote, rules), None)

    names = None
    if header:
        first = await _in_thread(read_header)
        if first is None:
            raise ProgrammingError("load_csv: %r has no header line" % path)
        if not given:
            names = list(first[1])
            for n in names:
                if n is None or n == "":
                    raise ProgrammingError("load_csv: the header on line %d "
                                           "has an empty name" % first[0])
    line_of = array("q")
    text_rules = []
    # The text rules need the server version: read it on the event loop.
    version = await catalog.server_version(conn)

    def checked(line, fields, cols):
        if len(fields) != len(cols):
            raise ProgrammingError(
                "load_csv: line %d has %d fields, and %d columns are loaded"
                % (line, len(fields), len(cols)))
        return fields

    def pass1(stop, cols):
        if not text_rules:
            text_rules.append(_TextRules(doc, version))
        reader = text_rules[0]
        n = 0
        for line, fields in records():
            _checkpoint(stop)
            n += 1
            for col, text in zip(cols, checked(line, fields, cols)):
                if text is not None:
                    kind = reader.kind(text)
                    value = (int(text) if kind == "integer" else
                             decimal.Decimal(text) if kind == "decimal" else
                             text)
                    col.observe(kind, value, csv_text=text)
        return n

    def pass2(stop, cols, writer, out):
        n = 0
        for line, fields in records():
            _checkpoint(stop)
            row = []
            for col, text in zip(cols, checked(line, fields, cols)):
                try:
                    row.append(writer.field(col, text))
                except ValueError as exc:
                    raise _row_error(label, "row %d (line %d)" % (n + 1, line),
                                     col.name, exc) from None
            out.write(writer.delim.join(row) + writer.end)
            line_of.append(line)
            n += 1
        return n

    return await _load(conn, label, table, schema, create, max_errors, given,
                       names, pass1, pass2, rules["conflict_kind"], line_of)
