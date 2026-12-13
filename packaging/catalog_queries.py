#!/usr/bin/env python3
"""Reference reader and validator of smartwire-drivers/catalog-queries.json (#943).

The file holds every catalog query and every DDL rule as data. Each driver
ships a byte-equal copy and reads it with its own reader; this module is the
reference that the gate tests and the live run use. A query or DDL change is
a change of the file, not of this code.

    python3 packaging/catalog_queries.py            validate the master and every copy
    python3 packaging/catalog_queries.py --file F   validate one file

Exit codes: 0 = valid and every copy equal; 1 = a check failed.
"""
import argparse
import json
import os
import re
import subprocess
import sys

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir))
MASTER_REL = "smartwire-drivers/catalog-queries.json"
MASTER = os.path.join(REPO_ROOT, MASTER_REL)
FILE_NAME = "catalog-queries.json"

PARAM_KINDS = {"value", "like", "int", "identifier"}
STATUSES = {"enabled", "disabled", "needs-live-proof"}
KEY_RE = re.compile(r"^[a-z][a-z0-9_]*$")
VERSION_RE = re.compile(r"^\d+(\.\d+)*$")
IDENT_RE = re.compile(r"\{IDENT:([a-z_][a-z0-9_]*)\}")
# {FROM}, {FROM:_v_view} and {IDENT:name}, found in ONE pass: a value put in by
# one placeholder is never scanned again, so a database named "{IDENT:schema}"
# stays inside its quotes.
SQL_PLACEHOLDER_RE = re.compile(r"\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}")
EMPTY_MEANS = {"not_found", "empty"}
PLACEHOLDER_RE = re.compile(r"\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}")
CLAUSE_FIELDS = {"source", "if", "if_set", "group_by", "lists", "new_statement", "prefix", "template",
                 "separator", "suffix", "if_empty", "parts"}
FALSE_TEXTS = {"", "f", "false", "0", "no"}


class CatalogError(Exception):
    """The file is not valid, a row is missing or a parameter is wrong."""


# ---------------------------------------------------------------- loading

def load(path=MASTER):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def parse_version(text):
    """'Release 7.2.1.11-P2 [Build 7]' or '11.2.1.10' -> (11, 2, 1, 10)."""
    m = re.search(r"(\d+(?:\.\d+)*)", str(text).split("Release", 1)[-1])
    if not m:
        raise CatalogError("no NPS version in %r" % (text,))
    return tuple(int(x) for x in m.group(1).split("."))


def _in_range(row, version):
    # A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.
    lo, hi = row.get("min_nps"), row.get("max_nps")
    if lo is not None:
        b = parse_version(lo)
        if version[:len(b)] < b:
            return False
    if hi is not None:
        b = parse_version(hi)
        if version[:len(b)] > b:
            return False
    return True


def _pick(rows, version, what):
    if isinstance(version, str):
        version = parse_version(version)
    for row in sorted(rows, key=lambda r: r["rule_order"]):
        if row["is_active"] and _in_range(row, version):
            return row
    raise CatalogError("no active row for %s on NPS %s" % (what, ".".join(map(str, version))))


def query(doc, key, version):
    """The first active query row for the key whose version range holds the version."""
    return _pick([r for r in doc["queries"] if r["key"] == key], version, "query %r" % key)


def ddl_object(doc, name, version):
    return _pick([o for o in doc["ddl"]["objects"] if o["object"] == name], version, "DDL object %r" % name)


# ---------------------------------------------------------------- SQL building

def quote_ident(name):
    return '"' + str(name).replace('"', '""') + '"'


def quote_literal(text):
    return "'" + str(text).replace("'", "''") + "'"


def _named_params(sql):
    """Yield (start, end, name) for each :name outside literals, quoted names and :: casts."""
    i, n = 0, len(sql)
    while i < n:
        ch = sql[i]
        if ch in ("'", '"'):
            j = i + 1
            while j < n:
                if sql[j] == ch:
                    if j + 1 < n and sql[j + 1] == ch:   # '' or "" inside the text
                        j += 2
                        continue
                    break
                j += 1
            i = j + 1
            continue
        if ch == ":":
            if i + 1 < n and sql[i + 1] == ":":          # a cast such as '0'::NUMERIC
                i += 2
                continue
            m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", sql[i + 1:])
            if m:
                yield i, i + 1 + m.end(), m.group(0)
                i += 1 + m.end()
                continue
        i += 1


