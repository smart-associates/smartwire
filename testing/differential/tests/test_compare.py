"""Offline self-test of the differential comparator (no lab access).

Each test feeds synthetic runner output to compare.py and asserts the
verdict. A comparator that passes everything would fail these tests.
"""
import copy
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
import compare  # noqa: E402

with open(os.path.join(HERE, "corpus.json"), encoding="utf-8") as f:
    CORPUS = json.load(f)


def perfect():
    """A runner result that returns exactly the expected values."""
    cases = {}
    for c in CORPUS["cases"]:
        e = c["expected"]
        if "error" in e:
            cases[c["id"]] = {"error": {"type": "X", "sqlstate": None,
                                        "message": "ERROR:  " + e["error"]["message_contains"]}}
        else:
            cases[c["id"]] = copy.deepcopy(e)
    return {"driver": "fake", "system": "offline", "cases": cases}


def verdict(res, case_id):
    case = [c for c in CORPUS["cases"] if c["id"] == case_id][0]
    return compare.judge(case, res["cases"].get(case_id))[0]


def set_cell(res, case_id, row, col, value):
    res["cases"][case_id]["rows"][row][col] = value


def test_corpus_is_current():
    r = subprocess.run([sys.executable, os.path.join(HERE, "build_corpus.py"), "--check"])
    assert r.returncode == 0, "corpus.json differs from build_corpus.py"


def test_perfect_result_passes_every_case():
    rep = compare.compare(CORPUS, [perfect()])[0]
    assert rep["differs"] == [] and rep["error"] == []
    assert rep["pass"] == len(CORPUS["cases"])


def test_wrong_integer_differs():
    r = perfect()
    set_cell(r, "select_swdiff_int", 1, 4, "9223372036854775806")
    assert verdict(r, "select_swdiff_int") == "differs"


def test_numeric_scale_notation_passes_but_value_change_differs():
    r = perfect()
    set_cell(r, "select_swdiff_num", 3, 2, "1.5")          # 1.5000000000
    assert verdict(r, "select_swdiff_num") == "pass"
    set_cell(r, "select_swdiff_num", 3, 2, "1.5000000001")
    assert verdict(r, "select_swdiff_num") == "differs"


def test_float4_widened_passes_float8_rounding_differs():
    r = perfect()
    set_cell(r, "select_swdiff_flt", 3, 1, "0.10000000149011612")  # REAL 0.1 as double
    assert verdict(r, "select_swdiff_flt") == "pass"
    set_cell(r, "select_swdiff_flt", 0, 2, "1.7976931348623e+308")
    assert verdict(r, "select_swdiff_flt") == "differs"


def test_text_trailing_blank_and_null_vs_empty_differ():
    r = perfect()
    set_cell(r, "select_swdiff_txt", 5, 1, "trail")
    assert verdict(r, "select_swdiff_txt") == "differs"
    r = perfect()
    set_cell(r, "select_swdiff_txt", 6, 1, None)       # '' returned as NULL
    assert verdict(r, "select_swdiff_txt") == "differs"
    r = perfect()
    set_cell(r, "select_swdiff_txt", 7, 1, "")         # NULL returned as ''
    assert verdict(r, "select_swdiff_txt") == "differs"


def test_non_bmp_replacement_differs():
    r = perfect()
    set_cell(r, "select_swdiff_ntxt", 2, 1, "� \U0001D11E non-BMP")
    assert verdict(r, "select_swdiff_ntxt") == "differs"


def test_dates_bc_and_notation():
    r = perfect()
    set_cell(r, "select_swdiff_dt", 2, 1, "0044-03-15")     # BC dropped
    assert verdict(r, "select_swdiff_dt") == "differs"
    r = perfect()
    set_cell(r, "select_swdiff_dt", 2, 2, "12:00:00.500000")
    set_cell(r, "select_swdiff_dt", 0, 3, "0001-01-01T00:00:00.000000")
    assert verdict(r, "select_swdiff_dt") == "pass"
    set_cell(r, "select_swdiff_dt", 0, 1, "01-01-01")
    assert verdict(r, "select_swdiff_dt") == "differs"


def test_timetz_offset_required():
    r = perfect()
    set_cell(r, "select_swdiff_tz", 0, 1, "12:34:56.789000+05:30")
    assert verdict(r, "select_swdiff_tz") == "pass"
    set_cell(r, "select_swdiff_tz", 2, 1, "23:59:59")
    assert verdict(r, "select_swdiff_tz") == "differs"


def test_interval_equivalent_forms_pass_sign_loss_differs():
    r = perfect()
    set_cell(r, "select_swdiff_iv", 1, 1, "-6 days +23:00")   # same months + time
    assert verdict(r, "select_swdiff_iv") == "pass"
    set_cell(r, "select_swdiff_iv", 1, 1, "-5 days 01:00:00")
    assert verdict(r, "select_swdiff_iv") == "differs"


def test_bytes_must_be_hex_and_equal():
    r = perfect()
    set_cell(r, "select_swdiff_bin", 2, 1, "FF")
    assert verdict(r, "select_swdiff_bin") == "pass"
    set_cell(r, "select_swdiff_bin", 2, 1, "ÿ")
    assert verdict(r, "select_swdiff_bin") == "differs"


def test_bool_text_is_strict():
    r = perfect()
    set_cell(r, "select_swdiff_bool", 0, 1, "t")
    assert verdict(r, "select_swdiff_bool") == "differs"


def test_row_count_and_missing_case():
    r = perfect()
    r["cases"]["select_swdiff_many"]["rows"].pop()
    assert verdict(r, "select_swdiff_many") == "differs"
    del r["cases"]["select_empty"]
    assert verdict(r, "select_empty") == "error"


def test_error_expected_but_rows_returned_differs():
    r = perfect()
    r["cases"]["error_divide_by_zero"] = {"rows": [["0"]]}
    assert verdict(r, "error_divide_by_zero") == "differs"
    r["cases"]["error_divide_by_zero"] = {"error": {"message": "something else"}}
    assert verdict(r, "error_divide_by_zero") == "differs"


def test_unexpected_error_is_error():
    r = perfect()
    r["cases"]["select_swdiff_int"] = {"error": {"type": "E", "message": "boom"}}
    assert verdict(r, "select_swdiff_int") == "error"


def test_multi_statement_dropped_result_set_differs():
    r = perfect()
    r["cases"]["multi_two_selects"] = {"resultsets": [[["1"]]]}
    assert verdict(r, "multi_two_selects") == "differs"


def test_connect_error_reports_error_and_exit_code():
    rep = compare.compare(CORPUS, [{"driver": "d", "system": "s", "cases": {},
                                    "connect_error": {"type": "E", "message": "refused"}}])
    assert rep[0]["error"] and rep[0]["pass"] == 0


def test_cli_exit_code(tmp_path):
    good = tmp_path / "good.json"
    good.write_text(json.dumps(perfect()), encoding="utf-8")
    bad_res = perfect()
    set_cell(bad_res, "select_swdiff_int", 0, 1, "-127")
    bad = tmp_path / "bad.json"
    bad.write_text(json.dumps(bad_res), encoding="utf-8")
    corpus = os.path.join(HERE, "corpus.json")
    assert compare.main([corpus, str(good)]) == 0
    assert compare.main([corpus, str(good), str(bad)]) == 1
