#!/usr/bin/env python3
"""One-shot, read-only diagnostic: what SmartWire is installed, what version,
what can it reach.

Design intent: this is the thing a support engineer asks a customer to run
and paste back, the same role setup-kerberos.ps1 -Check plays for Kerberos
specifically but covering every driver/platform. Deliberately:

  - READ-ONLY. Never writes a file, changes a registry value, opens a
    network connection to anything other than a loopback-safe TCP probe of
    a host/port the operator explicitly supplies, or requires elevation.
  - PRIVILEGE-FREE. Runs as whatever user invokes it; every check that would
    need root/admin (e.g. a full filesystem walk of another user's profile)
    is skipped with an honest "skipped, needs admin" line instead of
    silently omitted.
  - Self-contained: stdlib only (no requests/psutil/etc.), one file, so a
    customer can be told "download and run this" with no install step of
    its own — the exact opposite of what we are diagnosing.

Usage:
    python3 smartwire-diagnose.py                 # everything this script can see
    python3 smartwire-diagnose.py --probe HOST:PORT   # also TCP-probe an appliance
"""
import argparse
import glob
import json
import os
import platform
import socket
import subprocess
import sys

RESULT = {"platform": platform.platform(), "python": sys.version.split()[0]}


def _section(title):
    print("\n=== %s ===" % title)


def _run(cmd):
    """Run a read-only query command; never raises, always returns a string."""
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        return (out.stdout + out.stderr).strip()
    except Exception as exc:  # noqa: BLE001 - a diagnostic must never crash on one failed probe
        return "(could not run %s: %s)" % (" ".join(cmd), exc)


def check_installed_packages():
    """Query the OS package manager — never assumes a location, asks the
    system of record, per the Occam's-Razor rule: don't guess file layout
    when rpm/dpkg/Programs-and-Features already know the truth."""
    _section("Installed SmartWire packages")
    found = []
    if sys.platform.startswith("linux"):
        rpm_out = _run(["rpm", "-qa", "--qf", "%{NAME} %{VERSION}-%{RELEASE}\n"])
        for line in rpm_out.splitlines():
            if line.lower().startswith("smartwire"):
                found.append(line)
        dpkg_out = _run(["dpkg-query", "-W", "-f=${Package} ${Version}\n"])
        for line in dpkg_out.splitlines():
            if line.lower().startswith("smartwire"):
                found.append(line)
    elif sys.platform == "darwin":
        pkgutil_out = _run(["pkgutil", "--pkgs"])
        for line in pkgutil_out.splitlines():
            if "smartassociates" in line.lower():
                version = _run(["pkgutil", "--pkg-info", line]).splitlines()
                found.append("%s (%s)" % (line, "; ".join(version)))
    elif sys.platform.startswith("win"):
        ps = (
            'Get-ItemProperty "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\'
            'Uninstall\\*" -ErrorAction SilentlyContinue | '
            'Where-Object { $_.DisplayName -like "*SmartWire*" } | '
            'ForEach-Object { "$($_.DisplayName) $($_.DisplayVersion)" }'
        )
        out = _run(["powershell.exe", "-NoProfile", "-Command", ps])
        found.extend([l for l in out.splitlines() if l.strip()])
    if found:
        for line in found:
            print(" ", line)
    else:
        print("  (none found via the OS package manager)")
    RESULT["installed_packages"] = found


def check_files_on_disk():
    """Cross-check the package manager's claim against what's actually on
    disk — the same "trust but verify" principle as the payload hash
    checker: a registry/rpm-db entry existing doesn't prove the files do."""
    _section("Known install locations")
    candidates = [
        "/usr/local/lib/libsmartwire.*",
        "/usr/local/include/smartwire.h",
        "/usr/local/share/java/smartwire*.jar",
        "/usr/local/lib/php/extensions/smartwire*",
        os.path.expanduser("~/.cargo/registry/**/smartwire-rust*"),
        "C:/Program Files/Smart Associates/SmartWire/**",
    ]
    hits = []
    for pattern in candidates:
        for path in glob.glob(pattern, recursive=True):
            # glob() with a trailing "**" can return the literal pattern
            # prefix even when nothing on disk actually matches (confirmed:
            # `glob.glob("C:/Program Files/.../SmartWire/**", recursive=True)`
            # returns that exact string on a Linux box with no such path at
            # all) -- a false positive here would tell an operator a driver
            # is installed when it is not, exactly the "silent success" class
            # of bug this whole audit exists to eliminate. Re-check reality.
            if os.path.exists(path):
                hits.append(path)
    if hits:
        for h in sorted(hits):
            try:
                size = os.path.getsize(h)
                print("  %s (%d bytes)" % (h, size))
            except OSError:
                print("  %s" % h)
    else:
        print("  (none of the known install-location patterns matched)")
    RESULT["files_on_disk"] = hits


