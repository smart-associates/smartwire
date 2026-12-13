# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

# smartwire_sqlalchemy/base.py
# Copyright (C) 2005-2020 the SQLAlchemy authors and contributors
# <see AUTHORS file>
#
# This module is part of SQLAlchemy and is released under
# the MIT License: http://www.opensource.org/licenses/mit-license.php

r"""

SQLAlchemy Dialect for Netezza

Auto Increment Behavior
-----------------------
SQLAlchemy Table objects which include integer primary keys are usually
assumed to have "autoincrementing" behavior, meaning they can generate their
own primary key values upon INSERT.  Since Netezza has no "autoincrement"
feature, SQLAlchemy relies upon sequences to produce these values.   With the
Netezza dialect, *a sequence must always be explicitly specified to enable
autoincrement*. To specify sequences, use the sqlalchemy.schema.Sequence object
which is passed to a Column construct::

  t = Table('mytable', metadata,
        Column('id', Integer, Sequence('id_seq'), primary_key=True),
        Column(...), ...
  )

This step is also required when using table reflection, i.e. autoload=True::

  t = Table('mytable', metadata,
        Column('id', Integer, Sequence('id_seq'), primary_key=True),
        autoload=True
  )

"""
from collections import defaultdict
import datetime as dt
import re

from sqlalchemy import exc
from sqlalchemy import schema
from sqlalchemy import sql
from sqlalchemy import util
from sqlalchemy import text
from sqlalchemy.engine import default
from sqlalchemy.engine import reflection
from sqlalchemy.sql import compiler
from sqlalchemy.sql import elements
from sqlalchemy.sql import expression
from sqlalchemy.sql import sqltypes
from sqlalchemy.sql import util as sql_util
from sqlalchemy.schema import DDLElement
from sqlalchemy.ext.compiler import compiles
from sqlalchemy.sql.expression import ClauseElement, Executable

from sqlalchemy.types import BOOLEAN
from sqlalchemy.types import BIGINT
from sqlalchemy.types import SMALLINT
from sqlalchemy.types import INTEGER
from sqlalchemy.types import CHAR
from sqlalchemy.types import VARCHAR
from sqlalchemy.types import FLOAT
from sqlalchemy.types import REAL
from sqlalchemy.types import NUMERIC
from sqlalchemy.types import DECIMAL
from sqlalchemy.types import DATE
from sqlalchemy.types import VARBINARY
from sqlalchemy.types import TEXT

# #1019: the catalog queries and the DDL rules come from the driver package
# (the shared file catalog-queries.json), for the smartwire and the pyodbc
# connector alike.
from smartwire import catalog as _catalog

# The dialect puts every stored name in double quotes before it calls a
# named catalog function (see get_ddl_statements). Only a smartwire that
# folds a plain name and keeps a quoted one (fold_name, from 0.2.14) reads
# such a name right. An older smartwire reads the quotes as part of the
# name, finds no object and reports "no such table" for a table that is
# there. The pin in setup.py stops pip; this check stops a manual mix.
if not hasattr(_catalog, "fold_name"):
    raise ImportError(
        "smartwire_sqlalchemy 0.2.14 needs smartwire 0.2.14 or later (the "
        "installed smartwire does not fold a plain catalog name): run "
        "'pip install --upgrade \"smartwire>=0.2.14\"'")

# Logging (Smart Associates fork): the upstream module called
# logging.basicConfig(filename='smartwire_sqlalchemy.log') AT IMPORT TIME, writing to the
# process CWD. Two processes importing smartwire_sqlalchemy then contend on the same file
# lock (IBM/nzalchemy #14), it pollutes every app's working directory, and
# basicConfig on the ROOT logger hijacks the host application's logging config.
# Fixed: use a private module logger with a NullHandler (library best practice —
# the host app owns handlers/levels). File logging is OPT-IN via env vars and,
# when enabled, the filename carries the PID so concurrent processes never
# collide.
import logging
import os

log = logging.getLogger("smartwire_sqlalchemy")
log.addHandler(logging.NullHandler())

if os.environ.get("NZALCHEMY_LOG_FILE"):
    try:
        _lvl = getattr(logging, os.environ.get("NZALCHEMY_LOG_LEVEL", "DEBUG").upper(),
                       logging.DEBUG)
        _base = os.environ["NZALCHEMY_LOG_FILE"]
        # PID in the name so multiple processes don't lock the same file.
        _root, _ext = os.path.splitext(_base)
        _fname = f"{_root}.{os.getpid()}{_ext or '.log'}"
        _h = logging.FileHandler(_fname)
        _h.setFormatter(logging.Formatter(
            "%(asctime)-15s [%(levelname)5s] %(filename)10s "
            "%(funcName)25s() %(lineno)4s : %(message)s"))
        log.addHandler(_h)
        log.setLevel(_lvl)
        log.propagate = False
    except Exception:
        pass  # never let logging setup break import
#referenced
AUTOCOMMIT_REGEXP = re.compile(
    r"\s*(?:UPDATE|INSERT|CREATE|DELETE|DROP|ALTER|GRANT|REVOKE|"
    "IMPORT FOREIGN SCHEMA|REFRESH MATERIALIZED VIEW|TRUNCATE)",
    re.I | re.UNICODE,
)

#referenced
RESERVED_WORDS = set(
    [
        "all",
        "analyse",
        "analyze",
        "and",
        "any",
        "as",
        "asc",
        "asymmetric",
        "both",
        "case",
        "cast",
        "check",
        "collate",
        "column",
        "constraint",
        "create",
        "current_catalog",
        "current_date",
        "current_role",
        "current_time",
        "current_timestamp",
        "current_user",
        "default",
        "deferrable",
        "desc",
        "distinct",
        "do",
        "else",
        "end",
        "except",
        "false",
        "fetch",
        "for",
        "foreign",
        "from",
        "grant",
        "group",
        "having",
        "in",
        "initially",
        "intersect",
        "into",
        "leading",
        "limit",
        "localtime",
        "localtimestamp",
        "new",
        "not",
        "null",
        "of",
        "off",
        "offset",
        "old",
        "on",
        "only",
        "or",
        "order",
        "placing",
        "primary",
        "references",
        "returning",
        "select",
        "session_user",
        "some",
        "symmetric",
        "table",
        "then",
        "to",
        "trailing",
        "true",
        "union",
        "unique",
        "user",
        "using",
        "variadic",
        "when",
        "where",
        "window",
        "with",
        "authorization",
        "between",
        "binary",
        "cross",
        "current_schema",
        "freeze",
        "full",
        "ilike",
        "inner",
        "is",
        "isnull",
        "join",
        "left",
        "like",
        "natural",
        "notnull",
        "outer",
        "over",
        "overlaps",
        "right",
        "similar",
        "verbose",
    ]
)