def build(row, params=None, placeholder="?"):
    """Return (sql, values): the row SQL with {FROM} and {IDENT:x} filled and
    each :name replaced by the placeholder, with the values in order.

    A missing required parameter is an error, never a silent NULL."""
    params = dict(params or {})
    defs = {p["name"]: p for p in row["params"]}
    unknown = sorted(set(params) - set(defs))
    if unknown:
        raise CatalogError("query %r has no parameter %s" % (row["key"], ", ".join(unknown)))
    values = {}
    for name, p in defs.items():
        # None means "not given": JDBC and SQLAlchemy pass None for "any schema".
        # A NULL bind would give "schema LIKE NULL", zero rows, read as "no tables".
        v = params.get(name)
        if v is None:
            v = p.get("default")
        if v is None and p.get("required"):
            raise CatalogError("query %r needs the parameter %r" % (row["key"], name))
        if p["kind"] == "identifier" and v is not None and str(v) == "":
            # An empty database name must not silently mean "the current database".
            raise CatalogError("query %r: the identifier %r is empty" % (row["key"], name))
        if v is not None and p["kind"] == "int":
            v = int(v)
        values[name] = v

    def fill(m):
        if m.group(2) is None:                      # {FROM} or {FROM:_v_view}
            db = values.get("database")
            return (quote_ident(db) + ".." if db is not None else "") + (m.group(1) or row["view"])
        v = values.get(m.group(2))
        if v is None:
            raise CatalogError("query %r needs the identifier %r" % (row["key"], m.group(2)))
        return quote_ident(v)
    sql = SQL_PLACEHOLDER_RE.sub(fill, row["sql"])
    out, ordered, last = [], [], 0
    for start, end, name in _named_params(sql):
        if name not in defs:
            raise CatalogError("query %r uses :%s, which is not in its params" % (row["key"], name))
        out.append(sql[last:start])
        out.append(placeholder)
        ordered.append(values[name])
        last = end
    out.append(sql[last:])
    return "".join(out), ordered


# ---------------------------------------------------------------- DDL rendering

def is_true(v):
    if v is None:
        return False
    if isinstance(v, bool):
        return v
    if isinstance(v, (int, float)):
        return v != 0
    return str(v).strip().lower() not in FALSE_TEXTS


def is_set(v):
    """'if_set': a value is there. DEFAULT 0 is set although '0' is not true."""
    return v is not None and str(v) != ""


def _passes(spec, get):
    """The test of a clause or a part: 'if' is a BOOLEAN test, 'if_set' a presence test."""
    if spec.get("if") and not is_true(get(spec["if"])):
        return False
    if spec.get("if_set") and not is_set(get(spec["if_set"])):
        return False
    return True


def _fmt(template, lookup):
    def sub(m):
        v = lookup(m.group(1))
        if v is None and m.group(2) is not None:
            # A NULL must never become the text 'None' (or an empty text) in DDL: a rule that can meet a NULL
            # uses if_set, so the clause is left out.
            raise CatalogError("DDL field %r is NULL and cannot be %s" % (
                m.group(1), "an identifier" if m.group(2) == "ident" else "a literal"))
        if m.group(2) == "ident":
            return quote_ident(v)
        if m.group(2) == "literal":
            return quote_literal(v)
        return "" if v is None else str(v)
    return PLACEHOLDER_RE.sub(sub, template)


def _lookup(clause, row, obj_row, params, extra):
    parts = clause.get("parts") or {}

    def get(name):
        if name in extra:
            return extra[name]
        if name in parts:
            p = parts[name]
            return _fmt(p["then"] if _passes(p, get) else p.get("else", ""), get)
        for src in (row, obj_row, params):
            if src is not None and name in src:
                return src[name]
        raise CatalogError("DDL field %r is not in the row, the object row or the parameters" % name)
    return get


def check_rows(row, rows):
    """Apply the empty_means of the query: no row where it is 'not_found' is an error."""
    if not rows and row.get("empty_means") == "not_found":
        raise CatalogError("query %r found no row: no such object" % row["key"])
    return rows


