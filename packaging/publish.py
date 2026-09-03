#!/usr/bin/env python3
"""Stage built packages into the repo's top-level `installers/` directory.

Deliberately separate from build.py. `build.py` produces artifacts under its own
canonical name (`<package>-<version>.<ext>`), which is what the packaging tools
and the dependency metadata refer to. This step applies the *distribution* label
an end user sees when downloading, which is a different concern: someone picking
a file off a repo page or a release wants to know WHICH PLATFORM it is for before
they know what a "package name" is.

Naming (operator-specified):
    <platform>-<package>-<version>.<ext>
where platform is one of:
    windows | macos | redhat_fedora | ubuntu_debian

So `smartwire-jdbc-0.1.0.msi` is published as
`windows-smartwire-jdbc-0.1.0.msi`.

The installers live in a tracked top-level directory rather than a gitignored
build dir because a user on a locked-down machine — the exact audience for these
packages — cannot build them and may not be able to reach a release API either.
This mirrors how vendored wheels and the prebuilt web bundle are already shipped
in this organisation's repos.
"""
import argparse
import hashlib
import os
import shutil
import sys

from manifest_loader import FORMATS, ManifestError, load_manifest
from renderers import package_name

_PACKAGING_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.dirname(_PACKAGING_DIR)

# The download-facing platform label per package format. Two of these name two
# distro families on purpose: one .rpm serves RHEL and Fedora, one .deb serves
# Ubuntu and Debian, and saying so on the filename saves a support question.
PLATFORM_FOR_FORMAT = {
    "msi": "windows",
    "pkg": "macos",
    "rpm": "redhat_fedora",
    "deb": "ubuntu_debian",
}

# Formats whose artifact cannot be produced on Linux, so `publish` may legitimately
# find them missing here and must say so plainly rather than silently shipping an
# incomplete set: an MSI needs a Windows host (WiX is Windows-only) and a .pkg
# needs a Mac (pkgbuild/productbuild are macOS-only).
FOREIGN_BUILD_FORMATS = {"msi": "Windows", "pkg": "macOS"}


def published_name(driver, fmt):
    """The download-facing filename for one (driver, format) pair."""
    if fmt not in PLATFORM_FOR_FORMAT:
        raise ManifestError("no platform label defined for format %r" % fmt)
    return "%s-%s-%s.%s" % (PLATFORM_FOR_FORMAT[fmt], package_name(driver),
                            driver.version, fmt)


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", default=os.path.join(_PACKAGING_DIR, "out"),
                    help="directory holding artifacts built by build.py")
    ap.add_argument("--installers",
                    default=os.path.join(_REPO_ROOT, "installers"),
                    help="tracked directory to publish into")
    ap.add_argument("--manifest",
                    default=os.path.join(_PACKAGING_DIR, "manifest.yaml"))
    ap.add_argument("--prune", action="store_true",
                    help="remove published files that the manifest no longer "
                         "declares (a renamed package would otherwise leave its "
                         "old file behind, and users would keep downloading it)")
    args = ap.parse_args(argv)

    try:
        drivers = load_manifest(args.manifest)
    except ManifestError as exc:
        print("manifest error: %s" % exc, file=sys.stderr)
        return 2

    os.makedirs(args.installers, exist_ok=True)
    expected, published, missing = set(), [], []

    for key in sorted(drivers):
        driver = drivers[key]
        for fmt in FORMATS:
            if fmt in driver.unsupported or not driver.payloads.get(fmt):
                continue
            target_name = published_name(driver, fmt)
            expected.add(target_name)
            source = os.path.join(args.out, "%s-%s.%s"
                                  % (package_name(driver), driver.version, fmt))
            if not os.path.exists(source):
                missing.append((target_name, fmt))
                continue
            target = os.path.join(args.installers, target_name)
            shutil.copy2(source, target)
            published.append((target_name, os.path.getsize(target), _sha256(target)))

    # A checksums file next to the artifacts is the minimum integrity story for
    # UNSIGNED packages: a user who cannot verify a signature can at least verify
    # they downloaded what we built. Signing is tracked separately (issue #10).
    #
    # The file covers EVERY expected artifact currently present in the
    # installers directory, hashed from disk -- not only the ones this run
    # published. This command runs on each build host in turn (Linux for
    # rpm/deb, Windows for msi, a Mac for pkg), and writing only this run's
    # rows silently dropped every other host's artifacts from coverage: a
    # Linux publish left the msi/pkg files present but unverifiable.
    if published:
        covered = []
        for name in sorted(expected):
            path = os.path.join(args.installers, name)
            if os.path.exists(path):
                covered.append((name, _sha256(path)))
        sums_path = os.path.join(args.installers, "SHA256SUMS")
        with open(sums_path, "w") as handle:
            for name, digest in covered:
                handle.write("%s  %s\n" % (digest, name))

    for name, size, digest in sorted(published):
        print("published %-46s %9d B  %s" % (name, size, digest[:16]))

    for name, fmt in sorted(missing):
        where = FOREIGN_BUILD_FORMATS.get(fmt)
        if where:
            print("MISSING   %-46s (must be built on %s)" % (name, where),
                  file=sys.stderr)
        else:
            print("MISSING   %-46s (not built — run build.py)" % name,
                  file=sys.stderr)

    if args.prune:
        for existing in sorted(os.listdir(args.installers)):
            if existing in ("SHA256SUMS", "README.md"):
                continue
            if existing not in expected:
                os.remove(os.path.join(args.installers, existing))
                print("pruned    %s" % existing)

    # Missing foreign-built artifacts are reported but are not an error: this
    # command is expected to run on each build host in turn.
    print("\n%d published, %d missing" % (len(published), len(missing)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
