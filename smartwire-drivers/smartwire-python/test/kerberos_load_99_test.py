"""Offline: issue #99. On macOS the GSSAPI loader gives dlopen only absolute
paths, so dyld cannot load a library planted in the current directory.

The test sets sys.platform to darwin, records every name the loader gives to
ctypes.CDLL and asserts that each one is absolute.
Run: python3 test/kerberos_load_99_test.py   (or pytest)
"""
import ctypes
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
from smartwire import kerberos as krb  # noqa: E402

ABSOLUTE = (
    "/System/Library/Frameworks/GSS.framework/GSS",
    "/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
    "/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
)


def _attempts(platform):
    seen = []

    def fake_cdll(name, *a, **k):
        seen.append(name)
        raise OSError("not loaded in the test")

    real_cdll, real_platform, real_lib = ctypes.CDLL, sys.platform, krb._lib
    ctypes.CDLL, sys.platform, krb._lib = fake_cdll, platform, None
    try:
        try:
            krb._load()
        except krb.KerberosUnavailable:
            pass
        else:
            raise AssertionError("_load succeeded with no library")
    finally:
        ctypes.CDLL, sys.platform, krb._lib = real_cdll, real_platform, real_lib
    return seen


def test_darwin_loads_only_absolute_paths():
    seen = _attempts("darwin")
    assert tuple(seen) == ABSOLUTE, seen
    for name in seen:
        assert os.path.isabs(name), "bare name given to dlopen on macOS: %r" % name


def test_linux_keeps_sonames():
    seen = _attempts("linux")
    assert seen == ["libgssapi_krb5.so.2", "libgssapi_krb5.so", "libgssapi.so.3"], seen


if __name__ == "__main__":
    test_darwin_loads_only_absolute_paths()
    test_linux_keeps_sonames()
    print("kerberos_load_99_test: all passed")