def render_ddl(doc, name, version, params, fetch):
    """Render the DDL statements of one object.

    fetch(key, params) runs a catalog query and returns its rows as dicts with
    lower-case keys. Returns a list of statements, each with its terminator."""
    obj = ddl_object(doc, name, version)
    term = doc["ddl"]["statement_terminator"]
    rows = {}
    for src, key in obj["sources"].items():
        row = query(doc, key, version)
        names = {p["name"] for p in row["params"]}
        try:
            rows[src] = check_rows(row, fetch(key, {k: v for k, v in params.items() if k in names}))
        except CatalogError as exc:
            raise CatalogError("no %s %r: %s" % (name, params, exc))
    found = rows[obj["object_source"]]
    if len(found) != 1:
        # Two object rows (for example from an _xdb view) must not give the DDL of one of them.
        raise CatalogError("%s %r: %d object rows, not 1" % (name, params, len(found)))
    obj_row = found[0]
    for g in obj.get("guards") or []:
        v = obj_row.get(g["field"])
        if ("in" in g and v not in g["in"]) or (g.get("set") and not is_set(v)):
            raise CatalogError("%s %r: %s is %r: %s" % (name, params, g["field"], v, g["reason"]))
    statements, current = [], None
    for cname in obj["clause_order"]:
        clause = obj["clauses"][cname]
        src_rows = [r for r in (rows[clause["source"]] if clause.get("source") else [obj_row])
                    if _passes(clause, r.get)]
        items = []
        gb = clause.get("group_by")
        if gb:
            groups = {}
            for r in src_rows:
                groups.setdefault("*" if gb == "*" else r.get(gb), []).append(r)
            for grp in groups.values():
                extra = {ln: ", ".join(quote_ident(r[f]) for r in grp)
                         for ln, f in (clause.get("lists") or {}).items()}
                items.append(_fmt(clause["template"], _lookup(clause, grp[0], obj_row, params, extra)))
        else:
            for r in src_rows:
                items.append(_fmt(clause["template"], _lookup(clause, r, obj_row, params, {})))
        if items:
            if clause.get("source") and clause.get("new_statement"):
                statements.extend(clause.get("prefix", "") + t + clause.get("suffix", "") for t in items)
                current = None
                continue
            text = clause.get("prefix", "") + clause.get("separator", "").join(items) + clause.get("suffix", "")
        elif clause.get("source") and "if_empty" in clause:
            text = clause["if_empty"]
        else:
            continue
        if clause.get("new_statement") or current is None:
            statements.append(text)
            current = len(statements) - 1
        else:
            statements[current] += text
    return [s if s.rstrip().endswith(term) else s.rstrip("\n") + term for s in statements]


# ---------------------------------------------------------------- identifier_folds

def _fold_each(fold):
    """A fold that works on one character at a time. NPS folds each character on its own and keeps a
    character that has no single-character form: it stores icx_straße as ICX_STRAßE, while Python's
    str.upper() gives ICX_STRASSE (the same for the lower case of a dotted capital I)."""
    def apply(text):
        return "".join(c if len(fold(c)) != 1 else fold(c) for c in text)
    return apply


FOLDS = {"upper": _fold_each(str.upper), "lower": _fold_each(str.lower)}


def fold_row(doc, identifier_case):
    """The first active row of identifier_folds.rows in rule_order for the identifier_case of the
    server. None, an unknown value or no active row is an error, never a guess."""
    rows = [r for r in doc["identifier_folds"]["rows"] if r["is_active"] and r["identifier_case"] == identifier_case]
    if not isinstance(identifier_case, str) or not rows:
        raise CatalogError("no active identifier_folds row for identifier_case %r" % (identifier_case,))
    row = sorted(rows, key=lambda r: r["rule_order"])[0]
    if row["fold"] not in FOLDS:
        raise CatalogError("identifier_folds row %r has the unknown fold %r" % (identifier_case, row["fold"]))
    return row


