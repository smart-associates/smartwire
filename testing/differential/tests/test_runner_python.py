"""The python runner connects in text_values mode for the BC date case (#693).

A BC DATE or TIMESTAMP raises DataError in typed mode (README-SMART.md, #342
notes). The corpus expects the text form "0044-03-15 BC", so the runner
must ask for text values. A fake connect records the keyword arguments.
"""
import importlib.util
import json
import os
import sys
import types

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNNER = os.path.join(HERE, "runners", "run_python.py")


class _Cur:
    def execute(self, sql, params=None):
        self.sql = sql

    def fetchall(self):
        return [["0044-03-15 BC"]]

    def close(self):
        pass


class _Conn:
    autocommit = False

    def cursor(self):
        return _Cur()

    def close(self):
        pass


def _load(monkeypatch):
    # The runner does "import smartwire". The real driver needs third-party
    # packages (looseversion) that the CI gates job does not install. This
    # test only checks the connect arguments, so a stub module is enough and
    # keeps the test free of driver dependencies.
    monkeypatch.setitem(sys.modules, "smartwire", types.ModuleType("smartwire"))
    spec = importlib.util.spec_from_file_location("run_python", RUNNER)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_connect_uses_text_values(tmp_path, monkeypatch, capsys):
    mod = _load(monkeypatch)
    seen = {}

    def fake_connect(**kwargs):
        seen.update(kwargs)
        return _Conn()

    monkeypatch.setattr(mod.smartwire, "connect", fake_connect, raising=False)
    tgt = tmp_path / "t.json"
    tgt.write_text(json.dumps({"user": "u", "password": "p", "host": "h",
                               "port": 5480, "database": "d"}))
    corpus = tmp_path / "c.json"
    corpus.write_text(json.dumps({"cases": [
        {"id": "bc", "kind": "select", "sql": "SELECT 1", "params": []}]}))
    old = sys.argv
    sys.argv = ["run_python.py", str(tgt), str(corpus)]
    try:
        mod.main()
    finally:
        sys.argv = old
    assert seen.get("text_values") is True
    out = json.loads(capsys.readouterr().out)
    assert out["cases"]["bc"] == {"rows": [["0044-03-15 BC"]]}
