"""Offline: IdaSeries.min() and max() read the result by position (issue #681).

The result of IdaDataFrame.min() is a pandas Series that is indexed by the
column name. result[0] is a read by label on pandas 3 (KeyError) and a
deprecated positional read on pandas 2 (FutureWarning). The test turns every
warning into an error and stubs the parent method, so no appliance is needed.
It runs on pandas 2 and on pandas 3.

Run: python3 test/series_iloc_681_test.py
"""
import os
import sys
import warnings

import pandas as pd

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire_pyida  # noqa: E402
from smartwire_pyida.series import IdaSeries  # noqa: E402

smartwire_pyida.IdaDataFrame.min = lambda self: pd.Series([3], index=["AMOUNT"])
smartwire_pyida.IdaDataFrame.max = lambda self: pd.Series([9.5], index=["AMOUNT"])

series = IdaSeries.__new__(IdaSeries)  # no connection: the parent methods are stubbed
with warnings.catch_warnings():
    warnings.simplefilter("error")
    assert series.min() == 3, series.min()
    assert series.max() == 9.5, series.max()
print("ok pandas", pd.__version__)