def fold_name(doc, identifier_case, text):
    """A plain name folds with the row of identifier_case. A name in double quotes keeps its case: the
    quotes go and a doubled quote is one quote. A name that starts with '"' must end with one and hold
    no lone double quote inside (a doubled "" is one quote, an apostrophe is a normal character)."""
    if not isinstance(text, str):
        raise CatalogError("a name must be text, not %s" % type(text).__name__)
    if text.startswith('"'):
        # A quoted name keeps its case: it needs no identifier_case.
        body = text[1:-1] if len(text) >= 2 and text.endswith('"') else None
        if body is None or body.replace('""', "").count('"'):
            raise CatalogError("the quoted name %r is not complete: a quote inside must be doubled" % text)
        return body.replace('""', '"')
    return FOLDS[fold_row(doc, identifier_case)["fold"]](text)


def fold_params(doc, identifier_case, params):
    """The parameters of a named catalog function with each name and each LIKE pattern read by fold_name.
    Any other parameter, and a value that is None, stays as it is."""
    spec = doc["identifier_folds"]
    names = set(spec["name_params"]) | set(spec["pattern_params"])
    return {k: (fold_name(doc, identifier_case, v) if k in names and v is not None else v)
            for k, v in params.items()}


# ---------------------------------------------------------------- DDL export (ddl.export)

EXPORT_ARGS = {"schema", "database"}


def escape_like(doc, name):
    """A LIKE pattern that matches `name` and nothing else (parameter_contract.like_escape)."""
    esc = doc["parameter_contract"]["like_escape"]
    return "".join(esc + ch if ch in ("_", "%", esc) else ch for ch in str(name))


def export_rows(doc, version, objects=None):
    """The rows of ddl.export.order that apply on the server version, in rule_order.

    objects limits the object kinds, folded to lower case. A plain string, a
    value that is not text and an empty list are caller errors; a kind with no
    row is an error, never an export that leaves the kind out in silence."""
    if isinstance(version, str):
        version = parse_version(version)
    rows = [r for r in sorted(doc["ddl"]["export"]["order"], key=lambda r: r["rule_order"])
            if r["is_active"] and _in_range(r, version)]
    if objects is None:
        return rows
    # A string is iterable: "view" would ask for the kinds v, i, e and w.
    if isinstance(objects, str) or not all(isinstance(k, str) for k in objects):
        raise CatalogError("objects must be a list of DDL kinds, for example ['table', 'view']")
    wanted = [k.lower() for k in objects]
    if not wanted:
        # An empty filter exports nothing: that is a caller error, not an empty schema.
        raise CatalogError("objects is empty: give at least one DDL kind, or None for every kind")
    missing = sorted(set(wanted) - {r["object"] for r in rows})
    if missing:
        raise CatalogError("the DDL export has no active row for %s on NPS %s"
                           % (", ".join(missing), ".".join(map(str, version))))
    return [r for r in rows if r["object"] in wanted]


def _list_params(doc, version, row, args):
    """The parameters of the list query of an export row (or of schema_check)."""
    lq = query(doc, row["list_query"], version)
    kinds = {p["name"]: p["kind"] for p in lq["params"]}
    params = dict(row.get("list_values") or {})
    for pname, arg in (row.get("list_args") or {}).items():
        v = args[arg]
        if v is None:
            continue
        # The schema goes to a LIKE parameter: escape it, so MY_S does not also match MYXS.
        params[pname] = escape_like(doc, v) if kinds[pname] == "like" else v
    return params


