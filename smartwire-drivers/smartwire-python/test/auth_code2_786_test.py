"""Offline: #786. NPS answers an unknown user name with authentication
code 2, the same code as a Kerberos user. The driver said only "server
requires Kerberos ... pass kerberos=True". The text must also tell the
caller to check the user name. Runs the REAL Handshake.conn_authenticate.
Run: python3 test/auth_code2_786_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from handshake_security_test import _auth, core, i32  # noqa: E402


def test_code2_and_7_name_the_user_name():
    for code in (2, 7):
        try:
            _auth(b"R" + i32(code), False)
        except core.InterfaceError as exc:
            text = str(exc)
            assert "user name does not exist" in text, text
            assert "check the user name" in text, text
            assert "kerberos=True" in text, text
            assert "code %d" % code in text, text
        else:
            raise AssertionError("code %d accepted without Kerberos" % code)
    print("ok   code 2/7 without kerberos=True: text names the user name")


if __name__ == "__main__":
    test_code2_and_7_name_the_user_name()