# #807: more words that NPS refuses as a bare column name ("expecting an
# identifier found a keyword"). Measured on NPS 11.2 and NPS 7.2 with
# CREATE TABLE (<word> INT): each word fails bare and works when quoted. The
# PostgreSQL list above does not cover them. This is data: to add a word,
# add it here. The system columns (rowid, createxid, deletexid, datasliceid)
# are not keywords and quoting does not help them, so they are not listed.
NPS_EXTRA_RESERVED_WORDS = frozenset(
    """abort allocate bit character cluster coalesce copy current
    current_path deallocate dec decode distribute exclude exists explain
    external extract first following genstats global identifier_case inout
    last load local lock merge minus move nowait nulls nvl out partition
    position preceding precision preserve public range reclaim reset
    restart reuse rows setof show transaction trim unbounded vacuum
    write""".split()
)
RESERVED_WORDS = RESERVED_WORDS | NPS_EXTRA_RESERVED_WORDS

class BOOL(sqltypes.TypeEngine):
    __visit_name__ = "BOOL"

class INT(sqltypes.TypeEngine):
    __visit_name__ = "INT"

class INT1(sqltypes.TypeEngine):
    __visit_name__ = "INT1"

class INT2(sqltypes.TypeEngine):
    __visit_name__ = "INT2"

class INT4(sqltypes.TypeEngine):
    __visit_name__ = "INT4"

class INT8(sqltypes.TypeEngine):
    __visit_name__ = "INT8"

class BYTEINT(sqltypes.TypeEngine):
    __visit_name__ = "BYTEINT"

class BPCHAR(sqltypes.TypeEngine):
    __visit_name__ = "BPCHAR"

class NCHAR(sqltypes.TypeEngine):
    __visit_name__ = "NCHAR"
    def __init__(self, length=None, varying=False):
        log.debug("-->")
        if not varying:
            # NCHAR without VARYING defaults to length 1
            self.length = length or 1
        else:
            # but NCHAR VARYING can be unlimited-length, so no default
            self.length = length
        self.varying = varying

class NVARCHAR(sqltypes.NVARCHAR):
    def __init__(self, length=None, collation=None,
                 unicode_error=None):
        super(NVARCHAR, self).__init__(
            length,
            collation=collation,
            )

class FLOAT4(sqltypes.TypeEngine):
    __visit_name__ = "FLOAT4"

class FLOAT8(sqltypes.TypeEngine):
    __visit_name__ = "FLOAT8"

class DOUBLE(sqltypes.Float):
    __visit_name__ = "DOUBLE_PRECISION"

class DOUBLE_PRECISION(sqltypes.Float):
    __visit_name__ = "DOUBLE_PRECISION"

class TIMESTAMP(sqltypes.TIMESTAMP):
    __visit_name__ = "TIMESTAMP"

class DATETIME(sqltypes.TIMESTAMP):
    __visit_name__ = "TIMESTAMP"

class TIME(sqltypes.TIME):
    def __init__(self, timezone=False, precision=None):
        log.debug("-->")
        super(TIME, self).__init__(timezone=timezone)
        self.precision = precision

class TIMETZ(TIME):
    # A TIME WITH TIME ZONE. It is a TIME with timezone=True, so a reflected
    # TIMETZ column is a time column, not a TIMESTAMP (#435).
    __visit_name__ = "TIMETZ"

    def __init__(self, timezone=True, precision=None):
        super(TIMETZ, self).__init__(timezone=True, precision=precision)

class ST_GEOMETRY(sqltypes.TypeEngine):
    __visit_name__ = "ST_GEOMETRY"
    def __init__(self, length=None, varying=False):
        log.debug("-->")
        if not varying:
            self.length = length or 1
        else:
            self.length = length
        self.varying = varying

class INTERVAL(sqltypes.TypeEngine):
    __visit_name__ = "INTERVAL"

#System Specific
class OID(sqltypes.TypeEngine):
    __visit_name__ = "OID"

class NAME(sqltypes.TypeEngine):
    __visit_name__ = "NAME"

class BYTEA(sqltypes.LargeBinary):
    __visit_name__ = "BYTEA"

class ABSTIME(sqltypes.TypeEngine):
    __visit_name__ = "ABSTIME"

class UNICODE(sqltypes.TypeEngine):
    __visit_name__ = "UNICODE"

#referenced
colspecs = {sqltypes.Interval: INTERVAL}

#referenced
ischema_names = {
    "boolean": BOOLEAN,
    "boolean": BOOL,
    "integer": INTEGER,
    "bigint": BIGINT,
    "smallint": SMALLINT,
    "integer": INT,
    "byteint": INT1,
    "smallint": INT2,
    "integer": INT4,
    "bigint": INT8,
    "byteint": BYTEINT,

    "character varying": VARCHAR,
    "character": CHAR,
    "character": BPCHAR,
    "national character": NCHAR,
    "national character varying": NVARCHAR,

    "float": FLOAT,
    "float4": FLOAT4,
    "float8": FLOAT8,
    "real": REAL,
    "double precision": DOUBLE,
    "double precision": DOUBLE_PRECISION,
    "numeric": NUMERIC,
    "decimal": DECIMAL,

    "st_geometry": ST_GEOMETRY,
    "varbinary" : VARBINARY,

    "date": DATE,
    "timestamp": TIMESTAMP,
    "timestamp": DATETIME,
    "time": TIME,
    # One key only: a second "time with time zone" key gave TIME (#435).
    "time with time zone": TIMETZ,
    "time without time zone": TIME,

    "interval": INTERVAL,

    "oid": OID,
    "name": NAME,
    "bytea": BYTEA,
    "text": TEXT,
    "abstime": ABSTIME,

    "varying character": UNICODE,

    '"char"': sqltypes.String,
    "name": sqltypes.String,
}

