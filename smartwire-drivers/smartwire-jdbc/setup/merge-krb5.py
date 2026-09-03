#!/usr/bin/env python3
"""Surgical merge of SmartWire's Kerberos defaults into an EXISTING
krb5.conf/krb5.ini, called by setup-kerberos.sh/.ps1 when a config file is
already present.

WHY a merge instead of "leave it alone" (the original, too-blunt rule): a
machine can have a krb5.conf that is scoped to a different realm, or is
missing exactly the settings this driver needs, and skipping entirely left
the driver broken on precisely the machines that looked most "already
configured". The fix must still never overwrite anything the admin already
chose -- concatenating our stanza onto the end would duplicate section
headers ([libdefaults] twice, etc), which MIT's parser tolerates with
merge-ish semantics but Java's does not behave identically on, producing
unpredictable, hard-to-diagnose breakage. So: add only what is ABSENT,
never touch a key/section/value/comment/ordering that already exists, and
report every place we found a conflicting value instead of resolving it
ourselves.

Exit codes: 0 = handled cleanly (created/merged/no-op). 1 = the merge could
not be safely completed (I/O error, or the merged result failed to
re-validate) -- in that case NOTHING was written to the real target; the
caller falls back to the IT-admin handoff document.

Machine-readable report on stdout, one directive per line, for the calling
shell/PowerShell script to fold into its own messages and the handoff doc:
  RESULT=created|merged|nochange|error:<message>
  BACKUP=<path>                  (only present when an existing file was modified)
  ADDED=<description>            (one per key/stanza we inserted)
  CONFLICT=<key>|<ours>|<theirs>|<why>   (one per pre-existing, differing value)
"""
import datetime
import os
import re
import sys

# The six [libdefaults] keys this driver cares about, with the value we would
# choose and a one-line reason -- used both to decide what's missing and to
# explain a conflict in the admin-facing report.
_LIBDEFAULTS_KEYS = [
    ("default_realm", None,  # filled in with the discovered realm at call time
     "identifies which realm Java should authenticate against by default"),
    ("dns_lookup_realm", "true",
     "lets the client discover the realm via DNS SRV records instead of a hardcoded value"),
    ("dns_lookup_kdc", "true",
     "lets the client discover KDCs via DNS SRV records (_kerberos._tcp.<realm>) instead of a hardcoded address"),
    ("rdns", "false",
     "without this, the client canonicalises the target host via reverse DNS and builds the WRONG service principal, producing \"Server not found in Kerberos database\""),
    ("udp_preference_limit", "1",
     "an AS-REP carrying an AD PAC (Privilege Attribute Certificate) exceeds the usual UDP datagram limit and truncates silently over UDP, appearing as a misleading preauth error"),
    ("forwardable", "true",
     "lets the ticket be forwarded to another host/service on the user's behalf"),
]

_SECTION_RE = re.compile(r"^\s*\[([A-Za-z0-9_]+)\]\s*$")
_KEY_RE = re.compile(r"^\s*([A-Za-z0-9_]+)\s*=\s*(.*?)\s*$")
_ADDED_TAG = "# added by the SmartWire installer"


def _find_sections(lines):
    """Return {name.lower(): (start_idx, end_idx)} -- end_idx exclusive,
    start_idx is the section HEADER line itself."""
    sections = {}
    current = None
    start = None
    for i, line in enumerate(lines):
        m = _SECTION_RE.match(line)
        if m:
            if current is not None:
                sections[current] = (start, i)
            current = m.group(1).lower()
            start = i
    if current is not None:
        sections[current] = (start, len(lines))
    return sections


def _existing_keys(lines, start, end):
    """key(lowercased) -> (raw_value, line_index) within a section's line
    range, skipping comments and the header line itself."""
    keys = {}
    for i in range(start + 1, end):
        line = lines[i]
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped.startswith(";"):
            continue
        m = _KEY_RE.match(line)
        if m:
            value = m.group(2)
            # Strip a trailing inline comment (e.g. our own "# added by the
            # SmartWire installer" tag) before recording the value -- without
            # this, re-auditing a line we JUST added compares "false  #
            # added..." against "false" and wrongly reports our own addition
            # as a conflicting/wrong value.
            value = re.split(r"\s+#", value, maxsplit=1)[0].strip()
            keys[m.group(1).lower()] = (value, i)
    return keys


