"""Catalog API and DDL reconstruction for NPS (#944, the reference version).

Every catalog query and every DDL rule is DATA: the file
``catalog-queries.json`` in this package, a byte-equal copy of
``smartwire-drivers/catalog-queries.json`` (#943). This module holds no SQL
and no DDL text. A change of a query or of a DDL clause is a change of the
file, not of this code.

    import smartwire
    from smartwire import catalog

    conn = smartwire.connect(...)
    catalog.tables(conn, schema_pattern="ADMIN")       # a list of dict rows
    catalog.columns(conn, "ORDERS", schema="ADMIN")
    catalog.keys(conn, "ORDERS", schema="ADMIN")
    print(catalog.ddl(conn, "table", "ORDERS", schema="ADMIN"))

Rules (the parameter contract of the file):

* A name that a named function takes (a list, columns, keys, ddl,
  export_ddl) is read as an SQL statement reads it (the section
  ``identifier_folds`` of the file): a plain name folds to the
  identifier_case of the server (``admin`` finds ADMIN) and a name in double
  quotes keeps its case (``'"MixedCase"'``; ``""`` is one quote). A LIKE
  pattern follows the same rule. ``query()`` is the generic call: it takes a
  name as NPS stores it and does not fold.
* A pattern is a LIKE pattern. ``escape_like()`` makes a pattern that
  matches a name exactly. None means "every name".
* A value goes to the server through the parameter API of the driver. An
  identifier (a database name in ``FROM "DB".._v_table``) is checked and
  quoted here.
* A failed read raises. It never returns an empty list. An exact lookup
  that finds no row raises ``ObjectNotFoundError`` where the file says
  ``empty_means: not_found``; an empty list is a valid answer only where
  the file says ``empty``.
* Each row is a dict. Its keys are the lower-case names of the ``columns``
  of the query row.

How the port in another driver must behave is this file plus the gate
reader ``packaging/catalog_queries.py``; both give the same SQL and the
same DDL text for the same rows.
"""
import json
import os
import re
import threading

from smartwire import core

__all__ = [
    "CatalogError", "ObjectNotFoundError", "databases", "schemas", "tables",
    "views", "columns", "procedures", "synonyms", "sequences", "keys", "ddl",
    "table_sizes", "sessions", "running_queries", "query_history", "users",
    "groups", "group_members", "functions", "aggregates", "objects",
    "plain_views", "external_table", "export_ddl",
    "ddl_statements", "query", "build", "server_version", "escape_like",
    "identifier_case", "fold_name",
    "quote_identifier", "document", "DDL_KINDS", "FILE_NAME",
    "SUPPORTED_FILE_VERSION", "VERSION_ATTRIBUTE", "parse_version",
]

FILE_NAME = "catalog-queries.json"
# The 'version' of the file layout that this reader knows.
SUPPORTED_FILE_VERSION = 1

_PARAM_KINDS = ("value", "like", "int", "identifier")
# {FROM}, {FROM:_v_x} and {IDENT:name}, found in ONE pass: text that one
# placeholder puts in is never scanned again, so a database with the name
# "{IDENT:schema}" stays inside its quotes.
_SQL_PLACEHOLDER_RE = re.compile(
    r"\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}")
_DDL_PLACEHOLDER_RE = re.compile(r"\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}")
_VIEW_RE = re.compile(r"^_v_[a-z0-9_]+$")
_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_FALSE_TEXTS = ("", "f", "false", "0", "no")
# The attribute of the connection object that keeps the parsed server
# version. A wrapper of a connection (the SQLAlchemy dialect) can set it
# to give a version that it already knows.
VERSION_ATTRIBUTE = "_catalog_nps_version"
_VERSION_ATTR = VERSION_ATTRIBUTE


class CatalogError(core.Error):
    """The catalog file, a parameter or a catalog row is not usable. A
    server error of a catalog query is the driver's own error class, not
    this one."""


class ObjectNotFoundError(CatalogError):
    """An exact lookup found no row: no such object (or no right to see
    it)."""


# ---------------------------------------------------------------- the file

_doc_lock = threading.Lock()
_doc_cache = {}


def _file_path():
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), FILE_NAME)