class NetezzaCompiler(compiler.SQLCompiler):
    #referenced
    def limit_clause(self, select, **kw):
        log.debug("-->")
        '''Netezza doesn't allow sql params in the limit/offset piece'''
        text = ""
        if select._limit is not None:
            text += " \n LIMIT {limit}".format(limit=int(select._limit))
            log.debug("_limit: " + text)
        if select._offset is not None:
            if select._limit is None:
                text += " \n LIMIT ALL"
            text += " OFFSET {offset}".format(offset=int(select._offset))
        return text

    def render_bind_cast(self, type_, dbapi_type, sqltext):
        # A typed bind parameter: NPS reads an untyped one as VARCHAR (#499).
        return "CAST(%s AS %s)" % (
            sqltext,
            self.dialect.type_compiler_instance.process(
                dbapi_type, identifier_preparer=self.preparer))

    #referenced #Issue
    def get_select_precolumns(self, select, **kw):
        log.debug("-->")
        # SQLAlchemy 1.4/2.0 keep the columns of .distinct(col) in
        # _distinct_on and set _distinct to True. NPS has no DISTINCT ON, and
        # a plain DISTINCT returns other rows with no error. Refuse it (#498).
        if getattr(select, "_distinct_on", None):
            raise exc.CompileError(
                "NPS does not support DISTINCT ON; use .distinct() with no "
                "columns, or a window function such as row_number()")
        if select._distinct is not False:
            log.debug("Distinct: True")
            log.debug(select._distinct)
            if select._distinct is True:
                return "DISTINCT "
            elif isinstance(select._distinct, (list, tuple)): #Case might not be useful
                log.debug("Distinct isinstance")
                return (
                    "DISTINCT ON ("
                    + ", ".join(
                        [self.process(col, **kw) for col in select._distinct]
                    )
                    + ") "
                )
            else: #Case might not be useful
                log.debug("Distinct isinstance False") 
                return (
                    "DISTINCT ON ("
                    + self.process(select._distinct, **kw)
                    + ") "
                )
        else:
            log.debug("Distinct False")
            return ""

    #referenced
    def update_from_clause(
        self, update_stmt, from_table, extra_froms, from_hints, **kw
    ):
        log.debug("-->")
        return "FROM " + ", ".join(
            t._compiler_dispatch(self, asfrom=True, fromhints=from_hints, **kw)
            for t in extra_froms
        )

    #referenced
    def delete_extra_from_clause(
        self, delete_stmt, from_table, extra_froms, from_hints, **kw
    ):
        log.debug("-->")
        return ""

    #check in json implementation 	
    def visit_json_getitem_op_binary(
        self, binary, operator, _cast_applied=False, **kw
    ):
        log.debug("-->")
        if (
            not _cast_applied
            and binary.type._type_affinity is not sqltypes.JSON
        ):
            kw["_cast_applied"] = True
            return self.process(sql.cast(binary, binary.type), **kw)

        kw["eager_grouping"] = True

        return self._generate_generic_binary(
            binary, " -> " if not _cast_applied else " ->> ", **kw
        )

    #check in json implementation 	
    def visit_json_path_getitem_op_binary(
        self, binary, operator, _cast_applied=False, **kw
    ):
        log.debug("-->")
        if (
            not _cast_applied
            and binary.type._type_affinity is not sqltypes.JSON
        ):
            kw["_cast_applied"] = True
            return self.process(sql.cast(binary, binary.type), **kw)

        kw["eager_grouping"] = True
        return self._generate_generic_binary(
            binary, " #> " if not _cast_applied else " #>> ", **kw
        )

    #referenced in test
    def visit_empty_set_expr(self, element_types):
        log.debug("-->")
        # cast the empty set to the type we are comparing against.  if
        # we are comparing against the null type, pick an arbitrary
        # datatype for the empty set
        return "SELECT %s WHERE 1!=1" % (
            ", ".join(
                "CAST(0 AS %s)"
                % self.dialect.type_compiler.process(
                    INTEGER() if type_._isnull else type_
                )
                for type_ in element_types or [INTEGER()]
            ),
        )
    
    #referenced
    def render_literal_value(self, value, type_):
        log.debug("-->")
        value = super(NetezzaCompiler, self).render_literal_value(value, type_)

        if self.dialect._backslash_escapes:
            value = value.replace("\\", "\\")
        return value

    #referenced in test
    def visit_sequence(self, seq, **kw):
        log.debug("-->")
        return "next value for %s" % self.preparer.format_sequence(seq)

    #referenced #NotRequired
    def visit_substring_func(self, func, **kw):
        log.debug("-->")
        s = self.process(func.clauses.clauses[0], **kw)
        start = self.process(func.clauses.clauses[1], **kw)
        if len(func.clauses.clauses) > 2:
            length = self.process(func.clauses.clauses[2], **kw)
            return "SUBSTRING(%s FROM %s FOR %s)" % (s, start, length)
        else:
            return "SUBSTRING(%s FROM %s)" % (s, start)

class NetezzaDDLCompiler(compiler.DDLCompiler):
    def _skip_index(self, action, index):
        # NPS has no indexes (it uses zone maps), and it refuses CREATE INDEX.
        # create_all, Column(index=True), Index() and pandas to_sql (default
        # index=True) all emit one, so the whole table failed (#850). Compile
        # to an empty statement. The dialect does not send it (do_execute).
        # UNIQUE constraints are not affected: they stay in CREATE TABLE.
        if getattr(index, "unique", False):
            log.warning(
                "NPS has no indexes: skipping %s of UNIQUE index %s on table %s. "
                "Uniqueness is NOT kept by this index.",
                action, index.name, getattr(index.table, "name", None))
        else:
            log.warning("NPS has no indexes: skipping %s of index %s on table %s",
                        action, index.name, getattr(index.table, "name", None))
        return ""

    def visit_create_index(self, create, **kw):
        return self._skip_index("CREATE INDEX", create.element)

    def visit_drop_index(self, drop, **kw):
        return self._skip_index("DROP INDEX", drop.element)

    def _key_columns(self, cols):
        # A list of column names, or one string "a, b". Quote each name with
        # the dialect, so a mixed-case name stays exact (#500).
        if isinstance(cols, str):
            cols = [c for c in cols.split(",") if c.strip()]
        return ", ".join(self.preparer.quote(getattr(c, "name", c).strip()) for c in cols)

    def post_create_table(self, table):
        log.debug("-->")
        # Table options nzdbapi_distribute_on and nzdbapi_organize_on (#500).
        # Before, only an undocumented Python attribute gave DISTRIBUTE ON,
        # so every table from create_all was RANDOM.
        opts = table.dialect_options["nzdbapi"]
        dist = opts.get("distribute_on")
        if dist is None and hasattr(table, "distribute_on"):
            dist = table.distribute_on.column_names  # the old attribute
        text = ""
        if dist:
            if isinstance(dist, str) and dist.strip().lower() == "random" or \
                    not isinstance(dist, str) and len(dist) == 1 and str(dist[0]).lower() == "random":
                text += " DISTRIBUTE ON RANDOM"
            else:
                text += " DISTRIBUTE ON (%s)" % self._key_columns(dist)
        org = opts.get("organize_on")
        if org:
            text += " ORGANIZE ON (%s)" % self._key_columns(org)
        return text

