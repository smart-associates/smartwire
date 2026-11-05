#!/usr/bin/env python3
"""Check every committed installer in installers/ against the repository (#58).

For each rpm, deb and msi, the payload files must equal the committed driver
outputs that packaging/manifest.yaml names (verify_artifact.verify). The jar
gate (check_jdbc_jar.py) binds the committed jar to src/, so this closes the
chain: source -> committed driver output -> shipped installer.

Also checks that installers/SHA256SUMS lists exactly the installer files and
that each hash is correct. A .pkg payload check needs macOS pkgutil; on other
hosts a .pkg is reported SKIPPED, never OK.

Exit status: 0 all checked files pass, 1 any failure, 2 bad invocation.
"""
import hashlib
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from verify_artifact import verify  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTALLERS = os.path.join(REPO, "installers")
NAME = re.compile(
    r"^(?:redhat_fedora|ubuntu_debian|windows|macos)-smartwire(?:-(php|jdbc|dotnet|rust))?"
    r"-[0-9][0-9A-Za-z.+~-]*\.(rpm|deb|msi|pkg)$")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def main(installers_dir=INSTALLERS):
    failures = []
    files = sorted(f for f in os.listdir(installers_dir)
                   if os.path.splitext(f)[1] in (".rpm", ".deb", ".msi", ".pkg"))
    if not files:
        print("no installers found in %s" % installers_dir, file=sys.stderr)
        return 2

    sums = {}
    with open(os.path.join(installers_dir, "SHA256SUMS")) as f:
        for line in f:
            if line.strip():
                h, name = line.split(None, 1)
                sums[name.strip().lstrip("*")] = h.lower()
    for name in sorted(set(files) ^ set(sums)):
        failures.append("SHA256SUMS and installers/ disagree on %s" % name)
    for name in files:
        if name in sums and sha256(os.path.join(installers_dir, name)) != sums[name]:
            failures.append("SHA256SUMS mismatch: %s" % name)

    for name in files:
        m = NAME.match(name)
        if not m:
            failures.append("unrecognised installer name: %s" % name)
            continue
        driver, fmt = m.group(1) or "libnz", m.group(2)
        ok, msg = verify(driver, fmt, os.path.join(installers_dir, name))
        print("%s: %s" % (name, msg.splitlines()[0]))
        if ok is False:
            failures.append(msg)

    for line in failures:
        print("FAIL " + line, file=sys.stderr)
    print("installers checked: %d, failures: %d" % (len(files), len(failures)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