def _check_document(doc, path):
    """The structure that this reader relies on. The full validation is the
    packaging gate; this check makes a damaged or newer file an error at
    load time and not a KeyError in the middle of a call."""
    if not isinstance(doc, dict):
        raise CatalogError("%s: the file must hold a JSON object" % path)
    if doc.get("version") != SUPPORTED_FILE_VERSION:
        raise CatalogError(
            "%s: file version %r is not supported (this driver reads "
            "version %d)" % (path, doc.get("version"), SUPPORTED_FILE_VERSION))
    queries, ddl_part = doc.get("queries"), doc.get("ddl")
    if not isinstance(queries, list) or not queries:
        raise CatalogError("%s: 'queries' must be a non-empty list" % path)
    for i, row in enumerate(queries):
        where = "%s: queries[%d]" % (path, i)
        if not isinstance(row, dict) or not isinstance(row.get("key"), str):
            raise CatalogError("%s has no key" % where)
        where += " " + row["key"]
        if not isinstance(row.get("rule_order"), int) \
                or not isinstance(row.get("is_active"), bool) \
                or not isinstance(row.get("sql"), str) \
                or row.get("empty_means") not in ("not_found", "empty"):
            raise CatalogError("%s needs rule_order, is_active, sql and "
                               "empty_means" % where)
        cols = row.get("columns")
        if not isinstance(cols, list) or not cols \
                or not all(isinstance(c, str) and c for c in cols):
            raise CatalogError("%s: 'columns' must be a list of names" % where)
        view = row.get("view")
        if view is not None and not (isinstance(view, str)
                                     and _VIEW_RE.match(view)):
            # The view name goes into the SQL text as it is.
            raise CatalogError("%s: 'view' must be a _v_ view name" % where)
        params = row.get("params")
        if not isinstance(params, list):
            raise CatalogError("%s: 'params' must be a list" % where)
        for p in params:
            if not isinstance(p, dict) or not isinstance(p.get("name"), str) \
                    or p.get("kind") not in _PARAM_KINDS:
                raise CatalogError("%s: each param needs a name and a kind "
                                   "in %s" % (where, ", ".join(_PARAM_KINDS)))
    if not isinstance(ddl_part, dict) \
            or not isinstance(ddl_part.get("objects"), list) \
            or not isinstance(ddl_part.get("statement_terminator"), str) \
            or not ddl_part["statement_terminator"]:
        raise CatalogError("%s: 'ddl' needs objects and "
                           "statement_terminator" % path)
    for i, obj in enumerate(ddl_part["objects"]):
        where = "%s: ddl.objects[%d]" % (path, i)
        if not isinstance(obj, dict) or not isinstance(obj.get("object"), str) \
                or not isinstance(obj.get("rule_order"), int) \
                or not isinstance(obj.get("is_active"), bool) \
                or not isinstance(obj.get("sources"), dict) \
                or obj.get("object_source") not in obj["sources"] \
                or not isinstance(obj.get("clause_order"), list) \
                or not isinstance(obj.get("clauses"), dict) \
                or not isinstance(obj.get("params"), list):
            raise CatalogError("%s is not a complete DDL object row" % where)
        for cname in obj["clause_order"]:
            clause = obj["clauses"].get(cname)
            if not isinstance(clause, dict) \
                    or not isinstance(clause.get("template"), str):
                raise CatalogError("%s %s: clause %r needs a template"
                                   % (where, obj["object"], cname))
    return doc


def document(path=None):
    """The parsed catalog file. The shipped file loads once per process. A
    file that cannot be read or parsed raises CatalogError."""
    shipped = path is None
    path = _file_path() if shipped else path
    with _doc_lock:
        if shipped and path in _doc_cache:
            return _doc_cache[path]
        try:
            with open(path, encoding="utf-8") as handle:
                doc = json.load(handle)
        except (OSError, ValueError) as exc:
            raise CatalogError("cannot read %s: %s" % (path, exc)) from None
        _check_document(doc, path)
        if shipped:
            _doc_cache[path] = doc
        return doc


# ---------------------------------------------------------------- versions

def parse_version(text):
    """'Release 7.2.1.11-P2 [Build 7]' or '11.2' -> (7, 2, 1, 11)."""
    m = re.search(r"(\d+(?:\.\d+)*)", str(text).split("Release", 1)[-1])
    if not m:
        raise CatalogError("no NPS version in %r" % (text,))
    return tuple(int(x) for x in m.group(1).split("."))


def _in_range(row, version):
    # A bound compares on as many numbers as it has: max_nps "7.2" holds
    # 7.2.1.11.
    lo, hi = row.get("min_nps"), row.get("max_nps")
    if lo is not None:
        bound = parse_version(lo)
        if version[:len(bound)] < bound:
            return False
    if hi is not None:
        bound = parse_version(hi)
        if version[:len(bound)] > bound:
            return False
    return True


def _pick(rows, version, what):
    """The first active row in rule_order whose version range holds the
    server version. No such row is an error, never a guess."""
    if isinstance(version, str):
        version = parse_version(version)
    for row in sorted(rows, key=lambda r: r["rule_order"]):
        if row["is_active"] and _in_range(row, version):
            return row
    raise CatalogError("no active row for %s on NPS %s"
                       % (what, ".".join(map(str, version))))


def _query_row(doc, key, version):
    return _pick([r for r in doc["queries"] if r["key"] == key], version,
                 "the catalog query %r" % (key,))


def _ddl_object(doc, kind, version):
    return _pick([o for o in doc["ddl"]["objects"] if o["object"] == kind],
                 version, "the DDL object %r" % (kind,))


def _ddl_kinds():
    return tuple(sorted({o["object"] for o in document()["ddl"]["objects"]
                         if o["is_active"]}))


# The object kinds that ddl() can render, from the shipped file.
DDL_KINDS = _ddl_kinds()


# ---------------------------------------------------------------- SQL

def quote_identifier(name):
    """The name as a quoted SQL identifier: "..." with each " doubled.

    A name must be text, not empty and with no NUL character. NPS refuses
    a double quote inside a name; the quote is doubled all the same, so
    that no name can end the quoted text."""
    if not isinstance(name, str):
        raise CatalogError("an identifier must be text, not %s"
                           % type(name).__name__)
    if name == "":
        # An empty database name must not mean "the current database".
        raise CatalogError("an identifier must not be empty")
    if "\x00" in name:
        raise CatalogError("an identifier must not hold a NUL character")
    return '"' + name.replace('"', '""') + '"'


def _quote_literal(text):
    text = "" if text is None else str(text)
    if "\x00" in text:
        raise CatalogError("a catalog text holds a NUL character")
    return "'" + text.replace("'", "''") + "'"