def export_ddl(doc, version, schema, fetch, database=None, objects=None, identifier_case=None):
    """The DDL of the objects of one schema, as statements in the order of ddl.export.

    The export holds six kinds: sequence, table, external_table, view,
    procedure and synonym. It does not export functions, aggregates,
    libraries or materialized views, and a schema that holds them is not an
    error. fetch(key, params) runs a catalog query (as for render_ddl). A
    schema that does not exist (or a name in the wrong case) is an error. A
    guard that refuses a listed object, or a listed object that is not found,
    is an error that names the object: the export never skips one. With identifier_case (the value that
    the server gives), a plain schema or database name folds first (identifier_folds); None takes both
    names as NPS stores them."""
    if not isinstance(schema, str) or not schema:
        raise CatalogError("the DDL export needs a schema")
    if identifier_case is not None:
        schema = fold_name(doc, identifier_case, schema)
        database = None if database is None else fold_name(doc, identifier_case, database)
    args = {"schema": schema, "database": database}
    rows = export_rows(doc, version, objects)
    check = doc["ddl"]["export"]["schema_check"]
    found = fetch(check["list_query"], _list_params(doc, version, check, args))
    # The list query matches with LIKE; the check needs the exact name, so an
    # empty list never stands for a schema that is not there.
    if not any(r[check["match_field"]] == schema for r in found):
        raise CatalogError("the DDL export found no schema %r%s: no such schema (NPS keeps names in upper "
                           "case unless they were quoted)" % (schema, "" if database is None else
                                                              " in database %r" % database))
    statements = []
    for row in rows:
        params = _list_params(doc, version, row, args)
        listed = fetch(row["list_query"], params)
        if row.get("sort_field"):
            listed = sorted(listed, key=lambda r: r[row["sort_field"]])  # a stable sort keeps the list order
        for item in listed:
            ddl_params = {p: item[f] for p, f in row["ddl_params"].items()}
            try:
                statements.extend(render_ddl(doc, row["object"], version, ddl_params, fetch))
            except CatalogError as exc:
                raise CatalogError("DDL export of %s %s: %s" % (row["object"], ddl_params, exc))
    return statements


# ---------------------------------------------------------------- validation

def _check_version_field(where, row, field, errors):
    v = row.get(field)
    if v is not None and not (isinstance(v, str) and VERSION_RE.match(v)):
        errors.append("%s: %s must be null or a version such as '7.2'" % (where, field))


def _check_common(where, row, errors):
    if not isinstance(row.get("rule_order"), int) or isinstance(row.get("rule_order"), bool):
        errors.append("%s: rule_order must be an integer" % where)
    if not isinstance(row.get("is_active"), bool):
        errors.append("%s: is_active must be true or false" % where)
    if row.get("status") not in STATUSES:
        errors.append("%s: status must be one of %s" % (where, sorted(STATUSES)))
    if row.get("is_active") is False and not row.get("reason_excluded"):
        errors.append("%s: an inactive row needs reason_excluded" % where)
    if row.get("is_active") and row.get("status") != "enabled":
        errors.append("%s: an active row must have status 'enabled'" % where)
    for f in ("source", "first_seen"):
        if not row.get(f):
            errors.append("%s: %s is required (provenance)" % (where, f))
    _check_version_field(where, row, "min_nps", errors)
    _check_version_field(where, row, "max_nps", errors)


def _check_params(where, params, errors):
    if not isinstance(params, list):
        errors.append("%s: params must be a list" % where)
        return {}
    defs = {}
    for p in params:
        if not isinstance(p, dict) or not p.get("name") or p.get("kind") not in PARAM_KINDS:
            errors.append("%s: each param needs a name and a kind in %s" % (where, sorted(PARAM_KINDS)))
            continue
        if p["name"] in defs:
            errors.append("%s: param %r is listed twice" % (where, p["name"]))
        defs[p["name"]] = p
    return defs


def _validate_folds(doc, errors):
    """The section identifier_folds: the query that reads the case, the names that fold, one row for each case."""
    sec = doc.get("identifier_folds")
    if not isinstance(sec, dict):
        errors.append("identifier_folds is required")
        return
    keys = {q.get("key") for q in doc["queries"] if isinstance(q, dict)}
    if sec.get("query") not in keys:
        errors.append("identifier_folds.query must name a query")
    for field in ("name_params", "pattern_params"):
        names = sec.get(field)
        if not isinstance(names, list) or not names or not all(isinstance(n, str) for n in names):
            errors.append("identifier_folds.%s must be a non-empty list of parameter names" % field)
    rows = sec.get("rows")
    if not isinstance(rows, list) or not rows:
        errors.append("identifier_folds.rows must be a non-empty list")
        return
    seen = set()
    for i, row in enumerate(rows):
        where = "identifier_folds.rows[%d]" % i
        if not isinstance(row, dict):
            errors.append("%s must be an object" % where)
            continue
        if not isinstance(row.get("rule_order"), int) or not isinstance(row.get("is_active"), bool):
            errors.append("%s needs rule_order and is_active" % where)
        if not isinstance(row.get("identifier_case"), str) or not row["identifier_case"]:
            errors.append("%s needs an identifier_case" % where)
        if row.get("fold") not in FOLDS:
            errors.append("%s: fold must be one of %s" % (where, sorted(FOLDS)))
        if (row.get("identifier_case"), row.get("rule_order")) in seen:
            errors.append("%s: identifier_case and rule_order are not unique" % where)
        seen.add((row.get("identifier_case"), row.get("rule_order")))
        for field in ("source", "first_seen"):
            if not row.get(field):
                errors.append("%s needs %s" % (where, field))


