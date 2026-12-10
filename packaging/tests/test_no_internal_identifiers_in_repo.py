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
    # Short names, so a bare short host name (no domain, no "dev3" prefix) is caught too.
    fqdn_host = "maj" + "nz"                         # appliance hostname token (7.2)
    fqdn_host2 = "maj" + "cp4d"                      # appliance hostname token (11.2)
    krb_principal = "TEST" + "UJEMY"                 # Kerberos test principal
    build_host = "pg" + "server"                     # build-host name
    lab_octet_a = "10" + r"\.102\.0\."                # lab subnet A prefix
    lab_octet_b = "10" + r"\.109\.0\."                # lab subnet B prefix
    # Lab test database and lab test user (#269). Word-boundary rules keep the
    # env var names (for example NPS_<user>_PASS) from matching.
    lab_db = "SW" + "TEST"                           # lab test database
    lab_user = "SW" + "PW"                           # lab password-login user
    word = r"(?<![A-Za-z0-9_])(?:%s|%s)(?![A-Za-z0-9_])" % (lab_db, lab_user)
    parts = [
        word,
        re.escape(realm),
        re.escape(fqdn_host),
        re.escape(fqdn_host2),
        re.escape(krb_principal),
        re.escape(build_host),
        lab_octet_a + r"\d+",
        lab_octet_b + r"\d+",
    ]
    return re.compile("(?i)(?:" + "|".join(parts) + ")")


# Files that still hold the lab database or user name (#269). The list may
# only shrink: a new file with a lab name fails the gate, and a listed file
# that is clean again must leave the list. Each driver batch removes its files.
BASELINE = os.path.join(os.path.dirname(__file__), "identifier_gate_baseline.txt")


def _baseline():
    with open(BASELINE, encoding="utf-8") as handle:
        return {l.strip() for l in handle if l.strip() and not l.startswith("#")}


def _tracked_files():
    out = subprocess.run(
        ["git", "ls-files"], cwd=REPO_ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return [line for line in out.splitlines() if line and not line.startswith("installers/")]


def _offenders():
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
        # Skip obvious binaries: a false positive on random bytes in a
        # compiled artifact would make this test flaky and untrustworthy.
        if b"\x00" in data[:4096]:
            continue
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if forbidden.search(text):
            offenders.append(rel_path)
    return offenders


def test_no_internal_lab_identifiers_outside_installers():
    new = sorted(set(_offenders()) - _baseline())
    assert not new, (
        "these tracked files contain an internal lab identifier (realm, "
        "appliance host name or address, Kerberos test principal, lab test "
        "database or lab test user) outside installers/: %s. Read the value "
        "from SMARTWIRE_TEST_HOSTS / SMARTWIRE_TEST_DB / SMARTWIRE_TEST_USER "
        "or use a placeholder. Do not add the file to the baseline."
        % ", ".join(new)
    )


def test_baseline_only_lists_files_that_still_offend():
    stale = sorted(_baseline() - set(_offenders()))
    assert not stale, (
        "these files are clean now: remove them from "
        "identifier_gate_baseline.txt so the gate guards them: %s" % ", ".join(stale)
    )


def test_gate_pattern_fires_on_each_kind_of_name():
    forbidden = _forbidden_pattern()
    lab_db = "SW" + "TEST"
    lab_user = "sw" + "pw"
    short_host = "maj" + "nz"
    for text in (
        'dbname=%s user=x' % lab_db,
        "jdbc:smartwire://h:5480/%s" % lab_db,
        "user %s" % lab_user,
        "comment: runs on %s and more" % short_host,
    ):
        assert forbidden.search(text), text
    # Names that only contain a lab token as part of a longer word must not match.
    for text in ("NPS_" + "SW" + "PW" + "_PASS", "SW" + "TESTING_x", "x" + "SW" + "TEST"):
        assert not forbidden.search(text), text