def escape_like(name):
    """A LIKE pattern that matches `name` and nothing else: a backslash
    before each '_', '%' and backslash (the 'like_escape' of the file)."""
    if not isinstance(name, str):
        raise CatalogError("a name must be text, not %s" % type(name).__name__)
    esc = document()["parameter_contract"]["like_escape"]
    return "".join(esc + ch if ch in ("_", "%", esc) else ch for ch in name)


def _named_params(sql):
    """Yield (start, end, name) for each :name outside literals, quoted
    names and :: casts."""
    i, n = 0, len(sql)
    while i < n:
        ch = sql[i]
        if ch in ("'", '"'):
            j = i + 1
            while j < n:
                if sql[j] == ch:
                    if j + 1 < n and sql[j + 1] == ch:   # '' or "" inside
                        j += 2
                        continue
                    break
                j += 1
            i = j + 1
            continue
        if ch == ":":
            if i + 1 < n and sql[i + 1] == ":":          # '0'::NUMERIC
                i += 2
                continue
            m = _NAME_RE.match(sql, i + 1)
            if m:
                yield i, m.end(), m.group(0)
                i = m.end()
                continue
        i += 1


def _check_value(key, p, value):
    """One parameter value by its kind. A wrong type is an error here: the
    driver must not send a number where the catalog holds a name."""
    name, kind = p["name"], p["kind"]
    if kind == "int":
        if isinstance(value, bool) or not isinstance(value, int):
            raise CatalogError("query %r: the parameter %r must be an "
                               "integer, not %r" % (key, name, value))
        return value
    if not isinstance(value, str):
        raise CatalogError("query %r: the parameter %r must be text, not %s"
                           % (key, name, type(value).__name__))
    if "\x00" in value:
        raise CatalogError("query %r: the parameter %r holds a NUL "
                           "character" % (key, name))
    return value


def build(row, params=None, placeholder="?"):
    """(sql, values) of one query row: {FROM} and {IDENT:x} are filled with
    quoted identifiers, and each :name becomes `placeholder`, with the
    values in the order of the placeholders.

    A parameter that is absent or None takes its default. A required
    parameter with no value is an error, never a NULL bind: "schema LIKE
    NULL" gives no row, which would read as "no tables"."""
    key = row["key"]
    params = dict(params or {})
    defs = {p["name"]: p for p in row["params"]}
    unknown = sorted(set(params) - set(defs))
    if unknown:
        raise CatalogError("query %r has no parameter %s"
                           % (key, ", ".join(unknown)))
    values = {}
    for name, p in defs.items():
        value = params.get(name)
        if value is None:
            value = p.get("default")
        if value is not None:
            value = _check_value(key, p, value)
        values[name] = value

    def fill(m):
        if m.group(2) is None:                      # {FROM} or {FROM:_v_x}
            view = m.group(1) or row["view"]
            if not view:
                raise CatalogError("query %r uses {FROM} but has no view"
                                   % (key,))
            database = values.get("database")
            if database is None:
                return view
            return quote_identifier(database) + ".." + view
        if defs.get(m.group(2), {}).get("kind") != "identifier":
            # Only an 'identifier' parameter may go into the SQL text.
            raise CatalogError("query %r: {IDENT:%s} is not an identifier "
                               "parameter" % (key, m.group(2)))
        value = values.get(m.group(2))
        if value is None:
            raise CatalogError("query %r needs the identifier %r"
                               % (key, m.group(2)))
        return quote_identifier(value)

    sql = _SQL_PLACEHOLDER_RE.sub(fill, row["sql"])
    out, ordered, last = [], [], 0
    for start, end, name in _named_params(sql):
        if name not in defs or defs[name]["kind"] == "identifier":
            raise CatalogError("query %r uses :%s, which is not a value "
                               "parameter of the row" % (key, name))
        if values[name] is None:
            raise CatalogError("query %r needs the parameter %r"
                               % (key, name))
        out.append(sql[last:start])
        out.append(placeholder)
        ordered.append(values[name])
        last = end
    out.append(sql[last:])
    return "".join(out), ordered


# ---------------------------------------------------------------- reading

def server_version(conn):
    """The NPS version of the connection as a tuple, for example
    (11, 2, 1, 10). The driver reads it once for each connection."""
    cached = getattr(conn, _VERSION_ATTR, None)
    if cached is not None:
        return cached
    doc = document()
    rows = [r for r in doc["queries"] if r["key"] == "nps_version"
            and r["is_active"]]
    if not rows:
        raise CatalogError("the catalog file has no active 'nps_version' "
                           "query")
    # The version query cannot depend on the version: the first active row.
    row = sorted(rows, key=lambda r: r["rule_order"])[0]
    found = _run(conn, row, {})
    if len(found) != 1:
        raise CatalogError("the server gave %d version rows, not 1"
                           % len(found))
    version = parse_version(found[0]["version"])
    try:
        setattr(conn, _VERSION_ATTR, version)
    except AttributeError:
        pass        # an object with no such slot: read it again next time
    return version


def _run(conn, row, params):
    """Run one query row and return its rows as dicts. Every failure of the
    statement propagates: a failed read is never an empty list."""
    # '?' is the placeholder that the driver binds by position, whatever
    # smartwire.paramstyle says. The driver skips a '?' inside a literal
    # or a quoted name, so a database with '?' in its name is safe.
    sql, values = build(row, params, placeholder="?")
    cursor = conn.cursor()
    try:
        if values:
            cursor.execute(sql, values)
        else:
            cursor.execute(sql)
        description = cursor.description
        if description is None:
            raise CatalogError("query %r gave no result set" % (row["key"],))
        names = []
        for column in description:
            name = column[0]
            if isinstance(name, (bytes, bytearray)):
                name = bytes(name).decode("utf8")
            names.append(name.lower())
        wanted = [c.lower() for c in row["columns"]]
        if names != wanted:
            # A view of another NPS version with other columns must not
            # put a value under the wrong name.
            raise CatalogError(
                "query %r: the server gave the columns %s, and the catalog "
                "file names %s" % (row["key"], ", ".join(names),
                                   ", ".join(wanted)))
        return [dict(zip(wanted, record)) for record in cursor.fetchall()]
    finally:
        cursor.close()


