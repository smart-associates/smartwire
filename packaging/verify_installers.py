#!/usr/bin/env python3
"""Check every committed installer in installers/ against the repository (#58).

1. installers/SHA256SUMS must list exactly the installer files, and each hash
   must be correct.
2. For each rpm, deb and msi, verify_artifact.inspect() extracts the package
   (listing it first and refusing absolute paths, ".." and symlinks), and
   fails on any file the builder does not ship, on any missing file, and on
   any install-time script (rpm scriptlets, deb maintainer scripts, MSI
   custom actions) that differs from what build.py and the templates
   generate (#69). Every shipped file whose source is
   tracked in git (the JDBC jar, the C header, the PHP binding) must equal the
   committed file byte for byte. check_jdbc_jar.py binds the jar to src/, so
   this gives source -> committed file -> shipped installer.
3. A payload whose source is a build output that is not in git (the C and
   Rust libraries, the Windows cross-builds, the .NET assembly) cannot be
   compared with source here. Every installer that ships the same source
   file must ship the same bytes, so one substituted copy is a failure.
   When the build output exists on this machine and this machine builds
   that format (a build host), the installer copy must equal it. Otherwise
   (#92) the installer copy must equal the pin in native-outputs.json: the
   section of the build platform ("linux" for rpm, deb and msi, "darwin"
   for pkg), or the "portable" section for an output that is the same on
   every platform (the .NET assembly). A missing pin and a wrong pin are
   failures in every mode, so CI fails closed without --strict.
   update_native_pins.py writes the pins on the build host at each rebuild.
   --strict still turns any remaining UNVERIFIED result into a failure.
   Any other check that cannot run (an unreadable rpm tag, an unreadable
   package) is a failure in every mode.
4. An installer whose manifest entry has no payloads, or in which no payload
   was checked, is a failure.

A .pkg is read in pure Python (verify_artifact.read_pkg: xar, gzip cpio), so
it is checked on every host like the other formats (#82): payload, Scripts,
PackageInfo and Distribution. No .pkg is ever SKIPPED.

Exit status: 0 all checks pass, 1 any failure, 2 bad invocation.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from manifest_loader import load_manifest  # noqa: E402
from manifest_loader import ManifestError  # noqa: E402
from verify_artifact import _DEFAULT_MANIFEST, UNVERIFIED_PREFIX, inspect  # noqa: E402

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


def tracked_files():
    out = subprocess.check_output(["git", "-C", REPO, "ls-files", "-z"])
    return set(p for p in out.decode("utf-8").split("\0") if p)


def check_sums(installers_dir, files, failures):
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


# Native build outputs come from the host that builds each format: rpm, deb
# and the msi payloads on Linux, .pkg on the Mac. The same manifest src path
# (for example libsmartwire.a) holds different native bytes on each host, so
# build outputs are grouped and compared per build platform.
_BUILD_PLATFORM = {"rpm": "linux", "deb": "linux", "msi": "linux", "pkg": "darwin"}


NATIVE_PINS = os.path.join(REPO, "packaging", "native-outputs.json")


PORTABLE = "portable"


def load_native_pins(path=NATIVE_PINS):
    """{platform: {src: sha256}} recorded from the native build host, plus
    the "portable" section. A missing file gives no pins, so every build
    output without a local copy then fails (#92)."""
    try:
        with open(path) as f:
            return {k: v for k, v in json.load(f).items() if not k.startswith("_")}
    except FileNotFoundError:
        return {}


def pin_platform(src, fmt, pins):
    """The pin section for a build output: "portable" when it is pinned
    there, otherwise the build platform of the format."""
    return PORTABLE if src in pins.get(PORTABLE, {}) else _BUILD_PLATFORM[fmt]


def local_output(src):
    """The build output on this machine, or None. Its own function so a
    test can simulate a host without build outputs (the CI runner)."""
    p = os.path.join(REPO, src)
    return p if os.path.isfile(p) else None


def build_output_mismatches(untracked_seen):
    """untracked_seen: {manifest src: {sha256: [installer names]}}. A build
    output shipped with two different hashes is a failure."""
    return ["build output %s differs between installers: %s"
            % (src, "; ".join("%s: %s" % (h[:12], ", ".join(n)) for h, n in sorted(by_hash.items())))
            for src, by_hash in sorted(untracked_seen.items()) if len(by_hash) > 1]


def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("installers_dir", nargs="?", default=INSTALLERS)
    ap.add_argument("--strict", action="store_true",
                    help="fail on any build output that cannot be compared (build hosts)")
    args = ap.parse_args(argv)
    installers_dir = args.installers_dir
    failures = []
    unverified = []
    pins = load_native_pins()
    host = "darwin" if sys.platform == "darwin" else "linux" if sys.platform.startswith("linux") else None
    files = sorted(f for f in os.listdir(installers_dir)
                   if os.path.splitext(f)[1] in (".rpm", ".deb", ".msi", ".pkg"))
    if not files:
        print("no installers found in %s" % installers_dir, file=sys.stderr)
        return 2
    check_sums(installers_dir, files, failures)

    drivers = load_manifest(_DEFAULT_MANIFEST)
    tracked = tracked_files()
    untracked_seen = {}     # manifest src -> {sha256: [installer names]}
    for name in files:
        m = NAME.match(name)
        if not m:
            failures.append("unrecognised installer name: %s" % name)
            continue
        driver, fmt = m.group(1) or "libnz", m.group(2)
        payloads = drivers[driver].payloads.get(fmt) if driver in drivers else None
        if not payloads:
            failures.append("%s: manifest has no payloads for %s %s" % (name, driver, fmt))
            continue
        try:
            problems, shipped = inspect(drivers[driver], fmt, os.path.join(installers_dir, name))
        except (subprocess.CalledProcessError, OSError, ManifestError) as e:
            failures.append("%s: cannot extract (%s)" % (name, e))
            continue
        for pr in problems:
            if pr.startswith(UNVERIFIED_PREFIX):
                # #82: only an absent build output may stay UNVERIFIED without
                # --strict; any other check that could not run is a failure.
                failures.append("%s: check could not run: %s" % (name, pr[len(UNVERIFIED_PREFIX):]))
            else:
                failures.append("%s: %s" % (name, pr))
        n_git = n_build = 0
        for dest, src, h in shipped:
            if src in tracked:
                n_git += 1
                if h != sha256(os.path.join(REPO, src)):
                    failures.append("%s: %s differs from the committed %s" % (name, dest, src))
            else:
                n_build += 1
                section = pin_platform(src, fmt, pins)
                # A native output is grouped per build platform (the same src
                # holds different bytes on each host); a portable output (the
                # .NET assembly) must be the same in every installer.
                key = src if section == PORTABLE else "%s (%s build)" % (src, section)
                untracked_seen.setdefault(key, {}).setdefault(h, []).append(name)
                local = local_output(src)
                builds_here = section == PORTABLE or section == host
                if local is not None and builds_here:
                    if h != sha256(local):
                        failures.append("%s: %s differs from the local build output %s"
                                        % (name, dest, src))
                    continue
                # #92: no local build output (the CI runner) or another
                # platform's output: the pin decides. A missing pin fails.
                pin = pins.get(section, {}).get(src)
                if pin is None:
                    failures.append("%s: %s: build output %s has no %r pin in %s; "
                                    "run update_native_pins.py on the build host"
                                    % (name, dest, src, section, os.path.basename(NATIVE_PINS)))
                elif h != pin:
                    failures.append("%s: %s differs from the pinned %s build output %s"
                                    % (name, dest, section, src))
        if n_git + n_build == 0:
            failures.append("%s: no payload checked" % name)
        print("%s: %d file(s) equal to git, %d build output(s) not in git, scripts %s"
              % (name, n_git, n_build, "checked" if not problems else "FAILED"))

    failures += build_output_mismatches(untracked_seen)

    for line in unverified:
        print("UNVERIFIED " + line, file=sys.stderr)
    if args.strict:
        failures += ["UNVERIFIED in --strict mode: " + u for u in unverified]
    for line in failures:
        print("FAIL " + line, file=sys.stderr)
    print("installers checked: %d, failures: %d, unverified: %d"
          % (len(files), len(failures), len(unverified)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
