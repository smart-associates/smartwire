"""Gate for smartwire-drivers/bulk-load.json (CATALOG-AND-LOAD.md 7.3).

The file holds the rules of the bulk-load helper of every driver as data.
These tests check that the master file is valid, that every driver copy is
byte-equal to it, that the Python driver ships a copy, and that the
validator fires on each broken rule. The live proof is
smartwire-drivers/smartwire-python/test/bulk_load_live.py.
"""
import copy
import json
import os
import shutil
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import bulk_load as bl  # noqa: E402

PY_COPY = "smartwire-drivers/smartwire-python/driver-src/smartwire/bulk-load.json"


@pytest.fixture
def doc():
    return bl.load()


def test_master_is_valid(doc):
    assert bl.validate(doc) == []


def test_every_tracked_copy_equals_the_master():
    bad = bl.differing_copies(bl.REPO_ROOT, bl.tracked_files())
    assert not bad, "copy %s from %s again" % (", ".join(bad), bl.MASTER_REL)


def test_the_python_driver_ships_a_copy():
    assert PY_COPY in bl.tracked_files(), "the Python package has no copy"
    with open(os.path.join(bl.REPO_ROOT, "smartwire-drivers/smartwire-python/driver-src/setup.py")) as f:
        assert '"bulk-load.json"' in f.read(), "setup.py does not ship the file"


def _tree(tmp_path, copies):
    root = tmp_path / "repo"
    (root / "smartwire-drivers").mkdir(parents=True)
    shutil.copy(bl.MASTER, root / bl.MASTER_REL)
    rels = [bl.MASTER_REL]
    for rel, data in copies.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_bytes(data)
        rels.append(rel)
    return str(root), rels


def test_gate_passes_with_an_equal_copy(tmp_path):
    with open(bl.MASTER, "rb") as handle:
        master = handle.read()
    root, rels = _tree(tmp_path, {PY_COPY: master})
    assert bl.differing_copies(root, rels) == []


def test_gate_fires_on_a_copy_that_differs(tmp_path):
    with open(bl.MASTER, "rb") as handle:
        master = handle.read()
    rel = "smartwire-drivers/smartwire-go/bulk-load.json"
    # One changed byte (a space at the end) is enough to fail.
    root, rels = _tree(tmp_path, {rel: master + b" ", PY_COPY: master})
    assert bl.differing_copies(root, rels) == [rel]


def test_cli_fails_on_an_invalid_file(tmp_path, doc):
    bad = copy.deepcopy(doc)
    bad["type_rules"][0]["kind"] = "money"
    path = tmp_path / "bulk-load.json"
    path.write_text(json.dumps(bad))
    assert bl.main(["--file", str(path)]) == 1


def _row(doc, section, **match):
    for row in doc[section]:
        if all(row.get(k) == v for k, v in match.items()):
            return row
    raise AssertionError("no row %r in %s" % (match, section))


def _breaks(doc, change, expect):
    bad = copy.deepcopy(doc)
    change(bad)
    errors = bl.validate(bad)
    assert any(expect in e for e in errors), errors


def test_validator_refuses_a_second_copy_of_the_fold_rules(doc):
    # CATALOG-AND-LOAD.md section 5.1: the load takes the fold rules from
    # catalog-queries.json. A copy in bulk-load.json must fail the gate.
    _breaks(doc, lambda d: d.update(identifier_folds=[]),
            "identifier_folds must not be in this file")
    # The statement that read identifier_case is gone: the catalog reads it.
    _breaks(doc, lambda d: d["statements"].append(
        dict(_row(d, "statements", key="current_schema"),
             key="identifier_case", rule_order=5, sql="SELECT IDENTIFIER_CASE")),
        "unknown statement key 'identifier_case'")


def test_validator_fires(doc):
    # MAXERRORS 0 means NO limit on NPS: the value must come from max_errors.
    _breaks(doc, lambda d: _row(d, "using_options", option="MAXERRORS").update(value="0"),
            "MAXERRORS must be {maxerrors}")
    # The writer escapes with escape_rules; the server must read the same.
    _breaks(doc, lambda d: _row(d, "using_options", option="DELIMITER").update(value="','"),
            "DELIMITER must be")
    _breaks(doc, lambda d: d["escape_rules"].update(null_marker="NULL"),
            "null_marker must start with the escape character")
    _breaks(doc, lambda d: d["escape_rules"]["escaped_characters"].remove("\n"),
            "must hold the LF")
    _breaks(doc, lambda d: d["escape_rules"].update(refused_characters=[]),
            "must hold NUL")
    _breaks(doc, lambda d: _row(d, "statements", key="insert").update(
        sql="INSERT INTO {table} SELECT * FROM EXTERNAL {file} USING ({options})"),
        "insert needs the placeholders")
    _breaks(doc, lambda d: _row(d, "type_rules", kind="text").update(template="NVARCHAR({size})"),
            "unknown template placeholder")
    _breaks(doc, lambda d: _row(d, "type_rules", kind="text").update(
        limits=[{"stat": "chars", "max": 5}]), "a limit is")
    _breaks(doc, lambda d: d.update(type_rules=[r for r in d["type_rules"] if r["kind"] != "bytes"]),
            "no active row for the kind 'bytes'")
    _breaks(doc, lambda d: _row(d, "text_rules", kind="integer").update(pattern="^\\d+$"),
            "uses \\d")
    _breaks(doc, lambda d: _row(d, "text_rules", kind="date").update(pattern="^[0-9"),
            "does not compile")
    _breaks(doc, lambda d: d.update(text_rules=d["text_rules"][:-1]),
            "the last active row must be kind text")
    _breaks(doc, lambda d: d.update(column_encodings=d["column_encodings"][:-1]),
            "column_encodings: the last active row")
    _breaks(doc, lambda d: _row(d, "column_encodings", encoding="latin9").update(encoding="latin1"),
            "encoding must be one of")
    _breaks(doc, lambda d: _row(d, "type_rules", kind="float").update(is_active=False),
            "an inactive row needs reason_excluded")
    _breaks(doc, lambda d: _row(d, "type_rules", kind="float").update(status="maybe"),
            "status must be")
    _breaks(doc, lambda d: _row(d, "type_rules", kind="integer", rule_order=20).update(rule_order=10),
            "rule_order 10 is used twice")
    _breaks(doc, lambda d: d.update(null_kind="nothing"), "null_kind must be a kind")
    _breaks(doc, lambda d: d.update(version=2), "version must be 1")