def _fetch(conn, doc, key, version, params):
    row = _query_row(doc, key, version)
    rows = _run(conn, row, params)
    if not rows and row["empty_means"] == "not_found":
        raise ObjectNotFoundError(
            "query %r found no row: no such object %s"
            % (key, _describe(params)))
    return rows


def _describe(params):
    return ", ".join("%s=%r" % (k, v) for k, v in sorted(params.items())
                     if v is not None)


_CASE_ATTR = "_catalog_identifier_case"


def identifier_case(conn):
    """The identifier_case of the server ('UPPERCASE' on both lab
    appliances), read once for each connection."""
    cached = getattr(conn, _CASE_ATTR, None)
    if cached is not None:
        return cached
    doc, version = document(), server_version(conn)
    spec = _folds(doc)
    found = _fetch(conn, doc, spec["query"], version, {})
    if len(found) != 1:
        raise CatalogError("the server gave %d identifier_case rows, not 1"
                           % len(found))
    value = found[0]["identifier_case"]
    _fold_row(doc, value)       # an unknown case is an error now
    try:
        setattr(conn, _CASE_ATTR, value)
    except AttributeError:
        pass        # an object with no such slot: read it again next time
    return value


def _folds(doc):
    spec = doc.get("identifier_folds")
    if not isinstance(spec, dict) or not isinstance(spec.get("rows"), list) \
            or not isinstance(spec.get("query"), str):
        raise CatalogError("the catalog file has no identifier_folds section")
    return spec


def _fold_each(fold):
    """A fold that works on one character at a time. NPS folds each
    character on its own and keeps a character that has no
    single-character form: it stores icx_straße as ICX_STRAßE, while
    Python's str.upper() gives ICX_STRASSE (the same for the lower case of
    a dotted capital I)."""
    def apply(text):
        return "".join(c if len(fold(c)) != 1 else fold(c) for c in text)
    return apply


_FOLDS = {"upper": _fold_each(str.upper), "lower": _fold_each(str.lower)}


def _fold_row(doc, case):
    """The first active row of identifier_folds.rows in rule_order for the
    identifier_case of the server. An unknown case is an error, never a
    guess."""
    rows = [r for r in _folds(doc)["rows"]
            if r.get("is_active") and r.get("identifier_case") == case]
    if not isinstance(case, str) or not rows:
        raise CatalogError("no active identifier_folds row for "
                           "identifier_case %r" % (case,))
    row = sorted(rows, key=lambda r: r["rule_order"])[0]
    if row.get("fold") not in _FOLDS:
        raise CatalogError("identifier_folds row %r has the unknown fold %r"
                           % (case, row.get("fold")))
    return row


# NAME TRIM: the blanks that SQL reads around a name.
_NAME_BLANKS = " \t\r\n\f\v"


def _trim_name(text):
    """NAME TRIM (review of jdbc #1117): blanks around a name are not part
    of it, as in SQL. A quoted name keeps the blanks inside its quotes."""
    return text.strip(_NAME_BLANKS)


def fold_name(doc, case, text):
    """A plain name folds the way the server folds an unquoted name. A name
    in double quotes keeps its case: the quotes go and a doubled quote is
    one quote. A name that starts with a double quote must end with one,
    with every quote inside doubled. Blanks around the name go first
    (_trim_name), so " id" and "id " fold to ID, as SQL reads them; this is
    the one place of the rule for the catalog and the load."""
    if not isinstance(text, str):
        raise CatalogError("a name must be text, not %s"
                           % type(text).__name__)
    text = _trim_name(text)
    if text.startswith('"'):
        # A quoted name keeps its case: it needs no identifier_case.
        body = text[1:-1] if len(text) >= 2 and text.endswith('"') else None
        if body is None or body.replace('""', "").count('"'):
            raise CatalogError("the quoted name %r is not complete: a quote "
                               "inside must be doubled" % (text,))
        return body.replace('""', '"')
    return _FOLDS[_fold_row(doc, case)["fold"]](text)


def _fold_params(conn, params):
    """The parameters of a named function with each name and LIKE pattern
    read by fold_name (the section identifier_folds). A number, an object
    type, the arguments of a procedure and None stay as they are."""
    doc = document()
    spec = _folds(doc)
    names = set(spec["name_params"]) | set(spec["pattern_params"])
    todo = [k for k, v in params.items() if k in names and v is not None]
    out = dict(params)
    case = None
    for k in todo:
        value = params[k]
        if case is None and not (isinstance(value, str)
                                 and _trim_name(value).startswith('"')):
            case = identifier_case(conn)    # read once, only for a plain name
        out[k] = fold_name(doc, case, value)
    return out


def _named(conn, key, **params):
    """query() for a named function: a plain name folds first."""
    doc = document()
    return _fetch(conn, doc, key, server_version(conn),
                  _fold_params(conn, params))


