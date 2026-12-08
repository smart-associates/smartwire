"""Offline: typed connect options in a smartwire:// URL (issue #277).

A URL query gives strings. create_connect_args copied url.query as it was,
so ?securityLevel=2 reached smartwire.connect() as '2' and the driver
refused it (#231), and ?kerberos=false or ?tcp_keepalive=false were true
(a non-empty string). The dialect now converts each option whose type the
driver's connect() signature gives (bool or int default; timeout is a
number of seconds), and refuses a value that is not of that type.

Run: python3 test/url_options_277_test.py
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python",
                                "driver-src"))
warnings.simplefilter("ignore")

from sqlalchemy import exc as sa_exc  # noqa: E402
from sqlalchemy.engine import url as sa_url  # noqa: E402

import smartwire_sqlalchemy  # noqa: E402,F401
from smartwire_sqlalchemy.smartwire import NetezzaDialect_smartwire  # noqa: E402


def _args(query):
    u = sa_url.make_url("smartwire://u:p@h:5480/db" + query)
    return NetezzaDialect_smartwire().create_connect_args(u)[1]


def test_security_level_is_an_int():
    for v in ("0", "1", "2", "3"):
        got = _args("?securityLevel=" + v)["securityLevel"]
        assert got == int(v) and type(got) is int, got
    print("ok   ?securityLevel=0..3 reaches connect() as an int")


def test_ints_and_bools():
    a = _args("?tcp_keepalive_idle=30&tcp_keepalive_interval=5"
              "&tcp_keepalive_count=3&tcp_keepalive=false&kerberos=no"
              "&require_forward_secrecy=TRUE&max_prepared_statements=50"
              "&logLevel=40&timeout=2.5&application_name=app"
              "&char_varchar_encoding=utf8")
    assert a["tcp_keepalive_idle"] == 30, a
    assert a["tcp_keepalive_interval"] == 5 and a["tcp_keepalive_count"] == 3
    assert a["tcp_keepalive"] is False and a["kerberos"] is False, a
    assert a["require_forward_secrecy"] is True, a
    assert a["max_prepared_statements"] == 50 and a["logLevel"] == 40, a
    assert a["timeout"] == 2.5, a
    # Text options stay text.
    assert a["application_name"] == "app", a
    assert a["char_varchar_encoding"] == "utf8", a
    assert a["port"] == 5480 and a["user"] == "u", a
    print("ok   int, bool and timeout options are converted; text stays")


def test_bad_values_are_refused():
    for q, name in (("?securityLevel=high", "securityLevel"),
                    ("?securityLevel=2.0", "securityLevel"),
                    ("?tcp_keepalive=maybe", "tcp_keepalive"),
                    ("?kerberos=2", "kerberos"),
                    ("?tcp_keepalive_idle=x1", "tcp_keepalive_idle"),
                    ("?timeout=soon", "timeout"),
                    ("?securityLevel=2&securityLevel=3", "securityLevel")):
        try:
            _args(q)
        except sa_exc.ArgumentError as e:
            assert name in str(e), (q, e)
        else:
            raise AssertionError("%s was accepted" % q)
    # SQLAlchemy drops an empty value (?tcp_keepalive_idle=) before the
    # dialect sees it: the driver default then applies.
    print("ok   bad and repeated values raise ArgumentError with the name")


def test_range_is_left_to_the_driver():
    # The driver refuses securityLevel 7 with its own text (#231): the
    # dialect converts the integer and does not repeat the range check.
    assert _args("?securityLevel=7")["securityLevel"] == 7
    print("ok   an out-of-range integer goes to the driver's own check")


def test_types_come_from_the_driver_signature():
    # A new bool option in smartwire.connect() is converted with no dialect
    # change: the driver signature is the source of the types.
    import smartwire
    from unittest import mock

    def connect(user, new_flag=False, new_count=3):
        pass
    with mock.patch.object(smartwire, "connect", connect):
        a = _args("?new_flag=on&new_count=9")
    assert a["new_flag"] is True and a["new_count"] == 9, a
    print("ok   the option types follow the driver's connect() signature")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %r" % (t.__name__, exc))
    if failed:
        sys.exit("url_options_277_test: %d of %d failed" % (failed,
                                                           len(tests)))
    print("url_options_277_test: %d passed" % len(tests))
