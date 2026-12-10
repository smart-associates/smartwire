"""Offline: 'from smartwire_sqlalchemy import *' works (issue #891).

__all__ must list only names the module defines, each as its own string.

Run: python3 test/star_import_891_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import smartwire_sqlalchemy  # noqa: E402

ns = {}
exec("from smartwire_sqlalchemy import *", ns)  # raised AttributeError before the fix
names = list(smartwire_sqlalchemy.__all__)
missing = [n for n in names if n not in ns]
assert not missing, "in __all__ but not exported: %s" % missing
assert len(names) == len(set(names)), "duplicate names in __all__"
for n in names:
    assert hasattr(smartwire_sqlalchemy, n), n
# The joined string from the missing comma must be gone.
assert not [n for n in names if " " in n or n.startswith("UNICODEARRAY")], names
assert "UNICODE" in names and "CreateTableAs" in names
print("star import ok: %d names" % len(names))
