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
import html
import re
import stat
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


def _unsafe_member(name):
    """True for an archive member name that could leave the extract dir."""
    parts = name.replace("\\", "/").split("/")
    return name.startswith("/") or ".." in parts


def _extract_rpm(artifact, workdir):
    # rpm2cpio writes the cpio archive to stdout. Before extracting, list it:
    # a member with an absolute path, a ".." component, or a symlink type is
    # refused (#69: a crafted committed rpm must not write outside workdir on
    # the CI runner). cpio then runs with --no-absolute-filenames as well.
    cpio_path = workdir.rstrip("/") + ".cpio"   # beside, not inside, workdir
    with open(cpio_path, "wb") as out:
        subprocess.check_call(["rpm2cpio", artifact], stdout=out)
    try:
        listing = subprocess.check_output(["cpio", "-itv", "--quiet", "--file", cpio_path],
                                          stderr=subprocess.DEVNULL).decode("utf-8", "replace")
        names = subprocess.check_output(["cpio", "-it", "--quiet", "--file", cpio_path],
                                        stderr=subprocess.DEVNULL).decode("utf-8", "replace").splitlines()
        for line in listing.splitlines():
            if line[:1] not in ("-", "d"):
                raise ManifestError("rpm member is not a regular file or directory: %s" % line)
        for n in names:
            if _unsafe_member(n[2:] if n.startswith("./") else n):
                raise ManifestError("rpm member path leaves the extract directory: %s" % n)
        subprocess.check_call(["cpio", "-idm", "--no-absolute-filenames", "--quiet", "--file", cpio_path],
                              cwd=workdir, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    finally:
        os.remove(cpio_path)
    return lambda dest: os.path.join(workdir, dest.lstrip("/"))


def _extract_deb(artifact, workdir):
    # List first: refuse a symlink, device or other non-regular member, and a
    # path that leaves the extract dir (#69). dpkg-deb -x also refuses "..".
    listing = subprocess.check_output(["dpkg-deb", "-c", artifact]).decode("utf-8", "replace")
    for line in listing.splitlines():
        if line[:1] not in ("-", "d"):
            raise ManifestError("deb member is not a regular file or directory: %s" % line)
        member = line.split(None, 5)[-1]
        if ".." in member.split("/"):
            raise ManifestError("deb member path leaves the extract directory: %s" % member)
    subprocess.check_call(["dpkg-deb", "-x", artifact, workdir])
    return lambda dest: os.path.join(workdir, dest.lstrip("/"))


def _extract_msi(artifact, workdir):
    if shutil.which("msiextract") is None:
        raise ManifestError(
            "msiextract not found (part of msitools) — install it to verify "
            "MSI payload hashes on Linux; see packaging/proof/transcripts/"
            "operational-audit.log for the exact command this project ran")
    subprocess.check_call(["msiextract", "--directory", workdir, artifact], stdout=subprocess.DEVNULL)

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


# ---- #69: whole-package binding (files, scriptlets, custom actions) --------
#
# The payload check above only hashes the files manifest.yaml lists. A
# committed installer also carries files the builder stages outside the
# manifest (setup scripts, licence texts) and scripts that run as root or
# SYSTEM at install time. inspect() binds all of it: the extracted file set
# must equal what the builder ships, and every maintainer script or MSI custom
# action must equal what the builder generates. Expectations come from the
# same renderers and build.py functions the builder uses, never from copies.

_RPM_SCRIPT_TAGS = {"%pre": "PREIN", "%post": "POSTIN", "%preun": "PREUN",
                    "%postun": "POSTUN", "%pretrans": "PRETRANS",
                    "%posttrans": "POSTTRANS", "%verifyscript": "VERIFYSCRIPT"}
# MSI rows that WiX extensions add on their own (util:CloseApplication, the
# UI extension). They run code from the extensions' Binary rows, which are
# WiX toolset output and not repository source.
_WIX_EXTENSION_CA_SOURCES = {"Wix4UtilCA_X64", "WixUiCa_X64"}


def _rendered(driver, fmt):
    from renderers import render
    return render(driver, fmt)


def _rpm_expected(driver):
    from renderers import package_name
    spec = _rendered(driver, "rpm").replace("%{name}", package_name(driver))
    files = {}
    for m in re.finditer(r"^install\s+-D\s+-m\s+\d+\s+%\{_sourcedir\}/(\S+)\s+%\{buildroot\}(\S+)\s*$", spec, re.M):
        files[m.group(2)] = m.group(1)
    sections = set(_RPM_SCRIPT_TAGS) | {"%description", "%prep", "%build", "%install", "%check",
                                         "%clean", "%files", "%changelog", "%package", "%trigger",
                                         "%triggerin", "%triggerun", "%triggerpostun", "%filetriggerin"}
    scripts, current, body = {}, None, []
    for line in spec.splitlines() + ["%changelog"]:
        words = line.split()
        if words and words[0] in sections:
            if current is not None:
                scripts[_RPM_SCRIPT_TAGS[current]] = "\n".join(body).strip()
            current, body = (words[0] if words[0] in _RPM_SCRIPT_TAGS else None), []
        elif current is not None:
            body.append(line)
    return files, scripts


def _rpm_actual_scripts(artifact):
    out = {}
    for tag in _RPM_SCRIPT_TAGS.values():
        v = subprocess.check_output(["rpm", "-qp", "--nosignature", "--qf", "%%{%s}" % tag, artifact],
                                    stderr=subprocess.DEVNULL).decode("utf-8", "replace")
        if v.strip() != "(none)":
            out[tag] = v.strip()
    trig = subprocess.check_output(["rpm", "-qp", "--nosignature", "--triggers", artifact],
                                   stderr=subprocess.DEVNULL).decode("utf-8", "replace").strip()
    if trig:
        out["TRIGGERS"] = trig
    return out


def _deb_expected(driver, fmt):
    import build
    from renderers import package_name
    name = package_name(driver)
    files = {p.dest: p.src for p in driver.payloads[fmt]}
    for dest, src, _mode in build.deb_extra_files(name):
        files[dest] = src
    return files, build.deb_control_scripts(name)


def _deb_actual_scripts(artifact, workdir):
    ctrl = workdir.rstrip("/") + ".control"
    subprocess.check_call(["dpkg-deb", "-e", artifact, ctrl])
    try:
        out = {}
        for n in sorted(os.listdir(ctrl)):
            pth = os.path.join(ctrl, n)
            if not stat.S_ISREG(os.lstat(pth).st_mode):
                out[n] = None
                continue
            if n != "control":
                with open(pth, encoding="utf-8", errors="replace") as fh:
                    out[n] = fh.read()
        return out
    finally:
        shutil.rmtree(ctrl, ignore_errors=True)


def _msi_expected(driver):
    wxs = _rendered(driver, "msi")
    files = {}
    for m in re.finditer(r"<File\b[^>]*?\bName=\"([^\"]+)\"[^>]*?\bSource=\"([^\"]+)\"", wxs):
        files[m.group(1)] = html.unescape(m.group(2))
    actions = {}
    for m in re.finditer(r"<CustomAction\b(.*?)/>", wxs, re.S):
        attrs = dict(re.findall(r"(\w+)=(?:\"([^\"]*)\"|'([^']*)')", m.group(1)) and
                     [(k, a or b) for k, a, b in re.findall(r"(\w+)=(?:\"([^\"]*)\"|'([^']*)')", m.group(1))])
        actions[attrs["Id"]] = html.unescape(attrs.get("ExeCommand", ""))
    return files, actions


def _msi_actual_actions(artifact):
    if shutil.which("msiinfo") is None:
        raise ManifestError("msiinfo not found (part of msitools) -- needed to read the MSI CustomAction table")
    rows = subprocess.check_output(["msiinfo", "export", artifact, "CustomAction"]).decode("utf-8", "replace").splitlines()[3:]
    out, extension = {}, []
    for row in rows:
        if not row.strip():
            continue
        cols = row.split("\t")
        action, source, target = cols[0], cols[2] if len(cols) > 2 else "", cols[3] if len(cols) > 3 else ""
        if action.startswith("Wix") and source in _WIX_EXTENSION_CA_SOURCES:
            extension.append(action)
        else:
            out[action] = target
    return out, extension


def _walk_files(workdir):
    """All regular files under workdir as relative paths; a symlink, device,
    FIFO or socket is a failure (#69: payload resolution never follows links)."""
    files, bad = [], []
    for root, dirs, names in os.walk(workdir):
        for n in dirs + names:
            pth = os.path.join(root, n)
            mode = os.lstat(pth).st_mode
            rel = os.path.relpath(pth, workdir)
            if stat.S_ISDIR(mode):
                continue
            if stat.S_ISREG(mode):
                files.append(rel)
            else:
                bad.append(rel)
    return files, bad


def inspect(driver, fmt, artifact_path):
    """Extract the artifact and bind every shipped file and install-time script.

    Returns (failures, shipped) where shipped is a list of (dest, repo_src,
    sha256 of the extracted file). The caller decides how to compare each
    repo_src (git-tracked file, local build output, or UNVERIFIED).
    """
    failures, shipped = [], []
    workdir = tempfile.mkdtemp(prefix="smartwire-inspect-")
    try:
        _EXTRACTORS[fmt](artifact_path, workdir)
        actual, bad = _walk_files(workdir)
        failures += ["non-regular member in package: %s" % b for b in bad]
        if fmt in ("rpm", "deb"):
            files, scripts = (_rpm_expected(driver) if fmt == "rpm" else _deb_expected(driver, fmt))
            got = {"/" + a: a for a in actual}
            for extra in sorted(set(got) - set(files)):
                failures.append("file not produced by the builder: %s" % extra)
            for dest in sorted(files):
                if dest not in got:
                    failures.append("MISSING in artifact: %s" % dest)
                else:
                    shipped.append((dest, files[dest], _sha256(os.path.join(workdir, got[dest]))))
            have = _rpm_actual_scripts(artifact_path) if fmt == "rpm" else _deb_actual_scripts(artifact_path, workdir)
            for k in sorted(set(have) | set(scripts)):
                want, is_ = scripts.get(k), have.get(k)
                if fmt == "deb" and is_ is None and k in have:
                    failures.append("maintainer script %s is not a regular file" % k)
                elif want is None:
                    failures.append("install-time script %s not generated by the builder" % k)
                elif is_ is None:
                    failures.append("install-time script %s missing" % k)
                elif (is_.strip() if fmt == "rpm" else is_) != (want.strip() if fmt == "rpm" else want):
                    failures.append("install-time script %s differs from the builder output" % k)
        elif fmt == "msi":
            files, actions = _msi_expected(driver)
            names = {}
            for a in actual:
                names.setdefault(os.path.basename(a), []).append(a)
            for n in sorted(set(names) - set(files)):
                failures.append("file not produced by the builder: %s" % names[n][0])
            for n in sorted(files):
                if n not in names:
                    failures.append("MISSING in artifact: %s" % n)
                elif len(names[n]) > 1:
                    failures.append("file name shipped more than once: %s" % n)
                else:
                    shipped.append((names[n][0], files[n], _sha256(os.path.join(workdir, names[n][0]))))
            have, _ext = _msi_actual_actions(artifact_path)
            for k in sorted(set(have) | set(actions)):
                if k not in actions:
                    failures.append("custom action %s not generated by the builder" % k)
                elif k not in have:
                    failures.append("custom action %s missing" % k)
                elif have[k] != actions[k]:
                    failures.append("custom action %s command differs from the builder output" % k)
        else:
            raise ManifestError("inspect() does not support format %r" % fmt)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    return failures, shipped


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
        problems = []
        if fmt in ("rpm", "deb", "msi"):
            # #69: bind the whole package, not only the manifest payloads. On a
            # build host every staged source is present, so each shipped file
            # is compared with its source on disk as well.
            problems, shipped = inspect(driver, fmt, artifact_path)
            for dest, src, h in shipped:
                if _sha256(os.path.join(_REPO_ROOT, src)) != h:
                    problems.append("shipped file %s differs from %s" % (dest, src))
        if missing or mismatches or problems:
            lines = ["payload verification FAILED for %s %s (%s):" % (driver_key, fmt, artifact_path)]
            for pr in problems:
                lines.append("  " + pr)
            for dest in missing:
                lines.append("  MISSING in artifact: %s" % dest)
            for dest, src_h, art_h in mismatches:
                lines.append("  HASH MISMATCH: %s\n    source:   %s\n    artifact: %s" % (dest, src_h, art_h))
            return (False, "\n".join(lines))
        return (True, "payload verification OK for %s %s: %d file(s) match the source "
                       "exactly%s." % (driver_key, fmt, len(payloads),
                                       "; whole package and install-time scripts match the builder"
                                       if fmt in ("rpm", "deb", "msi") else ""))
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
