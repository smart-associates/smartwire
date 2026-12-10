"""#882: no driver-src string constant may hold a lone surrogate.

Python 3.14 refuses to import a module whose string constant (a docstring
too) holds a lone surrogate: UnicodeEncodeError, surrogates not allowed.
Python 3.9 and 3.11 accept it, so only this scan guards older runners.
The scan compiles each source file and walks every string constant.
"""
import ast
import glob
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
DIRS = ["smartwire-python", "smartwire-python-async", "smartwire-sqlalchemy",
        "smartwire-pyida"]


def lone_surrogates(path):
    with open(path, "rb") as f:
        tree = ast.parse(f.read(), path)
    bad = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Constant) and isinstance(node.value, (str, bytes)):
            if isinstance(node.value, str) and any(
                    0xD800 <= ord(c) <= 0xDFFF for c in node.value):
                bad.append((path, node.lineno))
    return bad


def main():
    files = []
    for d in DIRS:
        files += glob.glob(os.path.join(ROOT, d, "driver-src", "**", "*.py"),
                           recursive=True)
    assert len(files) > 10, "scan found too few files: %d" % len(files)
    bad = []
    for p in files:
        bad += lone_surrogates(p)
    if bad:
        print("LONE SURROGATE in string constant (breaks import on Python 3.14):")
        for p, ln in bad:
            print("  %s:%d" % (os.path.relpath(p, ROOT), ln))
        sys.exit(1)
    print("no lone surrogates in %d driver-src files" % len(files))


if __name__ == "__main__":
    main()