def merge(existing_text, realm, domain_lower):
    """Returns (new_text_or_None, added, conflicts, changed).

    new_text_or_None is None when nothing needed to change (idempotent
    no-op) -- the caller must not touch the file on disk in that case, so a
    second run never even takes a fresh backup.
    """
    lines = existing_text.splitlines(keepends=True)
    if lines and not lines[-1].endswith("\n"):
        lines[-1] = lines[-1] + "\n"

    added = []
    conflicts = []
    sections = _find_sections(lines)

    wanted = list(_LIBDEFAULTS_KEYS)
    wanted[0] = ("default_realm", realm, wanted[0][2])

    # ---- [libdefaults] ------------------------------------------------
    insertions = []  # (index_to_insert_after, [new_lines])
    if "libdefaults" in sections:
        start, end = sections["libdefaults"]
        existing = _existing_keys(lines, start, end)
        to_add = []
        for key, want_value, reason in wanted:
            if key in existing:
                have_value, _ = existing[key]
                # Case-insensitive compare for the boolean-ish keys; exact
                # string is fine for default_realm/udp_preference_limit.
                if have_value.strip().lower() != str(want_value).strip().lower():
                    conflicts.append((key, want_value, have_value, reason))
                # Present (whether matching or conflicting) -- never touched.
                continue
            to_add.append("    %s = %s  %s\n" % (key, want_value, _ADDED_TAG))
            added.append("[libdefaults] %s = %s" % (key, want_value))
        if to_add:
            insertions.append((start, to_add))
    else:
        block = ["[libdefaults]\n"] + [
            "    %s = %s  %s\n" % (key, value, _ADDED_TAG) for key, value, _ in wanted
        ]
        # A brand-new section goes at the very top: guaranteed not to land
        # inside/adjacent to any existing section, so it cannot be mistaken
        # for a continuation of one.
        insertions.append((-1, block))
        added.append("[libdefaults] section (did not exist)")

    # New sections that don't exist yet are collected into ONE combined
    # end-of-file block (rather than two separate insertions at the same
    # index) so their relative order stays [realms] then [domain_realm] --
    # two insertions sharing an insertion point would otherwise interleave
    # unpredictably once the bottom-up apply loop below runs.
    eof_block = []

    # ---- [realms] -------------------------------------------------------
    stanza = [
        "    %s = {\n" % realm,
        "        # added by the SmartWire installer -- kdc/admin_server are\n"
        "        # discovered via DNS SRV records (dns_lookup_kdc=true), so\n"
        "        # none are listed explicitly here.\n",
        "    }\n",
    ]
    if "realms" in sections:
        start, end = sections["realms"]
        realm_stanza_re = re.compile(r"^\s*%s\s*=\s*\{" % re.escape(realm))
        has_stanza = any(realm_stanza_re.match(lines[i]) for i in range(start + 1, end))
        if not has_stanza:
            insertions.append((start, stanza))
            added.append("[realms] %s stanza" % realm)
    else:
        eof_block += ["\n", "[realms]\n"] + stanza
        added.append("[realms] section with %s stanza" % realm)

    # ---- [domain_realm] --------------------------------------------------
    domain_lines = [
        "    .%s = %s  %s\n" % (domain_lower, realm, _ADDED_TAG),
        "    %s = %s  %s\n" % (domain_lower, realm, _ADDED_TAG),
    ]
    if "domain_realm" in sections:
        start, end = sections["domain_realm"]
        has_domain = any(
            re.match(r"^\s*\.?%s\s*=" % re.escape(domain_lower), lines[i])
            for i in range(start + 1, end)
        )
        if not has_domain:
            insertions.append((start, domain_lines))
            added.append("[domain_realm] %s mapping" % domain_lower)
    else:
        eof_block += ["\n", "[domain_realm]\n"] + domain_lines
        added.append("[domain_realm] section with %s mapping" % domain_lower)

    if eof_block:
        insertions.append((len(lines) - 1, eof_block))

    if not added:
        return None, [], conflicts, False

    # Apply insertions from the BOTTOM up so earlier indices stay valid as
    # the line list grows.
    for idx, new_lines in sorted(insertions, key=lambda t: t[0], reverse=True):
        lines[idx + 1:idx + 1] = new_lines

    return "".join(lines), added, conflicts, True


