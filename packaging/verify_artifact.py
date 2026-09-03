#!/usr/bin/env python3
"""Assert a built artifact's payloads match the SHA-256 of the source files.

GH #11's root cause was invisible precisely because nothing checked this: an
installer can report success while quietly shipping (or keeping) the wrong
bytes. This is the release-gate half of that fix — run it AFTER build.py, on
the artifact you are about to publish, not just on a fresh build in the same
breath as the source.

Each format needs its own extraction tool (all four are cheap, read-only, and
never require root):
    rpm  -> rpm2cpio | cpio -idm   (both in the util-linux/cpio packages)
    deb  -> dpkg-deb -x            (dpkg-deb itself)
    msi  -> msiextract             (msitools; Linux-only tool, reads an MSI's
                                     cabinet without invoking Windows Installer)
    pkg  -> NOT verifiable here. pkgutil --expand-full is macOS-only, and this
            project has no reachable Mac (see CLAUDE.md). Prints a loud
            "SKIPPED, run pkgutil --expand-full by hand on a Mac" instead of
            silently passing — a skip must never look like a pass.

Usage:
    python3 verify_artifact.py --driver jdbc --format rpm --artifact out/smartwire-jdbc-0.1.0.rpm
    python3 verify_artifact.py --driver jdbc --format msi --artifact out/smartwire-jdbc-0.1.0.msi
"""
import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile

from manifest_loader import ManifestError, load_manifest

_REPO_ROOT = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.dirname(_REPO_ROOT)
_DEFAULT_MANIFEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "manifest.yaml")

# Windows payload dests are declared as "C:/Program Files/..." in the
# manifest (see renderers._WINDOWS_ROOT_PREFIX) but msiextract lays files out
# under PFiles64/<everything below Program Files> — confirmed empirically
# against a real built MSI (packaging/proof/transcripts/operational-audit.log).
_MSI_ROOT_PREFIX = "C:/Program Files/"


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _extract_rpm(artifact, workdir):
    # rpm2cpio writes the cpio archive to stdout; cpio -idm recreates the
    # full path structure (including the leading /) under cwd=workdir.
    cpio_path = os.path.join(workdir, "payload.cpio")
    with open(cpio_path, "wb") as out:
        subprocess.check_call(["rpm2cpio", artifact], stdout=out)
    subprocess.check_call(["cpio", "-idm", "--file", cpio_path], cwd=workdir,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.remove(cpio_path)
    return lambda dest: os.path.join(workdir, dest.lstrip("/"))


def _extract_deb(artifact, workdir):
    subprocess.check_call(["dpkg-deb", "-x", artifact, workdir])
    return lambda dest: os.path.join(workdir, dest.lstrip("/"))


def _extract_msi(artifact, workdir):
    if shutil.which("msiextract") is None:
        raise ManifestError(
            "msiextract not found (part of msitools) — install it to verify "
            "MSI payload hashes on Linux; see packaging/proof/transcripts/"
            "operational-audit.log for the exact command this project ran")
    subprocess.check_call(["msiextract", "--directory", workdir, artifact])

    def _resolve(dest):
        if not dest.startswith(_MSI_ROOT_PREFIX):
            raise ManifestError("MSI payload dest %r is not under %r" % (dest, _MSI_ROOT_PREFIX))
        relative = dest[len(_MSI_ROOT_PREFIX):]
        return os.path.join(workdir, "PFiles64", relative)
    return _resolve


def _extract_pkg(artifact, workdir):
    # macOS flat installer: `pkgutil --expand-full` unpacks the component
    # package(s), each carrying its files under <component>.pkg/Payload/. The
    # payload dest paths are absolute (/usr/local/...), rooted at Payload/.
    if shutil.which("pkgutil") is None:
        raise ManifestError(
            "pkgutil not found — .pkg payloads can only be verified on macOS. "
            "Run this on the Mac build host, or `pkgutil --expand-full` by hand.")
    expanded = os.path.join(workdir, "expanded")
    subprocess.check_call(["pkgutil", "--expand-full", artifact, expanded])
    payload_roots = []
    for root, dirs, _files in os.walk(expanded):
        if os.path.basename(root) == "Payload":
            payload_roots.append(root)

    def _resolve(dest):
        rel = dest.lstrip("/")
        for proot in payload_roots:
            candidate = os.path.join(proot, rel)
            if os.path.isfile(candidate):
                return candidate
        # Return a definitely-absent path so the caller reports it MISSING
        # rather than this raising.
        return os.path.join(payload_roots[0] if payload_roots else expanded, rel)
    return _resolve


_EXTRACTORS = {"rpm": _extract_rpm, "deb": _extract_deb, "msi": _extract_msi,
               "pkg": _extract_pkg}


def verify(driver_key, fmt, artifact_path, manifest_path=_DEFAULT_MANIFEST):
    """Returns (ok: bool, message: str). Never raises for a verification
    failure — only for a genuinely broken invocation (bad driver/format)."""
    drivers = load_manifest(manifest_path)
    if driver_key not in drivers:
        raise ManifestError("unknown driver %r" % driver_key)
    driver = drivers[driver_key]
    payloads = driver.payloads.get(fmt)
    if not payloads:
        raise ManifestError("driver %r has no payloads for format %r" % (driver_key, fmt))

    if fmt == "pkg" and shutil.which("pkgutil") is None:
        return (None, "SKIPPED (not FAILED) — .pkg payload hashes need "
                       "`pkgutil --expand-full`, which is macOS-only. Run this "
                       "on the Mac build host to verify (it is no longer a "
                       "hand step: _extract_pkg does it when pkgutil is present).")

    extractor = _EXTRACTORS.get(fmt)
    if extractor is None:
        raise ManifestError("no extractor implemented for format %r" % fmt)

    workdir = tempfile.mkdtemp(prefix="smartwire-verify-")
    try:
        resolve = extractor(artifact_path, workdir)
        mismatches = []
        missing = []
        for payload in payloads:
            source_path = os.path.join(_REPO_ROOT, payload.src)
            extracted_path = resolve(payload.dest)
            if not os.path.isfile(extracted_path):
                missing.append(payload.dest)
                continue
            source_hash = _sha256(source_path)
            extracted_hash = _sha256(extracted_path)
            if source_hash != extracted_hash:
                mismatches.append((payload.dest, source_hash, extracted_hash))
        if missing or mismatches:
            lines = ["payload verification FAILED for %s %s (%s):" % (driver_key, fmt, artifact_path)]
            for dest in missing:
                lines.append("  MISSING in artifact: %s" % dest)
            for dest, src_h, art_h in mismatches:
                lines.append("  HASH MISMATCH: %s\n    source:   %s\n    artifact: %s" % (dest, src_h, art_h))
            return (False, "\n".join(lines))
        return (True, "payload verification OK for %s %s: %d file(s) match the source "
                       "exactly." % (driver_key, fmt, len(payloads)))
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                  formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--driver", required=True)
    ap.add_argument("--format", dest="fmt", required=True, choices=["rpm", "deb", "msi", "pkg"])
    ap.add_argument("--artifact", required=True, help="path to the built artifact")
    ap.add_argument("--manifest", default=_DEFAULT_MANIFEST)
    args = ap.parse_args(argv)

    if not os.path.isfile(args.artifact):
        print("no such artifact: %s" % args.artifact, file=sys.stderr)
        return 2

    try:
        ok, message = verify(args.driver, args.fmt, args.artifact, args.manifest)
    except ManifestError as exc:
        print("verify error: %s" % exc, file=sys.stderr)
        return 2

    print(message)
    if ok is False:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