class NetezzaTypeCompiler(compiler.GenericTypeCompiler):

    def visit_BOOL(self, type_, **kw):
        log.debug("-->")
        return "BOOL"

    def visit_BIGINT(self, type_, **kw):
        log.debug("-->")
        return "BIGINT"

    def visit_INT(self, type_, **kw):
        log.debug("-->")
        return "INT"

    def visit_INT1(self, type_, **kw):
        log.debug("-->")
        return "INT1"

    def visit_INT2(self, type_, **kw):
        log.debug("-->")
        return "INT2"

    def visit_INT4(self, type_, **kw):
        log.debug("-->")
        return "INT4"

    def visit_INT8(self, type_, **kw):
        log.debug("-->")
        return "INT8"

    def visit_BYTEINT(self, type_, **kw):
        log.debug("-->")
        return "BYTEINT"

    def visit_BPCHAR(self, type_, **kw):
        log.debug("-->")
        return "BPCHAR"

    def visit_NCHAR(self, type_, **kw):
        log.debug("-->")
        if type_.length == 1:
            return "NCHAR"
        else:
            return "NCHAR(%d)" % type_.length

    def visit_FLOAT(self, type_, **kw):
        log.debug("-->")
        if not type_.precision:
            return "FLOAT"
        # NPS refuses FLOAT(p) for p > 15 ("precision for FLOAT must be less
        # than 16"). pandas gives Float(53) for float64. A precision above 15
        # needs a double, so emit DOUBLE PRECISION (#433).
        if type_.precision > 15:
            return "DOUBLE PRECISION"
        return "FLOAT(%(precision)s)" % {"precision": type_.precision}

    def visit_text(self, type_, **kw):
        log.debug("-->")
        # NPS has no TEXT type. pandas gives Text for a string column. Use a
        # VARCHAR with the given length, or dialect.text_length. NPS refuses
        # a longer value with an error, so no data is cut off (#433).
        return "VARCHAR(%d)" % (type_.length or self.dialect.text_length)

    def visit_unicode_text(self, type_, **kw):
        log.debug("-->")
        # As visit_text, for national characters (#433).
        return "NVARCHAR(%d)" % (type_.length or self.dialect.text_length)

    def visit_FLOAT4(self, type_, **kw):
        log.debug("-->")
        return "FLOAT4"

    def visit_FLOAT8(self, type_, **kw):
        log.debug("-->")
        return "FLOAT8"

    def visit_DOUBLE_PRECISION(self, type_, **kw):
        log.debug("-->")
        return "DOUBLE PRECISION"

    def visit_TIMESTAMP(self, type_, **kw):
        log.debug("-->")
        return "TIMESTAMP"

    def visit_datetime(self, type_, **kw):
        log.debug("-->")
        return self.visit_TIMESTAMP(type_, **kw)

    def visit_TIME(self, type_, **kw):
        log.debug("-->")
        log.debug(type_.timezone)
        return "TIME%s %s" % (
            "(%d)" % type_.precision
            if getattr(type_, "precision", None) is not None
            else "",
            "WITH TIME ZONE" 
            if type_.timezone 
            else ""
        )

    def visit_TIMETZ(self, type_, **kw):
        log.debug("-->")
        return "TIMETZ"

    def visit_ST_GEOMETRY(self, type_, **kw):
        log.debug("-->")
        if type_.length == 1:
            return "ST_GEOMETRY"
        else:
            return "ST_GEOMETRY(%d)" % type_.length

    def visit_INTERVAL(self, type_, **kw):
        log.debug("-->")
        return "INTERVAL"

    #System Specific
    def visit_OID(self, type_, **kw):
        log.debug("-->")
        return "OID"

    def visit_NAME(self, type_, **kw):
        log.debug("-->")
        return "NAME"

    def visit_BYTEA(self, type_, **kw):
        log.debug("-->")
        return "BYTEA"

    def visit_ABSTIME(self, type_, **kw):
        log.debug("-->")
        return "ABSTIME"

    def visit_unicode(self, type_, **kw):
        # Unicode() has no length by default, and "%d" % None raised
        # TypeError (#851). Use dialect.text_length, as visit_text does.
        return self.visit_NVARCHAR(type_, **kw)

    def visit_VARCHAR(self, type_, **kw):
        # NPS refuses VARCHAR without a length. String() and cast(x, String)
        # have none, so use dialect.text_length (#851). A given length wins.
        return self._render_string_type(
            "VARCHAR", type_.length or self.dialect.text_length, type_.collation)

    def visit_NVARCHAR(self, type_, **kw):
        # As visit_VARCHAR, for national characters (#851).
        return self._render_string_type(
            "NVARCHAR", type_.length or self.dialect.text_length,
            getattr(type_, "collation", None))

   #Check usage of following types
    def visit_HSTORE(self, type_, **kw):
        log.debug("-->")
        return "HSTORE"

    def visit_JSON(self, type_, **kw):
        log.debug("-->")
        return "JSON"

    def visit_JSONB(self, type_, **kw):
        log.debug("-->")
        return "JSONB"

    def visit_large_binary(self, type_, **kw):
        log.debug("-->")
        # NPS refuses BYTEA. VARBINARY is the NPS binary type, and it needs a
        # length (#433).
        return "VARBINARY(%d)" % (type_.length or self.dialect.binary_length)

class NetezzaIdentifierPreparer(compiler.IdentifierPreparer):
    reserved_words = RESERVED_WORDS

# #1019: the key of Connection.info that keeps the NPS version of the
# DBAPI connection, so the catalog module reads it once.
_CATALOG_VERSION_KEY = "smartwire_catalog_nps_version"


def _catalog_true(value):
    """A BOOLEAN catalog value. An ODBC driver can give 't' / 'f' text."""
    if isinstance(value, str):
        return value.strip().lower() not in ("", "f", "false", "0", "no")
    return bool(value)


class _CatalogCursor(object):
    """The cursor that smartwire.catalog uses on a SQLAlchemy connection."""

    def __init__(self, connection):
        self._connection = connection
        self.description = None
        self._rows = []

    def execute(self, statement, parameters=None):
        # exec_driver_sql sends the text as it is, with '?' placeholders,
        # and wraps a driver error in the SQLAlchemy error classes.
        if parameters:
            result = self._connection.exec_driver_sql(statement,
                                                      tuple(parameters))
        else:
            result = self._connection.exec_driver_sql(statement)
        self.description = [(name,) for name in result.keys()]
        self._rows = [tuple(row) for row in result.fetchall()]

    def fetchall(self):
        return list(self._rows)

    def close(self):
        self._rows = []


class _CatalogConnection(object):
    """#1019: lets smartwire.catalog run its statements through a
    SQLAlchemy Connection. The NPS version stays in Connection.info, which
    lives as long as the DBAPI connection."""

    def __init__(self, connection):
        self._connection = connection
        version = self._info().get(_CATALOG_VERSION_KEY)
        if version is not None:
            setattr(self, _catalog.VERSION_ATTRIBUTE, version)

    def _info(self):
        try:
            return self._connection.info
        except NotImplementedError:
            # The connection of Dialect.initialize() (the first connect)
            # has no info. SQLAlchemy reads a NotImplementedError of
            # _get_server_version_info as "no version", so it must not
            # leave this class: the version is then read again later.
            return {}

    def cursor(self):
        return _CatalogCursor(self._connection)

    def keep_version(self):
        version = getattr(self, _catalog.VERSION_ATTRIBUTE, None)
        if version is not None:
            self._info()[_CATALOG_VERSION_KEY] = version