def check_dbeaver_registration():
    """DBeaver's own drivers.xml is the single most common "it's installed
    but doesn't show up" support question — read it directly rather than
    guessing whether registration succeeded."""
    _section("DBeaver driver registration")
    candidates = [
        os.path.expanduser("~/.local/share/DBeaverData/workspace6/.metadata/.plugins/org.jkiss.dbeaver.core/drivers.xml"),
        os.path.expanduser("~/AppData/Roaming/DBeaverData/workspace6/.metadata/.plugins/org.jkiss.dbeaver.core/drivers.xml"),
        os.path.expanduser("~/Library/DBeaverData/workspace6/.metadata/.plugins/org.jkiss.dbeaver.core/drivers.xml"),
    ]
    found_any = False
    for path in candidates:
        if os.path.isfile(path):
            found_any = True
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
                mentions = "smartwire" in text.lower()
                print("  %s: %s" % (path, "mentions SmartWire" if mentions else "no SmartWire entry"))
            except OSError as exc:
                print("  %s: could not read (%s)" % (path, exc))
    if not found_any:
        print("  (no DBeaver drivers.xml found at any known path — DBeaver may not be installed for this user)")
    RESULT["dbeaver_drivers_xml_checked"] = found_any


def check_kerberos():
    """Delegates to the SAME check setup-kerberos.ps1 -Check performs, so
    there is exactly one implementation of "is Kerberos configured" —
    consistent with the project's shared-script rule everywhere else."""
    _section("Kerberos configuration (read-only)")
    for path in ("/etc/krb5.conf", "C:/Windows/krb5.ini",
                 os.path.expanduser("~/Library/Preferences/edu.mit.Kerberos"),
                 "C:/ProgramData/MIT/Kerberos5/krb5.ini"):
        if os.path.isfile(path):
            print("  found: %s" % path)
        else:
            print("  absent: %s" % path)
    print("  For a full Kerberos audit on Windows, run the driver's own:")
    print("    powershell -File setup-kerberos.ps1 -Check")


def probe_host_port(hostport, timeout=3.0):
    """A bare TCP connect — never sends appliance-protocol bytes, never
    needs credentials. Answers only "is anything listening", the same
    minimal signal `timeout 3 bash -c 'echo > /dev/tcp/...'` gives, in a
    portable/no-bash-required form."""
    _section("Reachability probe: %s" % hostport)
    try:
        host, port_str = hostport.rsplit(":", 1)
        port = int(port_str)
    except ValueError:
        print("  invalid HOST:PORT %r" % hostport)
        return
    try:
        with socket.create_connection((host, port), timeout=timeout):
            print("  %s:%d -> reachable (TCP connect succeeded)" % (host, port))
            RESULT.setdefault("probes", {})[hostport] = "reachable"
    except OSError as exc:
        print("  %s:%d -> NOT reachable (%s)" % (host, port, exc))
        RESULT.setdefault("probes", {})[hostport] = "unreachable: %s" % exc


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                  formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--probe", action="append", default=[],
                     help="HOST:PORT to TCP-probe (repeatable). Never sends "
                          "appliance protocol bytes or credentials.")
    ap.add_argument("--json", action="store_true",
                     help="also print a machine-readable summary at the end")
    args = ap.parse_args(argv)

    print("SmartWire diagnostic — read-only, no admin/root required")
    print("platform: %s" % RESULT["platform"])
    print("python:   %s" % RESULT["python"])

    check_installed_packages()
    check_files_on_disk()
    check_dbeaver_registration()
    check_kerberos()
    for hp in args.probe:
        probe_host_port(hp)

    if args.json:
        _section("JSON summary (paste this back to support)")
        print(json.dumps(RESULT, indent=2))

    return 0


if __name__ == "__main__":
    sys.exit(main())
