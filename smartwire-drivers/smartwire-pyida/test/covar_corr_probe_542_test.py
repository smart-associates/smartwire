"""Offline: the covar and corr install checks need no catalog right (#542).

Before the fix, cov_old and corr_old ran "SELECT count(*) from _V_OBJECT".
A least-privilege user cannot read _V_OBJECT, so the call raised
"Permission denied" before any covariance or correlation ran.

The fix calls the function itself with constant arguments. Any user may call
it. Three cases are checked:
  1. The function exists: the probe passes and the check continues.
  2. The function is missing: the caller gets NotImplementedError.
  3. Another error (for example a permission error): it propagates. The
     check must never read a failed probe as a missing or a present function.

No appliance is needed. The stub stops the call after the install check.
Run: python3 test/covar_corr_probe_542_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida import statistics  # noqa: E402

FAILURES = []


class StopAfterCheck(Exception):
    """Raised by the stub after the install check, to end the call."""


class FakeDb(object):
    def __init__(self, probe_error):
        self.probe_error = probe_error
        self.seen = []

    def _is_netezza_system(self):
        return True

    def ida_scalar_query(self, query, *args, **kwargs):
        self.seen.append(query)
        if "_V_OBJECT" in query.upper():
            raise RuntimeError('Permission denied on "_T_OBJECT"')
        if self.probe_error is not None:
            raise self.probe_error
        return 1


class FakeFrame(object):
    name = "fake"
    indexer = None

    def __init__(self, db):
        self._idadb = db

    def _get_numerical_columns(self):
        raise StopAfterCheck()


def run_check(func, db):
    try:
        func(FakeFrame(db))
    except StopAfterCheck:
        return "passed"
    except NotImplementedError:
        return "not-installed"
    except Exception as e:
        return "error: " + str(e)
    return "returned"


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r" % (label, got, expected))


for label, func, fn_name in (("cov_old", statistics.cov_old, "COVAR_SAMP"),
                             ("corr_old", statistics.corr_old, "CORR")):
    # Case 1: the function is installed. The check must pass.
    db = FakeDb(None)
    check(label + " installed passes", run_check(func, db), "passed")
    check(label + " never reads _V_OBJECT",
          any("_V_OBJECT" in q.upper() for q in db.seen), False)
    check(label + " probes the function",
          any(fn_name in q.upper() for q in db.seen), True)

    # Case 2: the function is missing. Netezza reports an unknown function.
    db = FakeDb(RuntimeError('function %s(integer,integer) does not exist' % fn_name.lower()))
    check(label + " missing function gives NotImplementedError",
          run_check(func, db), "not-installed")

    # Case 3: a permission error on the probe must propagate, not read as missing.
    db = FakeDb(RuntimeError("Permission denied on function " + fn_name))
    check(label + " permission error propagates",
          run_check(func, db), "error: Permission denied on function " + fn_name)

if FAILURES:
    print("FAILED: %d check(s)" % len(FAILURES))
    for f in FAILURES:
        print("  " + f)
    sys.exit(1)
print("covar/corr probe offline test (#542): all checks passed")
