"""Offline: pyida does not force DEBUG logging on the smartwire logger (#636).

A stub replaces the smartwire module. Its connect() follows the smartwire
rule: a logLevel other than -1 or None sets the level of the "smartwire"
logger. With no logLevel from pyida, the logger keeps its level (NOTSET),
so the application's logging configuration decides what is logged.

No appliance is necessary. Run: python3 test/log_default_636_test.py
"""
import logging
import os
import sys
import types

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

FAILURES = []


def _stub_smartwire(seen):
    """Install a fake smartwire module that records connect() arguments."""
    fake = types.ModuleType("smartwire")

    class _Cursor(object):
        # One text column, one row: the constructor's check query reads it.
        description = [("v", None, None, None, None, None, None)]
        rowcount = 1

        def execute(self, *args, **kwargs):
            return self

        def fetchone(self):
            return ("1",)

        def fetchall(self):
            return [("1",)]

        def close(self):
            pass

    class _Connection(object):
        autocommit = False

        def cursor(self):
            return _Cursor()

        def close(self):
            pass

    # pyida reads the named parameters of this signature (#89), so the stub
    # lists them as the real connect() does. A logLevel that pyida does not
    # pass stays _UNSET, and then the driver default (-1, #567) applies.
    unset = object()

    def connect(user, host="", port=5480, database="", password=None,
                securityLevel=0, logLevel=unset, kerberos=False, ssl=None):
        if logLevel is not unset:
            seen["logLevel"] = logLevel
        # The smartwire rule: only an explicit level sets the logger level.
        if logLevel is not unset and logLevel not in (-1, None):
            logging.getLogger("smartwire").setLevel(
                logging.DEBUG if logLevel == 0 else logLevel)
        return _Connection()

    fake.connect = connect
    return fake


def test_pyida_leaves_smartwire_logger_level_alone():
    # Import the real package first: geo_series imports smartwire.core at
    # load time. The stub replaces smartwire only for the connect() call.
    from smartwire_pyida.base import IdaDataBase

    seen = {}
    saved = sys.modules.get("smartwire")
    sys.modules["smartwire"] = _stub_smartwire(seen)
    logger = logging.getLogger("smartwire")
    saved_level = logger.level
    logger.setLevel(logging.NOTSET)
    try:
        IdaDataBase(dsn={"host": "h", "port": 5480, "database": "d",
                         "user": "u", "password": "p"})
        if "logLevel" in seen:
            FAILURES.append("pyida passed logLevel=%r to connect()"
                            % seen["logLevel"])
        if logger.level != logging.NOTSET:
            FAILURES.append("smartwire logger level forced to %s (DEBUG is 10)"
                            % logger.level)
    except Exception as exc:
        FAILURES.append("IdaDataBase raised %s: %s"
                        % (type(exc).__name__, exc))
    finally:
        logger.setLevel(saved_level)
        if saved is None:
            del sys.modules["smartwire"]
        else:
            sys.modules["smartwire"] = saved


def main():
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for test in tests:
        test()
    print("%d tests" % len(tests))
    if FAILURES:
        print("FAIL\n  " + "\n  ".join(FAILURES))
        return 1
    print("log_default_636_test: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