def _revalidate(text):
    """Re-parse the merged text the way a real client would notice trouble:
    every section header well-formed, every {..} in [realms] balanced. Not a
    full grammar -- just the failure modes a bad insertion could realistically
    cause, mirroring the re-parse gate the drivers.xml editors use."""
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and not _SECTION_RE.match(line):
            return False, "malformed section header: %r" % stripped
    if text.count("{") != text.count("}"):
        return False, "unbalanced { } (likely in a [realms] stanza)"
    return True, None


def audit(text, realm, has_dns_srv, checked_dns_srv, has_bom=False):
    """Named findings for `--check` / the merge path's own reporting.

    Each finding is (severity, code, headline, detail) where severity is one
    of BLOCKER/WARNING/INFO. `has_dns_srv`/`checked_dns_srv` let the caller
    (which actually performs the DNS lookup -- this function stays a pure
    text-in, text-out parser) tell us whether SRV discovery was verified to
    work, failed, or simply wasn't checked (no dig/host/nslookup available).
    """
    findings = []
    if has_bom:
        findings.append((
            "BLOCKER", "utf8-bom",
            "The config file starts with a UTF-8 byte-order mark (BOM).",
            "Consequence: the parser fails on line 1 -- both MIT's and Java's "
            "Kerberos config readers reject a BOM ahead of the first section "
            "header (the identical bug class this project shipped once "
            "already, in a different file, drivers.xml). Fix: re-save the "
            "file as UTF-8 WITHOUT a byte-order mark."))
    lines = text.splitlines()
    sections = _find_sections([l + "\n" for l in lines])
    libdefaults = {}
    if "libdefaults" in sections:
        start, end = sections["libdefaults"]
        libdefaults = _existing_keys([l + "\n" for l in lines], start, end)

    if "default_realm" not in libdefaults:
        findings.append((
            "BLOCKER", "no-default-realm",
            "No default_realm set in [libdefaults].",
            "Expected: default_realm = <YOUR-REALM> (we would use %s). "
            "Consequence: the JDBC/Java driver reports \"No Kerberos ticket "
            "found\" and JGSS reports \"Unable to obtain Principal Name for "
            "authentication\", even while `klist` shows plenty of healthy "
            "tickets -- this is deeply counter-intuitive but expected: "
            "Windows' own klist works without a config file because the LSA "
            "gets realm/KDC data from the domain join, while Java's Kerberos "
            "implementation has no equivalent and cannot resolve a realm "
            "without this file. Fix: add default_realm to [libdefaults]." % realm))

    if "rdns" in libdefaults:
        value = libdefaults["rdns"][0].strip().lower()
        if value != "false":
            findings.append((
                "WARNING", "rdns-not-false",
                "rdns is set to '%s' (recommended: false)." % libdefaults["rdns"][0],
                "Consequence: the client canonicalises the target host via "
                "reverse DNS and can build the WRONG service principal, "
                "producing \"Server not found in Kerberos database\" against "
                "a perfectly reachable KDC. Fix: set rdns = false in "
                "[libdefaults] (we have NOT changed this for you -- your "
                "existing value is kept per the no-overwrite rule)."))
    else:
        findings.append((
            "WARNING", "rdns-unset",
            "rdns is not set in [libdefaults] (implementation default may not be false).",
            "Same consequence as rdns being explicitly true: possible "
            "\"Server not found in Kerberos database\" errors. Fix: add "
            "rdns = false."))

    if "udp_preference_limit" in libdefaults:
        value = libdefaults["udp_preference_limit"][0].strip()
        if value == "0":
            findings.append((
                "WARNING", "udp-preference-limit-zero",
                "udp_preference_limit is 0 (recommended: 1, to force TCP).",
                "Consequence: an AS-REP carrying an AD PAC (Privilege "
                "Attribute Certificate) exceeds the usual UDP datagram limit "
                "and is truncated silently, surfacing as an intermittent, "
                "misleading preauth error. Fix: set udp_preference_limit = 1 "
                "(we have NOT changed this for you -- your existing value is "
                "kept per the no-overwrite rule)."))
    else:
        findings.append((
            "WARNING", "udp-preference-limit-unset",
            "udp_preference_limit is not set in [libdefaults].",
            "Same consequence as it being 0: an AS-REP carrying an AD PAC "
            "can truncate silently over UDP. Fix: add "
            "udp_preference_limit = 1."))

    realm_stanza_present = False
    if realm and "realms" in sections:
        start, end = sections["realms"]
        realm_stanza_re = re.compile(r"^\s*%s\s*=\s*\{" % re.escape(realm))
        realm_stanza_present = any(
            realm_stanza_re.match(lines[i] + "\n") for i in range(start + 1, end)
            if i < len(lines)
        )
    if realm and not realm_stanza_present:
        if checked_dns_srv and not has_dns_srv:
            findings.append((
                "BLOCKER", "no-realm-no-dns-srv",
                "No [realms] stanza for %s, AND DNS SRV records for "
                "_kerberos._tcp.%s could not be resolved." % (realm, realm.lower()),
                "Consequence: \"Cannot find KDC for realm\" -- KDC discovery "
                "normally comes from DNS SRV records (dns_lookup_kdc=true), "
                "so a missing [realms] stanza is only a problem when that "
                "DNS discovery ALSO fails, which is the case here. Fix: "
                "either get DNS SRV lookups working for this domain, or add "
                "an explicit [realms] %s = { kdc = ... } stanza." % realm))
        elif not checked_dns_srv:
            findings.append((
                "INFO", "no-realm-stanza-dns-unchecked",
                "No [realms] stanza for %s (DNS SRV discovery not verified "
                "on this run -- no dig/host/nslookup available)." % realm,
                "Not necessarily a problem: dns_lookup_kdc=true normally "
                "makes an explicit stanza unnecessary. Fix (only if KDC "
                "discovery turns out not to work): add an explicit [realms] "
                "stanza, or verify DNS SRV records for _kerberos._tcp.%s "
                "resolve from this machine." % realm.lower()))
    return findings