class NetezzaInspector(reflection.Inspector):
    def __init__(self, conn):
        log.debug("-->")
        reflection.Inspector.__init__(self, conn)

    #referenced #checkMore
    def get_table_oid(self, table_name, schema=None):
        log.debug("-->")
        """Return the OID for the given table name."""

        # SA 1.4+/2.0: dialect reflection methods take a Connection and call
        # connection.execute(); self.bind is the Engine (no .execute in 2.0).
        # Use the Inspector's operation context to get a real connection —
        # same pattern get_foreign_table_names already uses below.
        with self._operation_context() as conn:
            return self.dialect.get_table_oid(
                conn, table_name, schema, info_cache=self.info_cache
            )

    def get_foreign_table_names(self, schema=None):
        log.debug("-->")
        """Return a list of FOREIGN TABLE names.

        Behavior is similar to that of :meth:`.Inspector.get_table_names`,
        except that the list is limited to those tables that report a
        ``relkind`` value of ``f``.

        """
        with self._operation_context() as conn:
            return self.dialect._get_foreign_table_names(
                conn, schema, info_cache=self.info_cache
            )

    def get_view_names(self, schema=None, include=("plain", "materialized")):
        log.debug("-->")
        """Return all view names in `schema`.

        :param schema: Optional, retrieve names from a non-default schema.
         For special quoting, use :class:`.quoted_name`.

        :param include: specify which types of views to return.  Passed
         as a string value (for a single type) or a tuple (for any number
         of types).  Defaults to ``('plain', 'materialized')``.

        """

        with self._operation_context() as conn:
            return self.dialect.get_view_names(
                conn, schema, info_cache=self.info_cache, include=include
            )

    def get_procedure_names(self, schema=None):
        """#1019: the names of the stored procedures in `schema`."""
        with self._operation_context() as conn:
            return self.dialect.get_procedure_names(
                conn, schema, info_cache=self.info_cache)

    def get_procedures(self, schema=None):
        """#1019: one dict for each procedure overload, with the keys
        name, arguments, returns, signature and comment."""
        with self._operation_context() as conn:
            return self.dialect.get_procedures(
                conn, schema, info_cache=self.info_cache)

    def get_ddl_statements(self, kind, name, schema=None, **more):
        """#1019: the DDL of one object as a list of statements, in the
        order to run them. kind is 'table', 'view', 'procedure', 'synonym'
        or 'sequence'. A procedure needs arguments=, the 'arguments' text
        of get_procedures()."""
        with self._operation_context() as conn:
            return self.dialect.get_ddl_statements(
                conn, kind, name, schema, **more)

    def get_ddl(self, kind, name, schema=None, **more):
        """#1019: the DDL of one object as one text. To run it, execute
        each statement of get_ddl_statements() on its own."""
        return "\n".join(self.get_ddl_statements(kind, name, schema, **more))

class NetezzaExecutionContext(default.DefaultExecutionContext):
    #referenced
    def fire_sequence(self, seq, type_):
        log.debug("-->")
        return self._execute_scalar(
            (
                "select next value for %s"
                % self.dialect.identifier_preparer.format_sequence(seq)
            ),
            type_,
        )

    #referenced
    def should_autocommit_text(self, statement):
        log.debug("-->")
        return AUTOCOMMIT_REGEXP.match(statement)

# Maps type ids to sqlalchemy types, plus whether they have variable precision
oid_datatype_map = {
    16: (sqltypes.Boolean, False),
    18: (sqltypes.CHAR, False),
    19: (NAME, False),
    20: (sqltypes.BigInteger, False),
    21: (sqltypes.SmallInteger, False),
    23: (sqltypes.Integer, False),
    25: (sqltypes.TEXT, False),
    26: (OID, False),
    700: (sqltypes.REAL, False),
    701: (DOUBLE_PRECISION, False),
    1042: (sqltypes.CHAR, True),
    1043: (sqltypes.String, True),
    1082: (sqltypes.Date, False),
    1083: (TIME, False),
    1184: (TIMESTAMP, False),
    1186: (INTERVAL, False),
    1266: (TIMETZ, False),  # timetz; it was TIMESTAMP (#435)
    1700: (sqltypes.Numeric, False),
    2500: (BYTEINT, False),
    2522: (sqltypes.NCHAR, True),
    2530: (sqltypes.NVARCHAR, True),
    2552: (ST_GEOMETRY, True),
    2568: (sqltypes.VARBINARY, True),
}

