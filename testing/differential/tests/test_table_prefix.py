"""Each run uses its own SWDIFF_<random6>_ table prefix (#693).

Two runs at once must not share table names. The prefix is applied to a
copy of the corpus, so the expected values stay the same. The tests check
the prefix shape, the isolation of two runs and that no unprefixed table
name is left in the corpus that a run sends to the runners.
"""
import copy
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
import swdiff_common as C  # noqa: E402

with open(os.path.join(HERE, "corpus.json"), encoding="utf-8") as f:
    CORPUS = json.load(f)


def test_prefix_shape():
    p = C.new_prefix()
    assert re.fullmatch(r"SWDIFF_[A-Z0-9]{6}_", p), p


def test_two_runs_get_different_prefixes():
    seen = {C.new_prefix() for _ in range(50)}
    assert len(seen) == 50


def test_two_runs_have_disjoint_table_names():
    a = set(C.table_names(CORPUS, "SWDIFF_AAAAAA_"))
    b = set(C.table_names(CORPUS, "SWDIFF_BBBBBB_"))
    assert a and not (a & b)


def test_prefixed_corpus_has_no_unprefixed_table():
    prefix = "SWDIFF_K3J9QZ_"
    out = C.apply_prefix(CORPUS, prefix)
    text = json.dumps(out)
    # Every SWDIFF_ token in the corpus must carry this run's prefix.
    assert text.count("SWDIFF_") == text.count(prefix)
    assert all(t["name"].startswith(prefix) for t in out["tables"])
    for case in out["cases"]:
        assert "SWDIFF_" not in case["sql"].replace(prefix, "")


def test_apply_prefix_does_not_change_the_input_or_expected_values():
    before = copy.deepcopy(CORPUS)
    out = C.apply_prefix(CORPUS, "SWDIFF_ZZZZZZ_")
    assert CORPUS == before
    for old, new in zip(CORPUS["cases"], out["cases"]):
        assert new["expected"] == old["expected"]
        assert new["id"] == old["id"]


def test_drop_names_match_load_names():
    names = C.table_names(CORPUS, "SWDIFF_ABC123_")
    assert names == [t["name"] for t in C.apply_prefix(CORPUS, "SWDIFF_ABC123_")["tables"]]
    assert all(n.startswith("SWDIFF_ABC123_") for n in names)


def test_run_corpus_file_is_prefixed(tmp_path):
    import run as R
    prefix = "SWDIFF_Q1W2E3_"
    path = R.write_run_corpus(str(tmp_path), prefix)
    with open(path, encoding="utf-8") as f:
        text = f.read()
    assert prefix in text
    assert text.count("SWDIFF_") == text.count(prefix)
