"""Repo-wide regression gate: no internal lab identifier may be committed
outside installers/ (which ships only vetted, already-clean binaries).

Found live: a lab realm name, appliance FQDN/addresses, and a Kerberos test
principal had leaked into docs, SKILL.md files, and driver E2E test
harnesses across the smartwire-drivers tree. Those were swept and the E2E
harnesses were converted to read appliance hosts from the SMARTWIRE_TEST_HOSTS
/ SMARTWIRE_TEST_KRB_HOST environment variables instead of hardcoding an
address. This test is the tripwire that keeps it from creeping back in.

The forbidden tokens are assembled from parts at runtime (never written as a
literal in this file) — a test that hardcodes the secret it's supposed to
catch defeats its own purpose. Same technique used by
test_manifest_loader.py::test_built_artifacts_contain_no_internal_identifiers,
which scans built .rpm/.deb artifacts the same way; this test scans the
tracked source tree instead.
"""
import os
import re
import subprocess

import pytest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir, os.pardir))


def _forbidden_pattern():
    # Character-class / concatenation tricks so grepping this file for the
    # real value comes up empty, while the assembled regex still matches it.
    realm = "MT" + "S" + "24"                        # AD realm token
    fqdn_host = "dev3" + "majnz"                     # appliance hostname token (7.2)
    fqdn_host2 = "dev3" + "majcp4d"                  # appliance hostname token (11.2)
    krb_principal = "TEST" + "UJEMY"                 # Kerberos test principal
    build_host = "pg" + "server"                     # build-host name
    lab_octet_a = "10" + r"\.102\.0\."                # lab subnet A prefix
    lab_octet_b = "10" + r"\.109\.0\."                # lab subnet B prefix
    parts = [
        re.escape(realm),
        re.escape(fqdn_host),
        re.escape(fqdn_host2),
        re.escape(krb_principal),
        re.escape(build_host),
        lab_octet_a + r"\d+",
        lab_octet_b + r"\d+",
    ]
    return re.compile("(?i)(?:" + "|".join(parts) + ")")


def _tracked_files():
    out = subprocess.run(
        ["git", "ls-files"], cwd=REPO_ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return [line for line in out.splitlines() if line and not line.startswith("installers/")]


def test_no_internal_lab_identifiers_outside_installers():
    forbidden = _forbidden_pattern()
    offenders = []
    for rel_path in _tracked_files():
        full_path = os.path.join(REPO_ROOT, rel_path)
        if not os.path.isfile(full_path):
            continue
        try:
            with open(full_path, "rb") as handle:
                data = handle.read()
        except OSError:
            continue
        # Skip obvious binaries — a false positive on random bytes in a
        # compiled artifact would make this test flaky and untrustworthy.
        if b"\x00" in data[:4096]:
            continue
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if forbidden.search(text):
            offenders.append(rel_path)
    assert not offenders, (
        "these tracked files contain an internal lab identifier (realm, "
        "appliance FQDN/address, or Kerberos test principal) outside "
        "installers/: %s. Replace with the documented placeholders (see "
        "SMART.LAB / <appliance-ip> / SMARTWIRE_TEST_HOSTS conventions) "
        "before committing." % ", ".join(offenders)
    )