class NetezzaDialect(default.DefaultDialect):
    
    name = 'nzdbapi'
    driver = 'smartwire'

    supports_alter = True
    max_identifier_length = 63
    supports_sane_rowcount = True

    supports_native_boolean = True
    supports_smallserial = True

    supports_sequences = True
    sequences_optional = True
    preexecute_autoincrement_sequences = True
    postfetch_lastrowid = False

    supports_comments = True
    supports_default_values = True
    supports_empty_insert = False
    # NPS refuses INSERT ... VALUES (...), (...). With False, SQLAlchemy
    # refuses a multi-row VALUES at compile time with a clear error, and
    # pandas to_sql(method="multi") fails before it reaches the appliance
    # (#434). executemany is the way to insert many rows.
    supports_multivalues_insert = False
    # Default lengths for Text, UnicodeText and LargeBinary with no length
    # (#433). NPS limits a row to 65535 bytes, so the maximum column length
    # (64000) would allow only one such column per table. Set these on
    # engine.dialect to change them.
    text_length = 4000
    binary_length = 32000
    default_paramstyle = "qmark"
    ischema_names = ischema_names
    requires_name_normalize = True

    colspecs = colspecs
    system_case = "UPPERCASE" # Default case considered

    statement_compiler = NetezzaCompiler
    ddl_compiler = NetezzaDDLCompiler
    type_compiler = NetezzaTypeCompiler
    preparer = NetezzaIdentifierPreparer
    execution_ctx_cls = NetezzaExecutionContext
    inspector = NetezzaInspector
    isolation_level = 'READ COMMITTED'
    encoding = 'utf-8'
    log.debug("isolation_level : " + isolation_level) 
    construct_arguments = [
        (
            schema.Table,
            {
                "ignore_search_path": False,
                "tablespace": None,
                "partition_by": None,
                "with_oids": None,
                "on_commit": None,
                "inherits": None,
                # NPS table options (#500): a column list, or "random".
                "distribute_on": None,
                "organize_on": None,
            },
        ),
    ]

    reflection_options = ("postgresql_ignore_search_path",)

    supports_statement_cache = True

    _backslash_escapes = True


    def __init__(
        self,
        isolation_level=None,
        json_serializer=None,
        json_deserializer=None,
        **kwargs
    ):
        log.debug("-->")
        default.DefaultDialect.__init__(self, **kwargs)
        self._json_deserializer = json_deserializer
        self._json_serializer = json_serializer

    def initialize(self, connection):
        log.debug("-->")
        super(NetezzaDialect, self).initialize(connection)
        # PyODBC connector tries to set these to true...
        self.supports_unicode_statements = True
        self.supports_unicode_binds = True
        self.returns_unicode_strings = True
        self.convert_unicode = 'ignore'
        self.ischema_names.update(ischema_names)
        self.system_case = self.get_system_case(connection)
        log.debug (self.system_case)
        log.debug (self._get_current_schema_name(connection))

    def on_connect(self):
        log.debug("-->")
        log.debug(self.isolation_level)
        if self.isolation_level is not None:

            def connect(conn):
                log.debug("-->")
                self.set_isolation_level(conn, self.isolation_level)
                #conn.setencoding(encoding='utf-8')
            return connect
        else:
            return None

    _isolation_lookup = set(
        [
            "SERIALIZABLE",
            "READ UNCOMMITTED",
            "READ COMMITTED",
            "REPEATABLE READ",
        ]
    )

    def get_system_case(self, connection):
        log.debug("-->")
        cursor = connection.execute(sql.text('select identifier_case'))
        resultList = cursor.first()
        cursor.close()
        return resultList[0]  

    #referenced #queryError
    #QueryChange
    def set_isolation_level(self, connection, level):
        log.debug("-->")
        level = level.replace("_", " ")
        if level not in self._isolation_lookup:
            raise exc.ArgumentError(
                "Invalid value '%s' for isolation_level. "
                "Valid isolation levels for %s are %s"
                % (level, self.name, ", ".join(self._isolation_lookup))
            )
        cursor = connection.cursor()
        #cursor.execute(sql.text("SET TRANSACTION ISOLATION LEVEL %s" % level))
        #cursor.execute("COMMIT")
        cursor.close()

    #referenced
    def get_isolation_level(self, connection):
        log.debug("-->")
        return self.isolation_level

    #referenced
    def _get_default_schema_name(self, connection):
        log.debug("-->")
        return connection.scalar(text("select current_schema"))

    def _get_current_schema_name(self, connection):
        log.debug("-->")
        return connection.scalar(text("select current_schema"))

    def is_system_in_lowercase(self):
        log.debug("-->")
        return True if self.system_case == "lowercase" else False

    # ---------------------------------------------------------- catalog
    # #1019: every catalog query of the reflection methods comes from
    # smartwire.catalog, which reads the shared file catalog-queries.json.
    # Before, each method held its own SQL text, so the dialect and the
    # other drivers could read the catalog in different ways.

    def _catalog_rows(self, connection, key, **params):
        """The rows (dicts) of the catalog query `key`. The statement runs
        through the SQLAlchemy connection, so events, logging and the
        error classes of SQLAlchemy apply. A failed read raises."""
        adapter = _CatalogConnection(connection)
        try:
            return _catalog.query(adapter, key, **params)
        finally:
            adapter.keep_version()

    def _catalog_names(self, connection, table_name, schema):
        """(schema, name) as NPS stores them."""
        if schema is None:
            schema = self._get_current_schema_name(connection)
        if not self.is_system_in_lowercase():
            table_name = self.denormalize_name(table_name)
            schema = self.denormalize_name(schema)
        return str(schema), str(table_name)

    def _catalog_schema(self, connection, schema):
        if schema is None:
            schema = self._get_current_schema_name(connection)
        if not self.is_system_in_lowercase():
            schema = self.denormalize_name(schema)
        return str(schema)

    def _catalog_one(self, connection, key, **params):
        """The rows of an exact lookup, or None when the object is not
        there. Every other failure raises."""
        try:
            return self._catalog_rows(connection, key, **params)
        except _catalog.ObjectNotFoundError:
            return None

    #referenced
    def has_table(self, connection, table_name, schema=None, **kw):
        log.debug("-->")
        schema, table_name = self._catalog_names(connection, table_name, schema)
        if self._catalog_one(connection, "table", schema=schema,
                             relation=table_name) is not None:
            return True
        # SQLAlchemy 2.0: has_table() is also true for a view. A CREATE
        # TABLE with the name of a view fails on NPS.
        return self._catalog_one(connection, "view", schema=schema,
                                 view=table_name) is not None

    #referenced
    def has_sequence(self, connection, sequence_name, schema=None, **kw):
        log.debug("-->")
        schema, sequence_name = self._catalog_names(
            connection, sequence_name, schema)
        return bool(self._catalog_rows(
            connection, "sequences",
            schema_pattern=_catalog.escape_like(schema),
            sequence_pattern=_catalog.escape_like(sequence_name)))

    #QueryChange
    def _get_server_version_info(self, connection):
        log.debug("-->")
        adapter = _CatalogConnection(connection)
        try:
            # (11, 2, 1): the first three numbers, as before.
            return tuple(_catalog.server_version(adapter)[:3])
        finally:
            adapter.keep_version()

    @reflection.cache
    def get_table_oid(self, connection, table_name, schema=None, **kw):
        """Fetch the object id for table_name (a table, a view, a sequence
        or a synonym). No such object raises NoSuchTableError."""
        log.debug("-->")
        schema, name = self._catalog_names(connection, table_name, schema)
        rows = self._catalog_one(connection, "table", schema=schema,
                                 relation=name)
        if rows:
            return rows[0]["objid"]
        like = _catalog.escape_like
        for key, pattern in (("views", "view_pattern"),
                             ("sequences", "sequence_pattern"),
                             ("synonyms", "synonym_pattern")):
            rows = self._catalog_rows(connection, key,
                                      schema_pattern=like(schema),
                                      **{pattern: like(name)})
            if rows:
                return rows[0]["objid"]
        raise exc.NoSuchTableError(table_name)

    def _require_relation(self, connection, table_name, schema, **kw):
        """Raise NoSuchTableError when the relation is not there. The key
        queries give no row for a table with no key and for a table that
        does not exist; this lookup tells the two cases apart."""
        self.get_table_oid(connection, table_name, schema,
                           info_cache=kw.get("info_cache"))

    @reflection.cache
    def get_schema_names(self, connection, **kw):
        log.debug("-->")
        return [r["schema"] for r in self._catalog_rows(connection, "schemas")]

    def _table_names(self, connection, schema, objtype=None):
        params = {}
        if schema is not None:
            params["schema_pattern"] = _catalog.escape_like(schema)
        if objtype is not None:
            params["objtype_pattern"] = _catalog.escape_like(objtype)
        # get_columns normalises the names (#339). The table names must use
        # the same case, or SQLAlchemy cannot find a reflected table (#432).
        return [self.normalize_name(r["tablename"])
                for r in self._catalog_rows(connection, "tables", **params)]

    @reflection.cache
    def get_table_names(self, connection, schema=None, **kw):
        log.debug("-->")
        return self._table_names(connection,
                                 self._catalog_schema(connection, schema))

    @reflection.cache
    def _get_foreign_table_names(self, connection, schema=None, **kw):
        log.debug("-->")
        # #1019: the old query read a column RELKIND, which _v_table does
        # not have, so the call always failed. The foreign tables of NPS
        # are the external tables.
        return self._table_names(connection,
                                 self._catalog_schema(connection, schema),
                                 "EXTERNAL TABLE")

    @reflection.cache
    def get_temp_table_names(self, connection, **kw):
        return self._table_names(connection, None, "TEMP TABLE")

    @reflection.cache
    def get_view_names(
        self, connection, schema=None, include=("plain", "materialized"), **kw
    ):
        log.debug("-->")
        schema = self._catalog_schema(connection, schema)
        return [self.normalize_name(r["viewname"]) for r in self._catalog_rows(
            connection, "views", schema_pattern=_catalog.escape_like(schema))]

    @reflection.cache
    def get_sequence_names(self, connection, schema=None, **kw):
        """#1019: the sequences of a schema (Inspector.get_sequence_names)."""
        log.debug("-->")
        schema = self._catalog_schema(connection, schema)
        return [self.normalize_name(r["seqname"]) for r in self._catalog_rows(
            connection, "sequences",
            schema_pattern=_catalog.escape_like(schema))]

    @reflection.cache
    def get_procedure_names(self, connection, schema=None, **kw):
        """#1019: the stored procedures of a schema, each name once. An
        overloaded procedure has several rows in get_procedures()."""
        log.debug("-->")
        names = []
        for row in self.get_procedures(connection, schema,
                                       info_cache=kw.get("info_cache")):
            if row["name"] not in names:
                names.append(row["name"])
        return names

    @reflection.cache
    def get_procedures(self, connection, schema=None, **kw):
        """#1019: one dict for each procedure overload: name, arguments
        (the text that get_ddl needs), returns, signature and comment."""
        log.debug("-->")
        schema = self._catalog_schema(connection, schema)
        return [{"name": self.normalize_name(r["procedure"]),
                 "arguments": r["arguments"], "returns": r["returns"],
                 "signature": r["proceduresignature"],
                 "comment": r["description"]}
                for r in self._catalog_rows(
                    connection, "procedures",
                    schema_pattern=_catalog.escape_like(schema))]

    def get_ddl_statements(self, connection, kind, name, schema=None, **more):
        """#1019: the DDL of one object as a list of statements, from the
        rules of the shared catalog file. kind is 'table', 'view',
        'procedure', 'synonym' or 'sequence'. A procedure needs
        arguments=, the 'arguments' text of get_procedures(). No such
        object raises NoSuchTableError."""
        log.debug("-->")
        schema, name = self._catalog_names(connection, name, schema)
        if str(kind).lower() == "sequence" and more.get("database") is None:
            # The sequence rule needs the database name as NPS stores it.
            rows = self._catalog_rows(
                connection, "sequences",
                schema_pattern=_catalog.escape_like(schema),
                sequence_pattern=_catalog.escape_like(name))
            if not rows:
                raise exc.NoSuchTableError(name)
            more["database"] = rows[0]["database"]
        adapter = _CatalogConnection(connection)
        # The names above are as NPS stores them. A named catalog function
        # folds a plain name, so double quotes keep the stored case.
        quote = _catalog.quote_identifier
        more = dict(more)
        if more.get("database") is not None:
            more["database"] = quote(more["database"])
        try:
            return _catalog.ddl_statements(
                adapter, kind, quote(name), quote(schema), **more)
        except _catalog.ObjectNotFoundError:
            raise exc.NoSuchTableError(name) from None
        finally:
            adapter.keep_version()

    @reflection.cache
    def get_view_definition(self, connection, view_name, schema=None, **kw):
        log.debug("-->")
        schema, name = self._catalog_names(connection, view_name, schema)
        rows = self._catalog_one(connection, "view", schema=schema, view=name)
        if rows is None:
            # Before, a view that is not there gave None, which reads as
            # "a view with no definition".
            raise exc.NoSuchTableError(view_name)
        return rows[0]["definition"]

    @reflection.cache
    def get_columns(self, connection, table_name, schema=None, **kw):
        log.debug("-->")
        schema, name = self._catalog_names(connection, table_name, schema)
        rows = self._catalog_one(connection, "columns", schema=schema,
                                 relation=name)
        if rows is None:
            raise exc.NoSuchTableError(table_name)
        # format columns
        columns = []
        for row in rows:
            typeid, format_type = row["atttypid"], row["format_type"]
            coltype_class, has_length = oid_datatype_map[typeid]
            if coltype_class is sqltypes.Numeric:
                precision, scale = re.match(
                    r'numeric\((\d+),(\d+)\)', format_type, re.I).groups()
                coltype = coltype_class(int(precision), int(scale))
            elif has_length:
                coltype = coltype_class(row["attcolleng"])
            else:
                coltype = coltype_class()
            columns.append({
                # The dialect sets requires_name_normalize, so SQLAlchemy
                # expects lower case for a case-insensitive name (#339).
                'name': self.normalize_name(row["attname"]),
                'type': coltype,
                'nullable': not _catalog_true(row["attnotnull"]),
                'default': row["coldefault"],
                'comment': row["description"],
            })
        return columns

    @reflection.cache
    def get_pk_constraint(self, connection, table_name, schema=None, **kw):
        log.debug("-->")
        self._require_relation(connection, table_name, schema, **kw)
        schema, name = self._catalog_names(connection, table_name, schema)
        # Use the same case as get_columns, or SQLAlchemy matches no column
        # and the reflected table has no primary key. The query keeps the
        # key order of the constraint (#432).
        rows = self._catalog_rows(connection, "primary_key", schema=schema,
                                  relation=name)
        cols = [self.normalize_name(r["attname"]) for r in rows]
        name = self.normalize_name(rows[0]["constraintname"]) if rows else None
        return {"constrained_columns": cols, "name": name}

    @reflection.cache
    def get_foreign_keys(
        self,
        connection,
        table_name,
        schema=None,
        postgresql_ignore_search_path=False,
        **kw
    ):
        log.debug("-->")
        self._require_relation(connection, table_name, schema, **kw)
        named_schema = schema
        schema, name = self._catalog_names(connection, table_name, schema)
        # One catalog row per key column. Group the rows by constraint, in
        # key order, so a composite foreign key is ONE constraint. Normalise
        # the names like get_columns, or SQLAlchemy matches no column (#432).
        fkeys = {}
        for row in self._catalog_rows(connection, "foreign_keys",
                                      schema=schema, relation=name):
            pkschema = row["pkschema"]
            if named_schema is not None and (
                    schema == pkschema or schema == pkschema.lower()):
                # The referred table is in the schema that the caller named.
                pkschema = self.normalize_name(pkschema)
            else:
                pkschema = None
            conname = row["constraintname"]
            fkey_d = fkeys.get(conname)
            if fkey_d is None:
                fkey_d = fkeys[conname] = {
                    "name": self.normalize_name(conname),
                    "constrained_columns": [],
                    "referred_schema": pkschema,
                    "referred_table": self.normalize_name(row["pkrelation"]),
                    "referred_columns": [],
                }
            fkey_d["constrained_columns"].append(
                self.normalize_name(row["attname"]))
            fkey_d["referred_columns"].append(
                self.normalize_name(row["pkattname"]))
        return list(fkeys.values())

    @reflection.cache
    def get_indexes(self, connection, table_name, schema, **kw):
        log.debug("-->")
        '''Netezza doesn't have indexes'''
        return []

    @reflection.cache
    def get_unique_constraints(
        self, connection, table_name, schema=None, **kw
    ):
        log.debug("-->")
        self._require_relation(connection, table_name, schema, **kw)
        schema, name = self._catalog_names(connection, table_name, schema)
        uniques = {}
        # The query orders the rows by constraint and key position.
        for row in self._catalog_rows(connection, "unique_keys",
                                      schema=schema, relation=name):
            uniques.setdefault(row["constraintname"], []).append(
                row["attname"])
        # Normalise like get_columns, or SQLAlchemy matches no column (#432).
        return [
            {"name": self.normalize_name(conname),
             "column_names": [self.normalize_name(c) for c in cols]}
            for conname, cols in uniques.items()
        ]

    @reflection.cache
    def get_table_comment(self, connection, table_name, schema=None, **kw):
        log.debug("-->")
        schema, name = self._catalog_names(connection, table_name, schema)
        # The user views hold the comment; the system table _t_description
        # is refused to a normal user (#339).
        rows = self._catalog_one(connection, "table", schema=schema,
                                 relation=name)
        if rows is None:
            rows = self._catalog_one(connection, "view", schema=schema,
                                     view=name)
        if rows is None:
            raise exc.NoSuchTableError(table_name)
        return {"text": rows[0]["description"]}

    @reflection.cache
    def get_table_options(self, connection, table_name, schema=None, **kw):
        log.debug("-->")
        # Return the distribution and organize keys, so a table made from
        # reflected metadata keeps them (#500). A RANDOM table has no rows
        # in _v_table_dist_map, and RANDOM is the default of CREATE TABLE.
        self._require_relation(connection, table_name, schema, **kw)
        schema, name = self._catalog_names(connection, table_name, schema)
        options = {}
        dist = [self.normalize_name(r["attname"]) for r in self._catalog_rows(
            connection, "distribution_columns", schema=schema, relation=name)]
        if dist:
            options["nzdbapi_distribute_on"] = dist
        org = [self.normalize_name(r["attname"]) for r in self._catalog_rows(
            connection, "organize_columns", schema=schema, relation=name)]
        if org:
            options["nzdbapi_organize_on"] = org
        return options

    @reflection.cache
    def get_check_constraints(self, connection, table_name, schema=None, **kw):
        log.debug("-->")
        return []