def validate(doc):
    """Return a list of errors; an empty list means the file is valid."""
    errors = []
    if not isinstance(doc, dict):
        return ["the file must hold a JSON object"]
    if not isinstance(doc.get("_about"), str) or not doc["_about"].strip():
        errors.append("_about is required")
    if not isinstance(doc.get("version"), int):
        errors.append("version must be an integer")
    pc = doc.get("parameter_contract")
    if not isinstance(pc, dict) or pc.get("identifier_case") != "stored" or not pc.get("like_escape") \
            or set(pc.get("empty_means") or []) != EMPTY_MEANS:
        errors.append("parameter_contract needs identifier_case 'stored', like_escape and empty_means")
    queries = doc.get("queries")
    if not isinstance(queries, list) or not queries:
        return errors + ["queries must be a non-empty list"]
    _validate_folds(doc, errors)
    seen, keys = set(), set()
    for i, row in enumerate(queries):
        key = row.get("key") if isinstance(row, dict) else None
        where = "queries[%d] %s" % (i, key)
        if not isinstance(key, str) or not KEY_RE.match(key):
            errors.append("%s: key must be lower case letters, digits and '_'" % where)
            continue
        keys.add(key)
        _check_common(where, row, errors)
        if (key, row.get("rule_order")) in seen:
            errors.append("%s: key and rule_order are not unique" % where)
        seen.add((key, row.get("rule_order")))
        defs = _check_params(where, row.get("params"), errors)
        sql = row.get("sql")
        if not isinstance(sql, str) or not sql.strip():
            errors.append("%s: sql is required" % where)
            continue
        if ("{FROM}" in sql) != bool(row.get("view")):
            errors.append("%s: a row has a view exactly when its sql has {FROM}" % where)
        if row.get("empty_means") not in EMPTY_MEANS:
            errors.append("%s: empty_means must be one of %s" % (where, sorted(EMPTY_MEANS)))
        if row.get("xdb_view") and any(p["kind"] == "value" for p in defs.values()):
            errors.append("%s: an exact lookup ('value' param) must not have an xdb_view" % where)
        if "{FROM:" in sql and not re.search(r"\{FROM:_v_[a-z0-9_]+\}", sql):
            errors.append("%s: {FROM:...} must name a _v_ view" % where)
        if "{FROM}" in sql and "database" in defs and defs["database"]["kind"] != "identifier":
            errors.append("%s: the database param of {FROM} must be an identifier" % where)
        for name in IDENT_RE.findall(sql):
            if defs.get(name, {}).get("kind") != "identifier":
                errors.append("%s: {IDENT:%s} needs an identifier param" % (where, name))
        used = {n for _, _, n in _named_params(SQL_PLACEHOLDER_RE.sub("x", sql))}
        for name in sorted(used - set(defs)):
            errors.append("%s: sql uses :%s, which is not in params" % (where, name))
        for name, p in defs.items():
            if p["kind"] != "identifier" and name not in used:
                errors.append("%s: param %r is not used in the sql" % (where, name))
        cols = row.get("columns")
        if not isinstance(cols, list) or not cols or not all(isinstance(c, str) and c for c in cols):
            errors.append("%s: columns must be a non-empty list of names" % where)
        elif len(set(cols)) != len(cols):
            errors.append("%s: columns has a name twice" % where)
    ddl = doc.get("ddl")
    if not isinstance(ddl, dict) or not isinstance(ddl.get("objects"), list):
        return errors + ["ddl.objects must be a list"]
    if not isinstance(ddl.get("statement_terminator"), str) or not ddl["statement_terminator"]:
        errors.append("ddl.statement_terminator is required")
    seen = set()
    for i, obj in enumerate(ddl["objects"]):
        where = "ddl.objects[%d] %s" % (i, obj.get("object"))
        _check_common(where, obj, errors)
        if (obj.get("object"), obj.get("rule_order")) in seen:
            errors.append("%s: object and rule_order are not unique" % where)
        seen.add((obj.get("object"), obj.get("rule_order")))
        _check_params(where, obj.get("params"), errors)
        sources = obj.get("sources") or {}
        for src, key in sources.items():
            if key not in keys:
                errors.append("%s: source %r names the unknown query %r" % (where, src, key))
        if obj.get("object_source") not in sources:
            errors.append("%s: object_source must be one of its sources" % where)
        for g in obj.get("guards") or []:
            if not g.get("field") or not g.get("reason") or not (isinstance(g.get("in"), list) or g.get("set") is True):
                errors.append("%s: a guard needs field, reason, and 'in' (a list) or 'set': true" % where)
        clauses = obj.get("clauses") or {}
        order = obj.get("clause_order") or []
        if not order:
            errors.append("%s: clause_order is required" % where)
        for c in order:
            if c not in clauses:
                errors.append("%s: clause_order names the unknown clause %r" % (where, c))
        for c in sorted(set(clauses) - set(order)):
            errors.append("%s: clause %r is not in clause_order" % (where, c))
        for cname, clause in clauses.items():
            cw = "%s clause %s" % (where, cname)
            bad = sorted(set(clause) - CLAUSE_FIELDS)
            if bad:
                errors.append("%s: unknown fields %s" % (cw, ", ".join(bad)))
            if not isinstance(clause.get("template"), str):
                errors.append("%s: template is required" % cw)
            if clause.get("source") and clause["source"] not in sources:
                errors.append("%s: source %r is not in the object sources" % (cw, clause["source"]))
            if clause.get("lists") and not clause.get("group_by"):
                errors.append("%s: lists needs group_by" % cw)
            for pname, p in (clause.get("parts") or {}).items():
                if not isinstance(p, dict) or not (p.get("if") or p.get("if_set")) \
                        or not isinstance(p.get("then"), str):
                    errors.append("%s: part %r needs 'if' or 'if_set', and 'then'" % (cw, pname))
    _validate_export(doc, errors)
    return errors


