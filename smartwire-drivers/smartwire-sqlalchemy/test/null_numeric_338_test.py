"""Offline: a NULL in a NUMERIC column must give None (issue #338).

The result processor for OID 1700 was the bare decimal.Decimal, which
raises TypeError for None. One NULL then failed the whole query.

Run: python3 test/null_numeric_338_test.py
"""
import decimal
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import _netezzaNumeric_smartwire  # noqa: E402

proc = _netezzaNumeric_smartwire(12, 3, asdecimal=True).result_processor(None, 1700)
assert proc(None) is None, "NULL must stay None"
assert proc(decimal.Decimal("1.500")) == decimal.Decimal("1.500")
assert proc("2.25") == decimal.Decimal("2.25")
print("ok")