'''
Query should be in format

import smartwire_sqlalchemy as nz

sel = "select * from testdt"
CreateTableAs('testCTA', sel, False, "NZ_DATE, NZ_DATETIME", 'NZ_DATE, NZ_DATETIME')
It will be constructed as
 CREATE  TABLE testCTA AS (
        select * from testdt
           ) DISTRIBUTE ON (NZ_DATE,NZ_DATETIME)
    ORGANIZE ON (NZ_DATE, NZ_DATETIME)
'''
class CreateTableAs(Executable, ClauseElement):
    """Create a CREATE TABLE AS SELECT ... statement.

    It is an executable clause, not a DDLElement (#500): the Select is
    compiled with the statement, so its bound values reach the driver as
    parameters. Before, str(select) put the placeholder text ':nm_1' in the
    SQL and NPS refused it.
    """
    inherit_cache = False

    def __init__(self,
                 new_table_name,
                 select_query,
                 temporary = False,
                 distribute_on = 'random',
                 organize_on=''):
        log.debug("-->") 
        super(CreateTableAs, self).__init__()
        self.select_query = select_query
        self.temporary = temporary
        self.new_table_name = new_table_name
        self.distribute_on = distribute_on
        self.organize_on = organize_on

    def _columns(self, cols, preparer):
        return ", ".join(preparer.quote(c.strip()) for c in cols.split(",") if c.strip())

    def distribute_clause(self, preparer=None):
        log.debug("-->") 
        if self.distribute_on.lower() != 'random':
            if preparer is None:
                return '({})'.format(''.join(self.distribute_on.split()))
            return '({})'.format(self._columns(self.distribute_on, preparer))
        else:
            log.debug("Random") 
            return 'RANDOM'

    def organize_clause(self, preparer=None):
        if self.organize_on:
            if preparer is None:
                return 'ORGANIZE ON ({})'.format(''.join(self.organize_on.split()))
            return 'ORGANIZE ON ({})'.format(self._columns(self.organize_on, preparer))
        else:
            return '' 

@compiles(CreateTableAs)
def visit_create_table_as(element, compiler, **kw):
    log.debug("-->") 
    '''compiles a ctas statement'''
    name = element.new_table_name
    # A name in double quotes stays as the caller wrote it (the old usage).
    # Any other name is quoted by the dialect when it needs quotes (#500).
    if not name.startswith('"'):
        name = compiler.preparer.quote(name)
    createStmt = """
        CREATE {tmp}TABLE {name} AS (
        {select}
        ) DISTRIBUTE ON {distribute}
    """.format(
        tmp = 'TEMP ' if element.temporary else '',
        name = name,
        select = compiler.process(element.select_query, **kw),
        distribute = element.distribute_clause(compiler.preparer),
    )
    return createStmt + element.organize_clause(compiler.preparer)

# #497: register the Alembic impl when Alembic is installed. find_spec
# keeps a real error in alembic_impl visible; only "no Alembic" is skipped.
import importlib.util as _importlib_util  # noqa: E402
if _importlib_util.find_spec("alembic") is not None:
    from . import alembic_impl  # noqa: E402,F401
