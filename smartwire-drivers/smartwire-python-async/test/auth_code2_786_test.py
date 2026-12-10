"""Offline: #786. NPS answers an unknown user name with authentication
code 2, the same code as a Kerberos user. The driver said only "server
requires Kerberos ... pass kerberos=True". The text must also tell the
caller to check the user name. Drives the REAL connect() against the
scripted server of the #273 test.
Run: python3 test/auth_code2_786_test.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from auth_error_273_test import auth, connect_error  # noqa: E402


async def main():
    for code in (2, 7):
        text = await connect_error(auth(code))
        assert "user name does not exist" in text, text
        assert "check the user name" in text, text
        assert "kerberos=True" in text and f"code {code}" in text, text
        assert "'u'" in text, text
    print("ok   code 2/7 without kerberos=True: text names the user name")


if __name__ == "__main__":
    asyncio.run(main())