def query(conn, key, **params):
    """Run the catalog query `key` of the file with its named parameters
    and return the rows as a list of dicts.

    This is the generic entry point: a query row that a later file adds
    works with no new code."""
    doc = document()
    return _fetch(conn, doc, key, server_version(conn), params)


def _system(params, name, include_system):
    # min_objid / min_schemaid 0 lists the system objects too.
    if include_system:
        params[name] = 0
    return params


def databases(conn, pattern=None):
    """The databases whose name matches the LIKE pattern (None: all)."""
    return _named(conn, "databases", database_pattern=pattern)


def schemas(conn, pattern=None, database=None, include_system=False):
    """The schemas of `database` (None: the current database)."""
    return _named(conn, "schemas", **_system(
        dict(database=database, schema_pattern=pattern),
        "min_schemaid", include_system))


def tables(conn, pattern=None, schema_pattern=None, database=None,
           objtype_pattern=None, include_system=False):
    """The tables. OBJTYPE is 'TABLE', 'EXTERNAL TABLE' or 'TEMP TABLE'."""
    return _named(conn, "tables", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             table_pattern=pattern, objtype_pattern=objtype_pattern),
        "min_objid", include_system))


def views(conn, pattern=None, schema_pattern=None, database=None,
          include_system=False):
    """The views. include_system=True also lists the built-in views."""
    return _named(conn, "views", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             view_pattern=pattern), "min_objid", include_system))


def columns(conn, relation, schema, database=None):
    """The columns of one table, view or sequence, in column order. No
    such relation raises ObjectNotFoundError."""
    return _named(conn, "columns", database=database, schema=schema,
                 relation=relation)


def procedures(conn, pattern=None, schema_pattern=None, database=None):
    """The stored procedures, one row for each overload."""
    return _named(conn, "procedures", database=database,
                 schema_pattern=schema_pattern, procedure_pattern=pattern)


def synonyms(conn, pattern=None, schema_pattern=None, database=None):
    """The synonyms and the objects that they name."""
    return _named(conn, "synonyms", database=database,
                 schema_pattern=schema_pattern, synonym_pattern=pattern)


def sequences(conn, pattern=None, schema_pattern=None, database=None,
              include_system=False):
    """The sequences."""
    return _named(conn, "sequences", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             sequence_pattern=pattern), "min_objid", include_system))


def table_sizes(conn, pattern=None, schema_pattern=None, database=None,
                include_system=False):
    """The storage of each table and external table: ALLOCATED_BYTES,
    USED_BYTES and SKEW. They are NULL for a table with no data on disk:
    NULL means "no storage", never 0."""
    return _named(conn, "table_sizes", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             table_pattern=pattern), "min_objid", include_system))


def sessions(conn, user_pattern=None, database_pattern=None):
    """The sessions. A user without the ADMIN privilege sees only its own
    sessions: a short list is a valid answer, not an error."""
    return _named(conn, "sessions", user_pattern=user_pattern,
                 database_pattern=database_pattern)


def running_queries(conn):
    """The queries that run now. An empty list is a valid answer."""
    return _named(conn, "running_queries")


def query_history(conn, user_pattern=None, database_pattern=None):
    """The recent queries, newest first. NPS keeps only the recent ones.
    For a user without the ADMIN privilege, NPS gives the rows of other
    users with QH_USER, QH_DATABASE and QH_SQL NULL; a pattern skips
    them."""
    return _named(conn, "query_history", user_pattern=user_pattern,
                 database_pattern=database_pattern)


def users(conn, pattern=None):
    """The users. Without the ADMIN privilege: only the own user."""
    return _named(conn, "users", user_pattern=pattern)


def groups(conn, pattern=None):
    """The groups that the user may see."""
    return _named(conn, "groups", group_pattern=pattern)


def group_members(conn, group_pattern=None, user_pattern=None):
    """The (GROUPNAME, USERNAME) pairs of the groups."""
    return _named(conn, "group_members", group_pattern=group_pattern,
                 user_pattern=user_pattern)


def functions(conn, pattern=None, schema_pattern=None, database=None,
              include_system=False):
    """The user-defined functions, one row for each signature.
    include_system=True also lists the built-in functions."""
    return _named(conn, "functions", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             function_pattern=pattern), "min_objid", include_system))


def aggregates(conn, pattern=None, schema_pattern=None, database=None,
               include_system=False):
    """The user-defined aggregates, one row for each signature.
    include_system=True also lists the built-in aggregates."""
    return _named(conn, "aggregates", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             aggregate_pattern=pattern), "min_objid", include_system))


def objects(conn, pattern=None, schema_pattern=None, objtype_pattern=None,
            database=None, include_system=False):
    """A search across the object types of a database: tables, external
    tables, views, sequences, synonyms, procedures and more (OBJTYPE)."""
    return _named(conn, "objects", **_system(
        dict(database=database, schema_pattern=schema_pattern,
             object_pattern=pattern, objtype_pattern=objtype_pattern),
        "min_objid", include_system))


def plain_views(conn, pattern=None, schema_pattern=None, database=None):
    """The plain views only (OBJTYPE 'VIEW'): never a materialized, system
    or management view. The DDL export lists views with it."""
    return _named(conn, "plain_views", database=database,
                 schema_pattern=schema_pattern, view_pattern=pattern)


def external_table(conn, relation, schema, database=None):
    """The options of one external table: a list with one row (DATAOBJECT
    and each option of the USING clause). No such external table raises
    ObjectNotFoundError."""
    return _named(conn, "external_table", database=database, schema=schema,
                 relation=relation)


_KEY_QUERIES = ("primary_key", "unique_keys", "foreign_keys",
                "referencing_keys")