def _check_list(where, row, queries, errors):
    """list_query, list_args and list_values of an export row or of schema_check.
    Gives the columns that every row of the list query has, or None."""
    lrows = queries.get(row.get("list_query"))
    if not lrows:
        errors.append("%s: list_query names the unknown query %r" % (where, row.get("list_query")))
        return None
    # Every row of the key must take the parameters and give the columns: the reader picks one by version.
    lparams = set.intersection(*[{p["name"] for p in r.get("params") or [] if isinstance(p, dict)}
                                 for r in lrows])
    lcols = set.intersection(*[set(r.get("columns") or []) for r in lrows])
    largs, lvals = row.get("list_args"), row.get("list_values")
    if not isinstance(largs, dict) or not isinstance(lvals, dict):
        errors.append("%s: list_args and list_values must be objects" % where)
        return None
    for pname, arg in largs.items():
        if pname not in lparams:
            errors.append("%s: list_args names %r, which is not a param of %s" % (where, pname, row["list_query"]))
        if arg not in EXPORT_ARGS:
            errors.append("%s: list_args %r must give one of %s" % (where, pname, sorted(EXPORT_ARGS)))
    if "schema" not in largs.values():
        errors.append("%s: list_args must pass the schema" % where)
    for pname, v in lvals.items():
        if pname not in lparams:
            errors.append("%s: list_values names %r, which is not a param of %s" % (where, pname, row["list_query"]))
        if not isinstance(v, (str, int)) or isinstance(v, bool):
            errors.append("%s: list_values %r must be text or an integer" % (where, pname))
    for pname in sorted(set(largs) & set(lvals)):
        errors.append("%s: %r is in list_args and in list_values" % (where, pname))
    return lcols


