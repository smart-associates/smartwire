"""Offline regression test for #785: with smartwire_async missing, importing
the tap or the target raises an ImportError that names the package and the
install command. No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/missing_async_785_test.py
"""
import importlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

# A None entry in sys.modules makes "import smartwire_async" raise ImportError,
# also for the dev-checkout fallback path.
sys.modules["smartwire_async"] = None
for mod in ("smartwire_singer.tap", "smartwire_singer.target"):
    sys.modules.pop(mod, None)
    try:
        importlib.import_module(mod)
    except ImportError as exc:
        text = str(exc)
        assert "smartwire_async" in text and "pip install" in text, text
        # smartwire-async is on PyPI: the command must install it from there.
        assert "pip install smartwire-async" in text, text
        assert exc.__suppress_context__, "the chained traceback must be hidden"
    else:
        raise AssertionError("%s must fail when smartwire_async is missing" % mod)
    print("ok   %s: clear ImportError when smartwire_async is missing" % mod)