def keys(conn, relation, schema, database=None):
    """The keys of one table: a dict with the lists 'primary_key',
    'unique_keys', 'foreign_keys' (keys of this table that refer to other
    tables) and 'referencing_keys' (keys of other tables that refer to this
    table). Each list has one row for each key column.

    The table must exist: with no such table the call raises
    ObjectNotFoundError, so "no keys" never hides a wrong name."""
    doc, version = document(), server_version(conn)
    params = _fold_params(conn, dict(database=database, schema=schema,
                                     relation=relation))
    # The key queries give no row for a table with no key and for a table
    # that does not exist. The 'table' query tells the two cases apart.
    _fetch(conn, doc, "table", version, params)
    return {key: _fetch(conn, doc, key, version, params)
            for key in _KEY_QUERIES}


# ---------------------------------------------------------------- DDL

def _is_true(value):
    """'if': a BOOLEAN test. NULL is false."""
    if value is None:
        return False
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    return str(value).strip().lower() not in _FALSE_TEXTS


def _is_set(value):
    """'if_set': a value is there. DEFAULT 0 is set although 0 is not
    true."""
    return value is not None and str(value) != ""


def _passes(spec, get):
    if spec.get("if") and not _is_true(get(spec["if"])):
        return False
    if spec.get("if_set") and not _is_set(get(spec["if_set"])):
        return False
    return True


# The words that open and close a procedure body in NPS DDL. The server
# reads the body as raw text up to the closing word.
_BODY_OPEN, _BODY_CLOSE = "BEGIN_PROC", "END_PROC"


def _check_body(name, text):
    """A procedure body ({field} right after BEGIN_PROC in a template).

    The body is raw catalog text, and the owner of the procedure wrote it.
    The closing word inside the body would end the body early, and the
    rest of the body would run as SQL of the person who runs the DDL. So
    the word is refused in any letter case and in any place, also inside a
    literal or a comment: the server does not lex the body."""
    if "\x00" in text:
        raise CatalogError("the DDL field %r holds a NUL character" % (name,))
    if _BODY_CLOSE.lower() in text.lower():
        raise CatalogError(
            "the DDL field %r holds the word %s, which would close the "
            "procedure body early: the driver does not render this DDL"
            % (name, _BODY_CLOSE))
    return text


def _check_fragment(name, text, final):
    """A raw SQL fragment of the catalog ({field} with no ':ident' and no
    ':literal'): a column default, a view definition, a type text.

    Another user can own the object, so the text is not trusted. It must
    stay ONE piece of ONE statement: the SQL lexer of the driver must find
    no ';' outside a literal, a quoted name or a comment, no literal, name
    or block comment that does not end, and no '--' comment that runs to
    the end of the text (it would take the rest of the DDL line with it).
    `final` is true for a fragment that ends its statement (a view
    definition): the catalog text may end with one ';'."""
    if "\x00" in text:
        raise CatalogError("the DDL field %r holds a NUL character" % (name,))
    # The mark is a code character after the text. When it is not the last
    # code position, a comment or a literal swallowed it.
    probe = text + " \x01"
    try:
        code = core._code_positions(probe)
    except core.ProgrammingError as exc:
        raise CatalogError("the DDL field %r is not complete SQL text (%s): "
                           "the driver does not render this DDL"
                           % (name, exc)) from None
    if not code or code[-1] != len(probe) - 1:
        raise CatalogError("the DDL field %r ends inside a '--' comment: "
                           "the driver does not render this DDL" % (name,))
    code = code[:-1]
    if final and code and probe[code[-1]] == ";":
        code = code[:-1]
    if any(probe[i] == ";" for i in code):
        raise CatalogError(
            "the DDL field %r holds a ';' outside a literal: it would start "
            "a second statement, so the driver does not render this DDL"
            % (name,))
    return text


def _format(template, lookup, composed=(), ends_statement=False):
    """Fill the placeholders of a DDL template. A name in `composed` is
    text that this module built from checked pieces (a part, a list).
    `ends_statement` is true only for the template of a clause whose text
    is the end of its statement: a raw fragment at the end of such a
    template may end with one ';' (a view definition does)."""
    def sub(m):
        name = m.group(1)
        value = lookup(name)
        if value is None and m.group(2) is not None:
            # A NULL must never become a quoted name or an empty literal in
            # DDL. A rule that can meet a NULL uses if_set and leaves the
            # clause out.
            raise CatalogError("DDL field %r is NULL and cannot be %s" % (
                name, "an identifier" if m.group(2) == "ident"
                else "a literal"))
        if m.group(2) == "ident":
            return quote_identifier(value)
        if m.group(2) == "literal":
            return _quote_literal(value)
        text = "" if value is None else str(value)
        if name in composed:
            return text
        if template[:m.start()].rstrip().upper().endswith(_BODY_OPEN):
            return _check_body(name, text)
        return _check_fragment(name, text,
                               final=ends_statement
                               and not template[m.end():].strip())
    return _DDL_PLACEHOLDER_RE.sub(sub, template)


def _lookup(clause, row, obj_row, params, extra):
    parts = clause.get("parts") or {}
    composed = set(extra) | set(parts)

    def get(name):
        if name in extra:
            return extra[name]
        if name in parts:
            part = parts[name]
            return _format(part["then"] if _passes(part, get)
                           else part.get("else", ""), get, composed)
        for source in (row, obj_row, params):
            if source is not None and name in source:
                return source[name]
        raise CatalogError("DDL field %r is not in the row, the object row "
                           "or the parameters" % (name,))
    get.composed = composed
    return get