def _validate_schema_check(export, queries, errors):
    """ddl.export.schema_check: the query that proves the schema exists before the export lists it."""
    check = export.get("schema_check")
    where = "ddl.export.schema_check"
    if not isinstance(check, dict):
        errors.append("%s must be an object: without it an export of a missing schema gives an empty list"
                      % where)
        return
    lcols = _check_list(where, check, queries, errors)
    if lcols is not None and check.get("match_field") not in lcols:
        errors.append("%s: match_field %r is not a column of %s"
                      % (where, check.get("match_field"), check.get("list_query")))


def _validate_export(doc, errors):
    """ddl.export: the order of a schema export (CATALOG-AND-LOAD.md section 5)."""
    export = doc["ddl"].get("export")
    if not isinstance(export, dict) or not isinstance(export.get("_about"), str) \
            or not isinstance(export.get("order"), list) or not export["order"]:
        errors.append("ddl.export needs _about and a non-empty order list")
        return
    queries = {}
    for r in doc["queries"]:
        if isinstance(r, dict) and isinstance(r.get("key"), str):
            queries.setdefault(r["key"], []).append(r)
    _validate_schema_check(export, queries, errors)
    objects = {}
    for o in doc["ddl"]["objects"]:
        objects.setdefault(o.get("object"), []).append(o)
    seen_order, seen_object = set(), set()
    for i, row in enumerate(export["order"]):
        where = "ddl.export.order[%d] %s" % (i, row.get("object") if isinstance(row, dict) else None)
        if not isinstance(row, dict):
            errors.append("%s: a row must be an object" % where)
            continue
        _check_common(where, row, errors)
        if row.get("rule_order") in seen_order:
            errors.append("%s: rule_order is not unique" % where)
        seen_order.add(row.get("rule_order"))
        obj = row.get("object")
        if obj in seen_object:
            errors.append("%s: the object is in the list twice" % where)
        seen_object.add(obj)
        if not any(o.get("is_active") for o in objects.get(obj, [])):
            errors.append("%s: object must name an active DDL object" % where)
        lcols = _check_list(where, row, queries, errors)
        if lcols is None:
            continue
        dparams = row.get("ddl_params")
        if not isinstance(dparams, dict) or not dparams:
            errors.append("%s: ddl_params must be a non-empty object" % where)
            continue
        for o in objects.get(obj, []):
            defs = {p["name"]: p for p in o.get("params") or [] if isinstance(p, dict) and p.get("name")}
            for pname in sorted(set(dparams) - set(defs)):
                errors.append("%s: ddl_params names %r, which is not a param of DDL object %s" % (where, pname, obj))
            for pname, p in sorted(defs.items()):
                if p.get("required") and pname not in dparams:
                    errors.append("%s: ddl_params misses the required param %r of %s" % (where, pname, obj))
        for pname, field in dparams.items():
            if field not in lcols:
                errors.append("%s: ddl_params %r reads %r, which is not a column of %s"
                              % (where, pname, field, row["list_query"]))
        sf = row.get("sort_field")
        if sf is not None and sf not in lcols:
            errors.append("%s: sort_field %r is not a column of %s" % (where, sf, row["list_query"]))


# ---------------------------------------------------------------- copies (the gate)

def tracked_files(root=REPO_ROOT):
    out = subprocess.run(["git", "ls-files"], cwd=root, capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line]


def differing_copies(root, rel_paths, master_rel=MASTER_REL):
    """The copies of the master file (same file name, other path) whose bytes differ."""
    with open(os.path.join(root, master_rel), "rb") as handle:
        master = handle.read()
    bad = []
    for rel in rel_paths:
        if rel == master_rel or os.path.basename(rel) != FILE_NAME:
            continue
        with open(os.path.join(root, rel), "rb") as handle:
            if handle.read() != master:
                bad.append(rel)
    return sorted(bad)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--file", help="validate this file only")
    args = ap.parse_args(argv)
    errors = validate(load(args.file or MASTER))
    if not args.file:
        errors += ["%s differs from %s: copy the master again" % (p, MASTER_REL)
                   for p in differing_copies(REPO_ROOT, tracked_files())]
    for e in errors:
        print("FAIL", e)
    if not errors:
        print("ok   catalog-queries.json is valid and every copy is equal")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