def main(argv):
    check_only = "--check" in argv
    argv = [a for a in argv if a != "--check"]
    if len(argv) != 4:
        sys.stderr.write("usage: merge-krb5.py <target> <realm> <domain_lower> <tmp_path> [--check]\n")
        return 1
    target, realm, domain_lower, tmp_path = argv
    # The realm/domain reach this script from DNS/DHCP-derived discovery and
    # from a user-supplied --realm flag, and are written into a root-owned
    # krb5.conf. A newline (or an ini-special character) in either would
    # inject arbitrary configuration directives. Enforce hostname shape.
    import re as _re
    for label, value in (("realm", realm), ("domain", domain_lower)):
        if not _re.match(r"^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$", value):
            sys.stderr.write("merge-krb5.py: refusing %s %r: must be a plain "
                             "DNS-style name (injection guard)\n" % (label, value))
            return 2

    if check_only and not os.path.exists(target):
        # --check against a machine with no config file yet is a legitimate,
        # common case (e.g. auditing before the driver is even installed) --
        # audit() on empty text correctly reports "no default_realm" etc.
        # rather than this being treated as an error.
        raw = b""
    else:
        try:
            with open(target, "rb") as fh:
                raw = fh.read()
        except OSError as exc:
            print("RESULT=error:cannot read %s: %s" % (target, exc))
            return 1
    has_bom = raw[:3] == b"\xef\xbb\xbf"
    existing_text = raw.decode("utf-8", errors="replace")

    # The shell/PowerShell wrapper performs the actual DNS SRV lookup (it has
    # dig/host/nslookup, this script deliberately doesn't shell out) and
    # reports the outcome via environment variables, so audit() stays a pure
    # text-in function that is trivial to unit-test without a network.
    dns_checked = os.environ.get("SMARTWIRE_DNS_SRV_CHECKED") == "1"
    dns_found = os.environ.get("SMARTWIRE_DNS_SRV_FOUND") == "1"

    if check_only:
        # --check changes NOTHING: audit only, using the merge() planner in
        # dry-run form purely to know what WOULD be added/conflict, plus the
        # audit() findings above for the fuller BLOCKER/WARNING/INFO report.
        _, added, conflicts, _ = merge(existing_text, realm, domain_lower)
        for a in added:
            print("WOULD_ADD=%s" % a)
        for key, want, have, reason in conflicts:
            print("CONFLICT=%s|%s|%s|%s" % (key, want, have, reason))
        for severity, code, headline, detail in audit(existing_text, realm, dns_found, dns_checked, has_bom):
            print("FINDING=%s|%s|%s|%s" % (severity, code, headline, detail))
        return 0

    try:
        new_text, added, conflicts, changed = merge(existing_text, realm, domain_lower)
    except Exception as exc:  # pragma: no cover - defensive, see docstring
        print("RESULT=error:merge failed: %s" % exc)
        return 1

    if not changed:
        print("RESULT=nochange")
        for key, want, have, reason in conflicts:
            print("CONFLICT=%s|%s|%s|%s" % (key, want, have, reason))
        for severity, code, headline, detail in audit(existing_text, realm, dns_found, dns_checked, has_bom):
            print("FINDING=%s|%s|%s|%s" % (severity, code, headline, detail))
        return 0

    ok, why = _revalidate(new_text)
    if not ok:
        print("RESULT=error:merged result failed re-validation: %s" % why)
        return 1

    with open(tmp_path, "w", encoding="utf-8", newline="") as fh:
        fh.write(new_text)

    with open(tmp_path, "rb") as fh:
        head = fh.read(3)
    if head == b"\xef\xbb\xbf":
        os.remove(tmp_path)
        print("RESULT=error:internal write produced a UTF-8 BOM")
        return 1

    # Re-parse the actual bytes on disk (not the in-memory string) before the
    # caller replaces the real file -- same discipline as the drivers.xml
    # editors' third verification gate.
    with open(tmp_path, "r", encoding="utf-8") as fh:
        reparsed = fh.read()
    ok, why = _revalidate(reparsed)
    if not ok:
        os.remove(tmp_path)
        print("RESULT=error:on-disk file failed re-validation: %s" % why)
        return 1

    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    backup = "%s.%s.bak" % (target, stamp)
    suffix = 1
    while os.path.exists(backup):
        backup = "%s.%s-%d.bak" % (target, stamp, suffix)
        suffix += 1
    with open(target, "rb") as src, open(backup, "wb") as dst:
        dst.write(src.read())
    os.replace(tmp_path, target)

    print("RESULT=merged")
    print("BACKUP=%s" % backup)
    for a in added:
        print("ADDED=%s" % a)
    for key, want, have, reason in conflicts:
        print("CONFLICT=%s|%s|%s|%s" % (key, want, have, reason))
    # Audit the POST-merge text: our own additions must never themselves
    # trigger a finding (they were chosen to be correct), so this only
    # surfaces conflicts we deliberately left alone and structural facts
    # (e.g. DNS SRV) unrelated to what we just added.
    for severity, code, headline, detail in audit(reparsed, realm, dns_found, dns_checked, False):
        print("FINDING=%s|%s|%s|%s" % (severity, code, headline, detail))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