def _render(doc, kind, version, params, fetch):
    """The DDL statements of one object, from the rows that fetch(key,
    params) gives. The same algorithm as packaging/catalog_queries.py."""
    obj = _ddl_object(doc, kind, version)
    terminator = doc["ddl"]["statement_terminator"]
    rows = {}
    for source, key in obj["sources"].items():
        names = {p["name"] for p in _query_row(doc, key, version)["params"]}
        rows[source] = fetch(key, {k: v for k, v in params.items()
                                   if k in names})
    found = rows[obj["object_source"]]
    if len(found) != 1:
        # Two object rows must not give the DDL of one of them.
        raise CatalogError("%s %s: %d object rows, not 1"
                           % (kind, _describe(params), len(found)))
    obj_row = found[0]
    for guard in obj.get("guards") or []:
        value = obj_row.get(guard["field"])
        if ("in" in guard and value not in guard["in"]) \
                or (guard.get("set") and not _is_set(value)):
            raise CatalogError("%s %s: %s is %r: %s" % (
                kind, _describe(params), guard["field"], value,
                guard["reason"]))
    statements, current = [], None
    for cname in obj["clause_order"]:
        clause = obj["clauses"][cname]
        source_rows = rows[clause["source"]] if clause.get("source") \
            else [obj_row]
        source_rows = [r for r in source_rows if _passes(clause, r.get)]
        items = []
        # Only the text of a clause that starts a statement, with nothing
        # put after it, can be the end of that statement.
        ends = bool(clause.get("new_statement")) \
            and not clause.get("suffix") and not clause.get("separator")
        group_by = clause.get("group_by")
        if group_by:
            groups = {}
            for r in source_rows:
                groups.setdefault("*" if group_by == "*" else r.get(group_by),
                                  []).append(r)
            for group in groups.values():
                extra = {list_name: ", ".join(quote_identifier(r[field])
                                              for r in group)
                         for list_name, field
                         in (clause.get("lists") or {}).items()}
                get = _lookup(clause, group[0], obj_row, params, extra)
                items.append(_format(clause["template"], get, get.composed,
                                     ends))
        else:
            for r in source_rows:
                get = _lookup(clause, r, obj_row, params, {})
                items.append(_format(clause["template"], get, get.composed,
                                     ends))
        if items:
            if clause.get("source") and clause.get("new_statement"):
                statements.extend(clause.get("prefix", "") + text
                                  + clause.get("suffix", "") for text in items)
                current = None
                continue
            text = clause.get("prefix", "") \
                + clause.get("separator", "").join(items) \
                + clause.get("suffix", "")
        elif clause.get("source") and "if_empty" in clause:
            text = clause["if_empty"]
        else:
            continue
        if clause.get("new_statement") or current is None:
            statements.append(text)
            current = len(statements) - 1
        else:
            if statements[current].rstrip().endswith(terminator):
                # A fragment with a final ';' ended the statement (a view
                # definition). Text after it would be a second statement.
                raise CatalogError(
                    "%s %s: the clause %r adds text after the end of a "
                    "statement" % (kind, _describe(params), cname))
            statements[current] += text
    return [s if s.rstrip().endswith(terminator)
            else s.rstrip("\n") + terminator for s in statements]


def _ddl_params(obj, kind, name, schema, database, more):
    """The parameters of a DDL object row from the call arguments. The
    object name is the first parameter of the row that is not 'database'
    or 'schema'; every other parameter is a keyword (for a procedure:
    arguments='(INTEGER, CHARACTER VARYING(20))')."""
    defs = [p["name"] for p in obj["params"]]
    own = [n for n in defs if n not in ("database", "schema")]
    if not own:
        raise CatalogError("the DDL object %r has no name parameter" % kind)
    params = {own[0]: name}
    if "schema" in defs:
        params["schema"] = schema
    if "database" in defs:
        params["database"] = database
    for key, value in more.items():
        if key not in own[1:]:
            raise CatalogError("ddl(%r) has no parameter %r (it has: %s)"
                               % (kind, key, ", ".join(own[1:]) or "none"))
        params[key] = value
    return params


def ddl_statements(conn, kind, name, schema, database=None, **more):
    """The DDL of one object as a list of statements, in the order in
    which they must run. Each statement ends with ';'.

    kind is 'table', 'external_table', 'view', 'procedure', 'synonym' or
    'sequence' (see DDL_KINDS). name, schema and database are names as an
    SQL statement reads them: a plain name folds to the identifier_case of
    the server (admin finds ADMIN) and a name in double quotes keeps its
    case ('"MixedCase"'; "" is one quote). A procedure also needs arguments=, the ARGUMENTS text of
    procedures(), for example '(INTEGER)'. A sequence needs database=.

    The object is not found: ObjectNotFoundError. The rules of the file
    refuse the object (a TEMP TABLE, or a fixed-length external table, for
    example): CatalogError with the reason. The call never returns empty
    or partial DDL."""
    doc, version = document(), server_version(conn)
    if not isinstance(kind, str):
        raise CatalogError("kind must be text, one of: %s"
                           % ", ".join(DDL_KINDS))
    obj = _ddl_object(doc, kind.lower(), version)
    params = _ddl_params(obj, kind.lower(), name, schema, database, more)
    params = _fold_params(conn, params)

    def fetch(key, query_params):
        return _fetch(conn, doc, key, version, query_params)

    statements = _render(doc, kind.lower(), version, params, fetch)
    if not statements:
        raise CatalogError("%s %s: the rules gave no DDL"
                           % (kind, _describe(params)))
    return statements


