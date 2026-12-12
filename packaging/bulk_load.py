#!/usr/bin/env python3
"""Validator and copy gate of smartwire-drivers/bulk-load.json.

The file holds the rules of the bulk-load helper (load_rows, load_csv) of
every driver as data (CATALOG-AND-LOAD.md section 7.3). Each driver ships a
byte-equal copy. This module checks the master file and every tracked copy;
the reference reader is the Python driver, smartwire/load.py.

    python3 packaging/bulk_load.py            validate the master and every copy
    python3 packaging/bulk_load.py --file F   validate one file

Exit codes: 0 = valid and every copy equal; 1 = a check failed.
"""
import argparse
import json
import os
import re
import subprocess
import sys

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir))
MASTER_REL = "smartwire-drivers/bulk-load.json"
MASTER = os.path.join(REPO_ROOT, MASTER_REL)
FILE_NAME = "bulk-load.json"

SUPPORTED_VERSION = 1
STATUSES = {"enabled", "disabled", "needs-live-proof"}
KINDS = ("integer", "float", "decimal", "boolean", "date", "timestamp",
         "time", "text", "bytes")
STATS = {"min_value", "max_value", "precision", "scale", "max_chars",
         "max_bytes"}
TEMPLATE_PLACEHOLDERS = {"precision", "scale", "max_chars", "max_bytes"}
ENCODINGS = {"latin9", "utf-8", "ascii", "binary"}
FLOAT_FORMS = {"positional", "shortest"}
# The placeholders of each statement: every one is required, no other one
# is allowed.
STATEMENT_PLACEHOLDERS = {
    "identifier_case": set(),
    "current_schema": set(),
    "create_table": {"table", "columns"},
    "insert": {"table", "target_columns", "file", "external_columns",
               "options"},
    "drop_table": {"table"},
}
OPTION_PLACEHOLDERS = {"maxerrors", "logdir"}
PLACEHOLDER_RE = re.compile(r"\{([a-z_]+)\}")
VERSION_RE = re.compile(r"^\d+(\.\d+)*$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
OPTION_RE = re.compile(r"^[A-Z][A-Z0-9_]*$")


def load(path=MASTER):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def quote_literal(text):
    return "'" + text.replace("'", "''") + "'"


def _compiles(pattern, where, errors):
    if not isinstance(pattern, str) or not pattern:
        errors.append("%s: the pattern must be non-empty text" % where)
        return None
    if "\\d" in pattern or "(?" in pattern or re.search(r"\\[1-9]", pattern):
        # \d matches non-ASCII digits in some languages; lookaround and
        # backreferences are missing in others.
        errors.append("%s: the pattern uses \\d, (? or a backreference; "
                      "every port must read it the same" % where)
    try:
        return re.compile(pattern, re.S)
    except re.error as exc:
        errors.append("%s: the pattern does not compile: %s" % (where, exc))
        return None


def _rows(doc, name, errors):
    rows = doc.get(name)
    if not isinstance(rows, list) or not rows:
        errors.append("%s must be a non-empty list" % name)
        return []
    good = []
    for i, row in enumerate(rows):
        if not isinstance(row, dict):
            errors.append("%s[%d] must be an object" % (name, i))
            continue
        where = "%s[%d]" % (name, i)
        if not isinstance(row.get("rule_order"), int) or isinstance(row.get("rule_order"), bool):
            errors.append("%s: rule_order must be an integer" % where)
            continue
        if not isinstance(row.get("is_active"), bool):
            errors.append("%s: is_active must be true or false" % where)
            continue
        good.append((where, row))
    return good


def _check_provenance(where, row, errors):
    """The fields of a rule row that NPS behaviour backs (CLAUDE.md design
    rules: status, provenance, reason for exclusion)."""
    if row.get("status") not in STATUSES:
        errors.append("%s: status must be one of %s" % (where, sorted(STATUSES)))
    for field in ("min_nps", "max_nps"):
        value = row.get(field, "missing")
        if value == "missing":
            errors.append("%s: %s is missing" % (where, field))
        elif value is not None and not (isinstance(value, str) and VERSION_RE.match(value)):
            errors.append("%s: %s must be a version such as 7.2 or null" % (where, field))
    if not isinstance(row.get("source"), str) or not row["source"]:
        errors.append("%s: source must be text" % where)
    for field in ("first_seen", "last_confirmed"):
        if not (isinstance(row.get(field), str) and DATE_RE.match(row[field])):
            errors.append("%s: %s must be a date YYYY-MM-DD" % (where, field))
    if "reason_excluded" not in row:
        errors.append("%s: reason_excluded is missing" % where)
    elif not row["is_active"] and not row["reason_excluded"]:
        errors.append("%s: an inactive row needs reason_excluded" % where)
    if "notes" not in row:
        errors.append("%s: notes is missing" % where)


def _unique_orders(rows, key, errors, name):
    seen = set()
    for where, row in rows:
        k = (row.get(key) if key else None, row["rule_order"])
        if k in seen:
            errors.append("%s: rule_order %d is used twice%s" % (
                where, row["rule_order"], " for %r" % (k[0],) if key else ""))
        seen.add(k)


def _last_catches_all(rows, name, errors):
    active = sorted((r for _w, r in rows if r["is_active"]), key=lambda r: r["rule_order"])
    if not active:
        errors.append("%s has no active row" % name)
        return active
    return active


def validate(doc):
    """Return the list of problems of the document; [] when it is valid."""
    errors = []
    if not isinstance(doc, dict):
        return ["the file must hold a JSON object"]
    if doc.get("version") != SUPPORTED_VERSION:
        errors.append("version must be %d" % SUPPORTED_VERSION)
    # identifier_folds (owner rule, review of PR #1110): the fold of a
    # plain name for each identifier_case value of the server.
    folds = _rows(doc, "identifier_folds", errors)
    _unique_orders(folds, None, errors, "identifier_folds")
    for where, row in folds:
        _check_provenance(where, row, errors)
        if not isinstance(row.get("identifier_case"), str) or \
                not row["identifier_case"].strip():
            errors.append("%s: identifier_case must be text" % where)
        if row.get("fold") not in ("upper", "lower"):
            errors.append("%s: fold must be 'upper' or 'lower'" % where)

    # statements
    stmts = _rows(doc, "statements", errors)
    _unique_orders(stmts, "key", errors, "statements")
    for where, row in stmts:
        _check_provenance(where, row, errors)
        key = row.get("key")
        if key not in STATEMENT_PLACEHOLDERS:
            errors.append("%s: unknown statement key %r" % (where, key))
            continue
        sql = row.get("sql")
        if not isinstance(sql, str) or not sql.strip():
            errors.append("%s: sql must be text" % where)
            continue
        found = set(PLACEHOLDER_RE.findall(sql))
        if found != STATEMENT_PLACEHOLDERS[key]:
            errors.append("%s: %s needs the placeholders %s, not %s" % (
                where, key, sorted(STATEMENT_PLACEHOLDERS[key]), sorted(found)))
    for key in STATEMENT_PLACEHOLDERS:
        if not any(r.get("key") == key and r["is_active"] for _w, r in stmts):
            errors.append("statements: no active row for %r" % key)

    relation_types = doc.get("target_relation_types")
    if not (isinstance(relation_types, list) and relation_types
            and all(isinstance(t, str) and t for t in relation_types)):
        errors.append("target_relation_types must be a non-empty list of names")

    # escape rules
    esc = doc.get("escape_rules")
    if not isinstance(esc, dict):
        errors.append("escape_rules must be an object")
        esc = {}
    delim, escape, null = esc.get("delimiter"), esc.get("escape"), esc.get("null_marker")
    for name, value in (("delimiter", delim), ("escape", escape)):
        if not (isinstance(value, str) and len(value) == 1) or value in ("\r", "\n"):
            errors.append("escape_rules.%s must be one character, not CR or LF" % name)
    if delim == escape:
        errors.append("escape_rules: the delimiter and the escape must differ")
    if not (isinstance(null, str) and isinstance(escape, str) and null.startswith(escape)
            and len(null) > 1):
        # The marker must start with the escape character: an escaped value
        # never starts with an unescaped escape character, so no value can
        # read as NULL.
        errors.append("escape_rules.null_marker must start with the escape character")
    escaped = esc.get("escaped_characters")
    if not isinstance(escaped, list) or not all(isinstance(c, str) and len(c) == 1 for c in escaped):
        errors.append("escape_rules.escaped_characters must be a list of characters")
    else:
        for must, label in ((escape, "escape"), (delim, "delimiter"), ("\r", "CR"), ("\n", "LF")):
            if must not in escaped:
                errors.append("escape_rules.escaped_characters must hold the %s" % label)
    if esc.get("record_end") != "\n":
        errors.append("escape_rules.record_end must be LF")
    refused = esc.get("refused_characters")
    if not isinstance(refused, list) or "\u0000" not in refused:
        errors.append("escape_rules.refused_characters must hold NUL")

    # using options
    opts = _rows(doc, "using_options", errors)
    _unique_orders(opts, None, errors, "using_options")
    active_opts = {}
    for where, row in opts:
        _check_provenance(where, row, errors)
        option, value = row.get("option"), row.get("value")
        if not (isinstance(option, str) and OPTION_RE.match(option)):
            errors.append("%s: option must be an upper-case keyword" % where)
            continue
        if not isinstance(value, str) or not value:
            errors.append("%s: value must be text" % where)
            continue
        bad = set(PLACEHOLDER_RE.findall(value)) - OPTION_PLACEHOLDERS
        if bad:
            errors.append("%s: unknown placeholder %s" % (where, sorted(bad)))
        if row["is_active"]:
            active_opts.setdefault(option, value)
    want = {"MAXERRORS": "{maxerrors}", "LOGDIR": "{logdir}"}
    if isinstance(delim, str):
        want["DELIMITER"] = quote_literal(delim)
    if isinstance(escape, str):
        want["ESCAPECHAR"] = quote_literal(escape)
    if isinstance(null, str):
        want["NULLVALUE"] = quote_literal(null)
    for option, value in want.items():
        if active_opts.get(option) != value:
            # The writer follows escape_rules; the server must read the
            # same rules, and MAXERRORS must come from max_errors.
            errors.append("using_options: %s must be %s (it is %r)" % (
                option, value, active_opts.get(option)))
    if "REMOTESOURCE" not in active_opts:
        errors.append("using_options: REMOTESOURCE is missing; the file is on the client")

    # kinds
    vk = doc.get("value_kinds")
    if not isinstance(vk, list) or [k.get("kind") for k in vk if isinstance(k, dict)] != list(KINDS):
        errors.append("value_kinds must list the kinds %s in this order" % ", ".join(KINDS))
    for where, row in _rows(doc, "kind_merge", errors):
        kinds = row.get("kinds")
        if not (isinstance(kinds, list) and len(kinds) == 2 and all(k in KINDS for k in kinds)
                and kinds[0] != kinds[1]):
            errors.append("%s: kinds must be two different kinds" % where)
        if row.get("result") not in KINDS:
            errors.append("%s: result must be a kind" % where)
    if doc.get("null_kind") not in KINDS:
        errors.append("null_kind must be a kind")

    # type rules
    trules = _rows(doc, "type_rules", errors)
    _unique_orders(trules, "kind", errors, "type_rules")
    for where, row in trules:
        _check_provenance(where, row, errors)
        if row.get("kind") not in KINDS:
            errors.append("%s: kind must be one of %s" % (where, ", ".join(KINDS)))
        template = row.get("template")
        if not isinstance(template, str) or not template:
            errors.append("%s: template must be text" % where)
        else:
            bad = set(PLACEHOLDER_RE.findall(template)) - TEMPLATE_PLACEHOLDERS
            if bad:
                errors.append("%s: unknown template placeholder %s" % (where, sorted(bad)))
        limits = row.get("limits")
        if not isinstance(limits, list):
            errors.append("%s: limits must be a list" % where)
            continue
        for lim in limits:
            if not isinstance(lim, dict) or lim.get("stat") not in STATS \
                    or len(set(lim) & {"min", "max"}) != 1 or len(lim) != 2 \
                    or not isinstance(lim.get("min", lim.get("max")), int):
                errors.append("%s: a limit is {stat, min} or {stat, max} with a "
                              "stat of %s and an integer" % (where, sorted(STATS)))
    for kind in KINDS:
        if not any(r.get("kind") == kind and r["is_active"] for _w, r in trules):
            errors.append("type_rules: no active row for the kind %r" % kind)

    # CSV text rules
    xrules = _rows(doc, "text_rules", errors)
    _unique_orders(xrules, None, errors, "text_rules")
    for where, row in xrules:
        if row.get("kind") not in KINDS or row.get("kind") == "bytes":
            # CSV text cannot carry bytes.
            errors.append("%s: kind must be a kind other than bytes" % where)
        _compiles(row.get("pattern"), where, errors)
    active = _last_catches_all(xrules, "text_rules", errors)
    if active and (active[-1].get("kind") != "text" or active[-1].get("pattern") != "^.*$"):
        errors.append("text_rules: the last active row must be kind text with the pattern ^.*$")
    csv = doc.get("csv_rules")
    if not isinstance(csv, dict) or csv.get("encoding") != "utf-8" \
            or csv.get("unquoted_empty") != "null" or csv.get("quoted_empty") != "empty_string" \
            or csv.get("conflict_kind") not in KINDS or not isinstance(csv.get("strip_bom"), bool) \
            or not isinstance(csv.get("skip_empty_lines"), bool):
        errors.append("csv_rules needs encoding utf-8, unquoted_empty null, quoted_empty "
                      "empty_string, a conflict_kind, strip_bom and skip_empty_lines")

    # column encodings, float text, value refusals
    for name, field, allowed in (("column_encodings", "encoding", ENCODINGS),
                                 ("float_text_rules", "form", FLOAT_FORMS)):
        rows = _rows(doc, name, errors)
        _unique_orders(rows, None, errors, name)
        for where, row in rows:
            _compiles(row.get("format_type_pattern"), where, errors)
            if row.get(field) not in allowed:
                errors.append("%s: %s must be one of %s" % (where, field, sorted(allowed)))
        active = _last_catches_all(rows, name, errors)
        if active and active[-1].get("format_type_pattern") != "^.*$":
            errors.append("%s: the last active row must have the pattern ^.*$" % name)
    for where, row in _rows(doc, "value_refusals", errors):
        _check_provenance(where, row, errors)
        _compiles(row.get("format_type_pattern"), where, errors)
        _compiles(row.get("text_pattern"), where, errors)
        if not isinstance(row.get("ignore_case"), bool):
            errors.append("%s: ignore_case must be true or false" % where)
        if not isinstance(row.get("reason"), str) or not row["reason"]:
            errors.append("%s: reason must be text" % where)
    return errors


# ---------------------------------------------------------------- copies

def tracked_files(root=REPO_ROOT):
    out = subprocess.run(["git", "ls-files"], cwd=root, capture_output=True,
                         text=True, check=True).stdout
    return [line for line in out.splitlines() if line]


def differing_copies(root, rel_paths, master_rel=MASTER_REL):
    """The copies of the master file (same file name, other path) whose
    bytes differ from the master."""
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
    try:
        errors = validate(load(args.file or MASTER))
    except (OSError, ValueError) as exc:
        errors = ["cannot read the file: %s" % exc]
    if not args.file:
        errors += ["%s differs from %s: copy the master again" % (p, MASTER_REL)
                   for p in differing_copies(REPO_ROOT, tracked_files())]
    for e in errors:
        print("FAIL", e)
    if not errors:
        print("ok   bulk-load.json is valid and every copy is equal")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