def ddl(conn, kind, name, schema, database=None, **more):
    """The DDL of one object as one text: the statements of
    ddl_statements(), each on a new line. To run the DDL, send each
    statement of ddl_statements() on its own: the body of a procedure
    holds ';' characters."""
    return "\n".join(ddl_statements(conn, kind, name, schema,
                                    database=database, **more))


# ---------------------------------------------------------------- DDL export

def _export_rows(doc, version, kinds):
    """The rows of ddl.export.order for the server version, in rule_order.
    A kind in `kinds` with no row is an error: the export must not leave a
    kind out in silence."""
    export = doc["ddl"].get("export")
    if not isinstance(export, dict) or not isinstance(export.get("order"),
                                                      list):
        raise CatalogError("the catalog file has no ddl.export order")
    rows = [r for r in sorted(export["order"], key=lambda r: r["rule_order"])
            if r["is_active"] and _in_range(r, version)]
    if kinds is None:
        return rows
    if isinstance(kinds, str) or not all(isinstance(k, str) for k in kinds):
        raise CatalogError("objects must be a list of DDL kinds, for "
                           "example ['table', 'view']")
    kinds = [k.lower() for k in kinds]
    if not kinds:
        # An empty filter exports nothing: that is a caller error, not an
        # empty schema.
        raise CatalogError("objects is empty: give at least one DDL kind, "
                           "or None for every kind")
    missing = sorted(set(kinds) - {r["object"] for r in rows})
    if missing:
        raise CatalogError("the DDL export has no active row for %s on NPS "
                           "%s" % (", ".join(missing),
                                   ".".join(map(str, version))))
    return [r for r in rows if r["object"] in kinds]


def _list_params(doc, version, row, args):
    """The parameters of the list query of an export row or of the
    schema_check of ddl.export."""
    kinds_of = {p["name"]: p["kind"]
                for p in _query_row(doc, row["list_query"], version)["params"]}
    params = dict(row.get("list_values") or {})
    for pname, arg in (row.get("list_args") or {}).items():
        value = args[arg]
        if value is None:
            continue
        # The schema goes to a LIKE parameter: escape it, so that the schema
        # MY_S does not also list the objects of MYXS.
        params[pname] = escape_like(value) \
            if kinds_of[pname] == "like" else value
    return params


def _export(doc, version, schema, database, kinds, fetch):
    """The export algorithm of ddl.export, on the rows that fetch(key,
    params) gives. The same algorithm as packaging/catalog_queries.py."""
    if not isinstance(schema, str) or not schema:
        raise CatalogError("the DDL export needs a schema name")
    args = {"schema": schema, "database": database}
    rows = _export_rows(doc, version, kinds)
    check = doc["ddl"]["export"].get("schema_check")
    if not isinstance(check, dict):
        raise CatalogError("the catalog file has no ddl.export schema_check")
    found = fetch(check["list_query"],
                  _list_params(doc, version, check, args))
    # The list query matches with LIKE; the check needs the exact name, so
    # an empty export never stands for a schema that is not there.
    if not any(r[check["match_field"]] == schema for r in found):
        raise ObjectNotFoundError(
            "the DDL export found no schema %r%s: no such schema (NPS keeps "
            "names in upper case unless they were quoted)"
            % (schema, "" if database is None
               else " in database %r" % (database,)))
    statements = []
    for row in rows:
        listed = fetch(row["list_query"],
                       _list_params(doc, version, row, args))
        if row.get("sort_field"):
            # sorted() is stable: equal values keep the order of the list.
            listed = sorted(listed, key=lambda r: r[row["sort_field"]])
        for item in listed:
            ddl_params = {p: item[f] for p, f in row["ddl_params"].items()}
            try:
                statements.extend(_render(doc, row["object"], version,
                                          ddl_params, fetch))
            except CatalogError as exc:
                # A refused or vanished object stops the export and names
                # the object: a skip would give a schema with a hole.
                raise type(exc)("DDL export of %s %s: %s" % (
                    row["object"], _describe(ddl_params), exc)) from None
    return statements


def export_ddl(conn, schema, database=None, objects=None):
    """The DDL of the objects of one schema, as a list of statements in
    the order in which they must run (the 'ddl.export' order of the file).

    The export holds six kinds: sequence, table, external_table, view,
    procedure and synonym, in that order. It does not export functions,
    aggregates, libraries or materialized views, and a schema that holds
    them is not an error.

    schema and database are names as an SQL statement reads them: a plain
    name folds to the identifier_case of the server (admin finds ADMIN) and
    a name in double quotes keeps its case ('"MixedCase"'; "" is one
    quote). A schema that does not exist raises ObjectNotFoundError. database None is the current database. objects
    limits the kinds, for example ['table', 'view'] (case does not
    matter); a plain string, an empty list or an unknown kind raises
    CatalogError. A rule that refuses a listed object, or a listed object
    that is gone, raises an error that names the object: the call never
    returns a partial export. An existing schema with no object of the six
    kinds gives an empty list."""
    doc, version = document(), server_version(conn)
    if not isinstance(schema, str) or not schema:
        raise CatalogError("the DDL export needs a schema name")
    folded = _fold_params(conn, dict(schema=schema, database=database))
    schema, database = folded["schema"], folded["database"]

    def fetch(key, query_params):
        return _fetch(conn, doc, key, version, query_params)

    return _export(doc, version, schema, database, objects, fetch)
