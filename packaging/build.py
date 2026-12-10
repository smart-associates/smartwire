#!/usr/bin/env python3
"""Build one driver package for one format.

Deliberately single-artifact: CI calls this once per matrix cell, so a failure
names exactly one (driver, format) pair instead of burying it in a batch. Use
--render-only to inspect generated control files on a machine that lacks the
packaging tool (notably .pkg, which can only be built on macOS).
"""
import argparse
import os
import shutil
import subprocess
import sys

from manifest_loader import DRIVERS, FORMATS, ManifestError, load_manifest
from renderers import package_name, release_build, render, setup_dir

_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Published in every rpm's BUILDHOST header, so it must not name a real machine.
BUILD_HOST = "build.smartassociates.invalid"

_DEFAULT_MANIFEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "manifest.yaml")


def _run(cmd, cwd=None):
    """Run a packaging tool, echoing it so CI logs are debuggable.

    `cmd` MUST be a list. No shell is used: install destinations contain
    spaces ("C:/Program Files/Smart Associates/...") which a shell would word-
    split, and list form also removes any chance of a manifest value being
    interpreted as a shell metacharacter.
    """
    if isinstance(cmd, str):
        raise TypeError("_run requires a list, not a shell string: %r" % cmd)
    print("+ %s" % " ".join(cmd), flush=True)
    subprocess.check_call(cmd, cwd=cwd or _REPO_ROOT)


def _run_build(shell_cmd):
    """Run a driver's build command from the manifest.

    These ARE shell strings by necessity — they are `make`/`cargo`/`mvn`
    invocations with flags and quoting that belong to the driver, not to us.
    The value comes from the repo-controlled manifest.yaml (reviewed in git,
    never from user input or a network source), which is what makes a shell
    acceptable here while _run refuses it.
    """
    print("+ %s" % shell_cmd, flush=True)
    subprocess.check_call(shell_cmd, shell=True, cwd=_REPO_ROOT)


def _verify_payloads_exist(driver, fmt):
    """Fail before invoking the packaging tool if a payload is missing.

    rpmbuild/dpkg-deb report a missing source file in a way that is hard to
    read, and a silently-absent payload is exactly the bug the payload
    assertion in the test suite exists to catch.
    """
    missing = []
    for p in driver.payloads[fmt]:
        if not os.path.exists(os.path.join(_REPO_ROOT, p.src)):
            missing.append(p.src)
    if missing:
        raise ManifestError(
            "driver %r format %r: payload source(s) not built: %s"
            % (driver.key, fmt, ", ".join(missing)))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--driver", choices=DRIVERS)
    ap.add_argument("--format", dest="fmt", choices=FORMATS)
    ap.add_argument("--manifest", default=_DEFAULT_MANIFEST)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(_DEFAULT_MANIFEST), "out"))
    ap.add_argument("--render-only", action="store_true",
                    help="print the generated control file and exit")
    ap.add_argument("--skip-build", action="store_true",
                    help="assume payloads are already built")
    ap.add_argument("--list", action="store_true",
                    help="list every (driver, format) pair and exit")
    args = ap.parse_args(argv)

    try:
        drivers = load_manifest(args.manifest)
    except ManifestError as exc:
        print("manifest error: %s" % exc, file=sys.stderr)
        return 2

    if args.list:
        # Every (driver, format) cell in the matrix is either buildable or
        # explicitly unsupported (with a reason) — never silently absent.
        # Printing both states here is what lets an operator audit the full
        # 5x4 matrix in one command instead of inferring gaps from an error.
        for key in DRIVERS:
            drv = drivers[key]
            for fmt in FORMATS:
                if fmt in drv.unsupported:
                    print("%s %s UNSUPPORTED: %s" % (key, fmt, drv.unsupported[fmt]))
                elif drv.payloads.get(fmt):
                    print("%s %s buildable" % (key, fmt))
                else:
                    print("%s %s NOT DECLARED" % (key, fmt))
        return 0

    if not args.driver or not args.fmt:
        ap.error("--driver and --format are required unless --list is given")

    driver = drivers[args.driver]
    try:
        control = render(driver, args.fmt)
    except ManifestError as exc:
        print("render error: %s" % exc, file=sys.stderr)
        return 2

    if args.render_only:
        print(control)
        return 0

    if not args.skip_build:
        _run_build(driver.build[args.fmt])

    try:
        _verify_payloads_exist(driver, args.fmt)
    except ManifestError as exc:
        print("payload error: %s" % exc, file=sys.stderr)
        return 2

    os.makedirs(args.out, exist_ok=True)
    handler = _HANDLERS[args.fmt]
    artifact = handler(driver, args.fmt, control, args.out)
    print("built %s" % artifact)
    return 0


def _build_rpm(driver, fmt, control, out_dir):
    """Build an .rpm with rpmbuild, sourcing payloads straight from the repo."""
    name = package_name(driver)
    top = os.path.join(out_dir, "rpmbuild")
    for sub in ("SPECS", "RPMS", "BUILD", "BUILDROOT", "SOURCES"):
        os.makedirs(os.path.join(top, sub), exist_ok=True)
    spec_path = os.path.join(top, "SPECS", "%s.spec" % name)
    with open(spec_path, "w", encoding="utf-8") as fh:
        fh.write(control)
    # _sourcedir points at the repo root so the spec's install lines can refer
    # to payloads by their repo-relative path — no tarball step needed.
    # rpmbuild stamps the BUILD MACHINE'S FQDN into the BUILDHOST header, which
    # leaks the internal hostname and domain of whatever box cut the release into
    # every artifact we publish. deb/msi/pkg have no equivalent field, so this is
    # rpm-specific and easy to miss. Pin it to a neutral, meaningful value.
    _run(["rpmbuild", "-bb",
          "--define", "_topdir %s" % top,
          "--define", "_sourcedir %s" % _REPO_ROOT,
          "--define", "_buildhost %s" % BUILD_HOST,
          spec_path])
    # Walk the tree rather than shelling out to find — one less shell and the
    # result is already a Python list.
    # Prefix must match the Release the spec actually declared (build_number,
    # not a hardcoded "1" — see rpm.spec.j2 / GH #11), or a build with a
    # nonzero SMARTWIRE_BUILD_NUMBER finds nothing and looks like rpmbuild
    # silently produced no artifact.
    built = []
    prefix = "%s-%s-%s" % (name, driver.version, release_build())
    for root_dir, _dirs, files in os.walk(os.path.join(top, "RPMS")):
        for fname in files:
            if fname.startswith(prefix) and fname.endswith(".rpm"):
                built.append(os.path.join(root_dir, fname))
    if not built:
        raise ManifestError("rpmbuild produced no artifact for %s" % name)
    final = os.path.join(out_dir, "%s-%s.rpm" % (name, driver.version))
    os.replace(built[0], final)
    return final


def deb_setup_dir(name):
    """The setup-script directory of one .deb: renderers.setup_dir, the same
    directory as the rpm and the pkg of that package (Issue #903)."""
    return setup_dir(name)


def deb_extra_files(name):
    """Files every .deb stages beyond the manifest payloads, as (dest, src, mode).

    One list, used by _build_deb and by verify_artifact.py (#69), so the
    installer gate checks exactly what the builder ships. The setup scripts are
    the same shared scripts as rpm/pkg/MSI -- see _postinstall_script's
    docstring for why DBeaver is print-only here. merge-krb5.py MUST travel
    alongside setup-kerberos.sh (see _MERGE_SCRIPT_SRC). Debian policy 12.5:
    every package ships its copyright/licence text at
    /usr/share/doc/<pkg>/copyright; NOTICE carries the third-party
    attributions.
    """
    d = deb_setup_dir(name)
    files = [(d + "/setup-kerberos.sh", _KERBEROS_SCRIPT_SRC, 0o755),
             (d + "/merge-krb5.py", _MERGE_SCRIPT_SRC, 0o644)]
    if name == "smartwire-jdbc":
        files.append((d + "/setup-dbeaver.sh", _DBEAVER_SCRIPT_SRC, 0o755))
    files += [("/usr/share/doc/%s/copyright" % name, "LICENSE", 0o644),
              ("/usr/share/doc/%s/NOTICE" % name, "NOTICE", 0o644)]
    return files


# Mode of every DEBIAN/ maintainer script; verify_artifact.py checks it (#69).
DEB_SCRIPT_MODE = 0o755
# DEBIAN/triggers is data, not a script: Debian policy wants 0644.
DEB_DATA_MODE = 0o644


def deb_control_mode(member):
    """Mode of one DEBIAN/ member that deb_control_scripts returns."""
    return DEB_DATA_MODE if member == "triggers" else DEB_SCRIPT_MODE


LD_CONF_DIR = "/etc/ld.so.conf.d/"


def ships_ld_conf(payloads):
    """True when a payload puts a file in /etc/ld.so.conf.d/ (Issue #782)."""
    return any(p.dest.startswith(LD_CONF_DIR) for p in payloads)


def deb_control_scripts(name, payloads=()):
    """Members every .deb carries in DEBIAN/, besides control (#69).

    A package that ships an ld.so.conf.d entry also gets a triggers file that
    activates the libc-bin "ldconfig" trigger. libc-bin then rebuilds the
    loader cache after install, remove and purge (Issue #782).

    Issue #908: the package must NOT carry a postrm. dpkg keeps a removed
    package that has a postrm in state 'rc' (config-files), because it must
    keep the postrm for a later purge. With no postrm and no conffiles,
    `dpkg -r` removes the package completely. The trigger is the standard
    Debian way (dh_makeshlibs) to run ldconfig on remove without a postrm.
    """
    scripts = {"postinst": _deb_postinst_script(name == "smartwire-jdbc", deb_setup_dir(name), name)}
    if ships_ld_conf(payloads):
        scripts["triggers"] = "activate-noawait ldconfig\n"
    return scripts


def _build_deb(driver, fmt, control, out_dir):
    """Build a .deb by staging a DEBIAN/ tree and calling dpkg-deb.

    dpkg-deb needs the payload laid out at its final paths under a staging
    root, so this copies rather than referencing the repo in place (unlike the
    rpm path, where _sourcedir can point at the repo root).
    """
    name = package_name(driver)
    stage = os.path.join(out_dir, "deb", name)
    # Wipe any stale stage from a previous run so removed/renamed payloads
    # don't linger and get packaged alongside the current manifest's files.
    if os.path.exists(stage):
        shutil.rmtree(stage)
    os.makedirs(os.path.join(stage, "DEBIAN"))
    with open(os.path.join(stage, "DEBIAN", "control"), "w", encoding="utf-8") as fh:
        fh.write(control)
    for p in driver.payloads[fmt]:
        # dest is an absolute path (e.g. /usr/lib/...); strip the leading
        # slash so it joins under the staging root instead of the real /.
        target = os.path.join(stage, p.dest.lstrip("/"))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(os.path.join(_REPO_ROOT, p.src), target)
        # Apply the manifest's declared mode explicitly — copy2 preserves the
        # source file's mode, which may not match what the payload declares.
        os.chmod(target, int(p.mode, 8))

    # Same shared scripts as rpm/pkg/MSI -- see _postinstall_script's
    # docstring for why the DBeaver step only PRINTS a command here rather
    # than trying to run it as a specific user: dpkg's postinst runs as
    # root, and there is no reliable way to identify the logged-in DBeaver
    # user from that context (SUDO_USER is only set for an interactive
    # sudo-invoked apt, never for a GUI package manager or scripted install).
    for dest, src, mode in deb_extra_files(name):
        target = os.path.join(stage, dest.lstrip("/"))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(os.path.join(_REPO_ROOT, src), target)
        os.chmod(target, mode)
    for script, text in deb_control_scripts(name, driver.payloads[fmt]).items():
        script_path = os.path.join(stage, "DEBIAN", script)
        with open(script_path, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.chmod(script_path, deb_control_mode(script))

    final = os.path.join(out_dir, "%s-%s.deb" % (name, driver.version))
    # --root-owner-group avoids dpkg-deb defaulting ownership to the invoking
    # (possibly non-root) user/group, which apt would otherwise reject.
    _run(["dpkg-deb", "--build", "--root-owner-group", stage, final])
    return final


def _build_msi(driver, fmt, control, out_dir):
    """Emit the WiX source and, on Windows only, compile it into an .msi.

    The MSI genuinely cannot be compiled on Linux: WiX v5 (the last fee-free
    release) refuses to run off Windows, WiX v7 additionally sits behind a paid
    Open Source Maintenance Fee EULA, and the LGPL `wixl` alternative cannot
    express the <Environment> elements that make the driver "pop in" — which is
    the entire point of the Windows installer.

    Rather than fail, this writes the .wxs so the source is reviewable and
    diffable on any host, and compiles it only where that is possible. The
    caller can tell the two outcomes apart from the returned path's extension.
    """
    name = package_name(driver)
    wxs_path = os.path.join(out_dir, "%s-%s.wxs" % (name, driver.version))
    with open(wxs_path, "w", encoding="utf-8") as handle:
        handle.write(control)

    if not sys.platform.startswith("win"):
        print("NOTE: wrote WiX source only — an .msi can only be COMPILED on "
              "Windows (see the comment in _build_msi). Run this same command "
              "on a Windows host, or let the Windows CI job do it.",
              file=sys.stderr)
        return wxs_path

    msi_path = os.path.join(out_dir, "%s-%s.msi" % (name, driver.version))
    # -arch x64 matches the ProgramFiles64Folder the layout is rooted at; a
    # mismatch installs a 64-bit payload into the 32-bit Program Files tree.
    # WixToolset.Util.wixext provides util:CloseApplication, used to detect
    # (never terminate) a running DBeaver at install time -- see the comment
    # in wix.wxs.j2 for why that's a warning, not a blocker. The extension
    # must be installed on the build host first: `wix extension add -g
    # WixToolset.Util.wixext/5.0.2` (same pattern as the UI extension).
    _run(["wix", "build", "-arch", "x64",
          "-ext", "WixToolset.UI.wixext",
          "-ext", "WixToolset.Util.wixext",
          "-o", msi_path, wxs_path])
    return msi_path



# Shared with the MSI renderer's kerberos_script_src / dbeaver_script_src:
# ONE implementation of each script, reused by every packaging format, so
# behaviour cannot drift between "the standalone script" and "what the
# installer ran for you".
_KERBEROS_SCRIPT_SRC = "smartwire-drivers/smartwire-jdbc/setup/setup-kerberos.sh"
_DBEAVER_SCRIPT_SRC = "smartwire-drivers/smartwire-jdbc/setup/setup-dbeaver.sh"
# setup-kerberos.sh execs this as a sibling ("$SCRIPT_DIR/merge-krb5.py") to
# safely merge into a PRE-EXISTING /etc/krb5.conf. Discovered missing live on
# the macOS packaging host (2026-07-29): a fresh machine's first install
# never touches this path (no krb5.conf yet, so the plain-write branch runs),
# but the SECOND driver installed on the SAME machine (or a re-run) hits the
# merge branch and fails with "No such file or directory" because only
# setup-kerberos.sh itself was ever copied into the payload -- its python
# helper never was. Must travel with it in every format that ships Kerberos.
_MERGE_SCRIPT_SRC = "smartwire-drivers/smartwire-jdbc/setup/merge-krb5.py"
def kerberos_installed_path(name):
    """Installed path of setup-kerberos.sh in package `name` (Issue #903)."""
    return setup_dir(name) + "/setup-kerberos.sh"


def dbeaver_installed_path(name):
    """Installed path of setup-dbeaver.sh in package `name` (Issue #903)."""
    return setup_dir(name) + "/setup-dbeaver.sh"


def merge_installed_path(name):
    """Installed path of merge-krb5.py in package `name` (Issue #903)."""
    return setup_dir(name) + "/merge-krb5.py"


def _build_pkg(driver, fmt, control, out_dir):
    """Build a macOS .pkg with pkgbuild + productbuild. Runs on macOS only.

    Two macOS-specific facts drive this:

    1. A flat .pkg has NO dependency mechanism — there is no equivalent of rpm's
       Requires: or deb's Depends:. For a driver that is useless without another
       (the PHP FFI binding over the C library), the only honest option is a
       preinstall script that checks and refuses with a plain-English message.
       Installing something silently broken is the worse outcome.
    2. Payloads must be staged into a root that mirrors the target filesystem,
       because pkgbuild copies a directory tree verbatim.
    """
    if sys.platform != "darwin":
        # Emit the reviewable distribution XML anywhere, but never pretend to
        # have built a .pkg: pkgbuild/productbuild exist only on macOS.
        dist_path = os.path.join(out_dir, "%s-%s-distribution.xml"
                                 % (package_name(driver), driver.version))
        with open(dist_path, "w", encoding="utf-8") as handle:
            handle.write(control)
        print("NOTE: wrote the distribution XML only — a .pkg can only be BUILT "
              "on macOS (pkgbuild/productbuild are macOS-only tools). Run this "
              "same command on a Mac.", file=sys.stderr)
        return dist_path

    name = package_name(driver)
    staging = os.path.join(out_dir, "pkgroot-%s" % name)
    scripts = os.path.join(out_dir, "pkgscripts-%s" % name)
    if os.path.isdir(staging):
        shutil.rmtree(staging)
    if os.path.isdir(scripts):
        shutil.rmtree(scripts)

    for payload in driver.payloads[fmt]:
        target = os.path.join(staging, payload.dest.lstrip("/"))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(os.path.join(_REPO_ROOT, payload.src), target)
        os.chmod(target, int(payload.mode, 8))

    # Stage the setup scripts themselves as payload so postinstall (and the
    # user, afterward, if postinstall couldn't finish something) has a fixed,
    # known path to invoke -- not a temp build directory that vanishes after
    # this build. Kerberos benefits ANY GSSAPI-using client (not just Java),
    # so every pkg-built driver ships it; DBeaver only ever loads a JDBC
    # driver, so only smartwire-jdbc ships that one.
    kerberos_installed = os.path.join(staging, kerberos_installed_path(name).lstrip("/"))
    os.makedirs(os.path.dirname(kerberos_installed), exist_ok=True)
    shutil.copy2(os.path.join(_REPO_ROOT, _KERBEROS_SCRIPT_SRC), kerberos_installed)
    os.chmod(kerberos_installed, 0o755)
    # merge-krb5.py MUST travel alongside setup-kerberos.sh -- see the
    # _MERGE_SCRIPT_SRC comment above for the failure this fixes (observed
    # live: a second pkg installed on the same Mac hit the merge path and
    # failed with the helper missing).
    merge_installed = os.path.join(staging, merge_installed_path(name).lstrip("/"))
    shutil.copy2(os.path.join(_REPO_ROOT, _MERGE_SCRIPT_SRC), merge_installed)
    os.chmod(merge_installed, 0o644)

    ship_dbeaver_registration = (name == "smartwire-jdbc")
    if ship_dbeaver_registration:
        dbeaver_installed = os.path.join(staging, dbeaver_installed_path(name).lstrip("/"))
        shutil.copy2(os.path.join(_REPO_ROOT, _DBEAVER_SCRIPT_SRC), dbeaver_installed)
        os.chmod(dbeaver_installed, 0o755)

    args = ["pkgbuild", "--root", staging, "--identifier",
            "biz.smartassociates.%s" % name.replace("-", "."),
            "--version", driver.version, "--install-location", "/"]

    # A postinstall now always runs (Kerberos auto-config applies to every
    # pkg-built driver), so the scripts directory and preinstall check are no
    # longer conditional on depends_resolved alone.
    os.makedirs(scripts, exist_ok=True)
    if driver.depends_resolved:
        preinstall = os.path.join(scripts, "preinstall")
        with open(preinstall, "w", encoding="utf-8") as handle:
            handle.write(_preinstall_script(driver))
        os.chmod(preinstall, 0o755)
    # (#112) Root runs the Kerberos setup from the pkg's own Scripts
    # directory, which installer(8) extracts to a private root-owned place,
    # never from the payload copy under /usr/local/share. Measured on macOS:
    # installer(8) replaces payload files but keeps the owner of a
    # pre-existing directory, so that directory's owner could swap the
    # scripts between the payload copy and the postinstall.
    for src, mode in ((_KERBEROS_SCRIPT_SRC, 0o755), (_MERGE_SCRIPT_SRC, 0o644)):
        dst = os.path.join(scripts, os.path.basename(src))
        shutil.copy2(os.path.join(_REPO_ROOT, src), dst)
        os.chmod(dst, mode)
    postinstall = os.path.join(scripts, "postinstall")
    with open(postinstall, "w", encoding="utf-8") as handle:
        handle.write(_postinstall_script(driver, ship_dbeaver_registration))
    os.chmod(postinstall, 0o755)
    args += ["--scripts", scripts]

    component = os.path.join(out_dir, "%s-%s-component.pkg" % (name, driver.version))
    _run(args + [component])

    dist_path = os.path.join(out_dir, "%s-%s-distribution.xml" % (name, driver.version))
    with open(dist_path, "w", encoding="utf-8") as handle:
        handle.write(control)

    product = os.path.join(out_dir, "%s-%s.pkg" % (name, driver.version))
    # --package-path so the distribution's pkg-ref resolves the component by
    # bare filename rather than an absolute path baked into the product.
    _run(["productbuild", "--distribution", dist_path,
          "--package-path", out_dir, product])
    return product


def _preinstall_script(driver):
    """A preinstall that refuses loudly when a required sibling is absent, and
    WARNS (never aborts) when DBeaver is currently running.

    macOS offers no declarative dependency, so the missing-library check is the
    substitute for that. It checks for the dependency's actual installed FILE
    rather than a receipt: a receipt can survive a manual delete, and what
    matters is whether the library the FFI binding dlopens is really there.
    This existing guard's behaviour is unchanged by the DBeaver check below.

    The DBeaver check is deliberately a WARNING, not a hard abort, for a
    reason specific to how macOS runs this script: `installer(8)` invokes
    preinstall/postinstall NON-INTERACTIVELY (there is no terminal to prompt,
    unlike the MSI's util:CloseApplication dialog on Windows). An install that
    would otherwise succeed -- copying the driver jar/library payload is
    harmless whether or not DBeaver is open -- must not be turned into a hard
    failure by a check whose entire purpose is informational: the real risk
    (DBeaver silently discarding a drivers.xml edit on exit) only applies to
    the SEPARATE, later DBeaver-configuration step, not to this package
    install itself. A hard abort here would be strictly worse than proceeding
    with a clearly logged warning, since installer(8)'s exit-code failure
    path in a non-interactive/scripted deployment is far more disruptive than
    a warning line the operator can read afterward in the install log.
    """
    checks = []
    for dep_name, dep_version in driver.depends_resolved:
        checks.append(
            'if [ ! -f /usr/local/lib/libsmartwire.dylib ]; then\n'
            '  echo "%s requires %s (>= %s), which is not installed." >&2\n'
            '  echo "Install the %s package first, then run this installer again." >&2\n'
            '  exit 1\n'
            'fi' % (driver.display_name, dep_name, dep_version, dep_name))

    # pgrep -x matches the exact process name DBeaver's macOS app runs as.
    # This is a WARNING ONLY (see docstring) -- it never sets a non-zero exit
    # status, so it cannot regress the dependency guard's existing pass/fail
    # behaviour above.
    checks.append(
        'if pgrep -x "dbeaver" >/dev/null 2>&1 || pgrep -f "DBeaver.app" >/dev/null 2>&1; then\n'
        '  echo "warning: DBeaver appears to be running." >&2\n'
        '  echo "warning: DBeaver rewrites its driver configuration (drivers.xml) from" >&2\n'
        '  echo "warning: memory when it exits, so configuring %s in DBeaver while it is" >&2\n'
        '  echo "warning: still open will be silently discarded. This package install will" >&2\n'
        '  echo "warning: proceed, but close DBeaver before running the DBeaver setup step." >&2\n'
        'fi' % driver.display_name)

    return "#!/bin/sh\nset -e\n\n" + "\n\n".join(checks) + "\n\nexit 0\n"


def _deb_postinst_script(ship_dbeaver_registration, setup_dir, package="smartwire"):
    """dpkg postinst: same Kerberos-always, DBeaver-print-only shape as the
    rpm %post block (see the rpm.spec.j2 comment for the full reasoning on
    why DBeaver registration is a printed command here, not an attempted
    per-user write) -- kept behaviourally identical between the two formats
    on purpose, since a user should get the same outcome whichever their
    distro's package manager is.
    """
    lines = [
        "#!/bin/sh",
        "set -e",
        "",
        '"%s/setup-kerberos.sh" --configure || true' % setup_dir,
        "",
        # A package that ships /etc/ld.so.conf.d/<package>.conf puts
        # /usr/local/lib on the loader path. The cache must be rebuilt, or a
        # linked program cannot find the library at run time (Issue #782).
        'if [ -f "/etc/ld.so.conf.d/%s.conf" ]; then' % package,
        "  ldconfig || true",
        "fi",
    ]
    if ship_dbeaver_registration:
        lines += [
            "",
            'if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then',
            '  echo "note: DBeaver'"'"'s driver configuration is per-user and cannot be safely"',
            '  echo "note: guessed from a root package-install context. Run this once, as"',
            '  echo "note: the account that will actually use DBeaver:"',
            "else",
            '  echo "note: DBeaver'"'"'s driver configuration is per-user and cannot be safely"',
            '  echo "note: guessed from a root package-install context. Run this once, as"',
            '  echo "note: the account that will actually use DBeaver:"',
            "fi",
            'echo "note:   %s/setup-dbeaver.sh --install-dbeaver"' % setup_dir,
        ]
    lines += ["", "exit 0", ""]
    return "\n".join(lines)


# (#903) Before 0.2.10 the php, dotnet and jdbc pkgs put their setup
# scripts in the setup directory of the C package. These are the old paths.
_C_PACKAGE = "smartwire"
# (#908) The receipts of the packages that own the old shared setup
# directory. Before #784 dropped it, the Rust pkg also shipped its setup
# scripts there. A Mac that still has that receipt still uses the files.
_OWNER_PKG_IDS = ("biz.smartassociates.smartwire", "biz.smartassociates.smartwire.rust")
_OLD_SHARED_SETUP_DIR = "/usr/local/share/smartwire/setup"
_OLD_SHARED_SETUP_FILES = ("setup-kerberos.sh", "merge-krb5.py", "setup-dbeaver.sh")
_PKGUTIL = "/usr/sbin/pkgutil"


def _old_setup_cleanup(old_dir, pkgutil, owner_ids):
    """Shell text that removes the old shared copies of the setup scripts
    (Issue #903), but only when no owner receipt is registered.

    The C package owns these files, and so did the old Rust package (#908).
    pkgutil --pkg-info exits 0 when a receipt exists and 1 when it does not.
    The files go only when EVERY check exits 1. Any other result (a receipt,
    or pkgutil missing or failed) keeps the files, so a failed check never
    deletes them.
    """
    files = " ".join('"%s/%s"' % (old_dir, f) for f in _OLD_SHARED_SETUP_FILES)
    lines = [
        "# (#903, #908) Remove the old copies of the setup scripts from the",
        "# shared directory, only when no package that owns it is installed.",
        "NO_OWNER=1",
    ]
    for pkg_id in owner_ids:
        lines += [
            '"%s" --pkg-info %s >/dev/null 2>&1' % (pkgutil, pkg_id),
            'if [ "$?" -ne 1 ]; then NO_OWNER=0; fi',
        ]
    lines += [
        'if [ "$NO_OWNER" -eq 1 ]; then',
        "  rm -f %s" % files,
        '  rmdir "%s" "%s" 2>/dev/null || true' % (old_dir, os.path.dirname(old_dir)),
        "fi",
    ]
    return "\n".join(lines)


def _postinstall_script(driver, ship_dbeaver_registration):
    """Runs the Kerberos auto-config (always) and, for smartwire-jdbc, the
    DBeaver driver registration, after pkgbuild's payload copy.

    macOS installer(8) runs this NON-INTERACTIVELY as root -- there is no
    session to prompt, so both steps must be safe to run unattended: the
    Kerberos script's own rules (never overwrite, never guess a realm) make
    that safe; the DBeaver step is inherently per-user (its config lives
    under a user's own home), so running it as root would write into root's
    OWN profile, not the actual desktop user's -- the wrong-profile trap this
    whole feature exists to avoid. `stat -f%Su /dev/console` is the standard
    macOS idiom for "who is the logged-in console/GUI user", and `sudo -u
    <user> -H` runs the script with that user's identity and home directory
    instead of root's. Both invocations are `|| true`: a script declining
    (no realm, DBeaver running, no console user found) must not fail the
    whole package install over an optional convenience step.
    """
    lines = ["#!/bin/sh", "set -u", ""]
    if package_name(driver) != _C_PACKAGE:
        lines.append(_old_setup_cleanup(_OLD_SHARED_SETUP_DIR, _PKGUTIL, _OWNER_PKG_IDS))
        lines.append("")
    # (#112) The copy beside this postinstall, in installer(8)'s private
    # Scripts directory. setup-kerberos.sh finds merge-krb5.py beside itself.
    lines.append('SCRIPTS_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)')
    lines.append('"$SCRIPTS_DIR/' + os.path.basename(_KERBEROS_SCRIPT_SRC)
                 + '" --configure || true')
    if ship_dbeaver_registration:
        lines.append("")
        lines.append(
            "# DBeaver's driver config is per-user; find the actual logged-in\n"
            "# console user rather than configuring root's own (nonexistent)\n"
            "# DBeaver profile. 'stat -f%Su /dev/console' is the standard macOS\n"
            "# idiom for \"who is logged into the GUI session right now\".\n"
            "CONSOLE_USER=$(stat -f%Su /dev/console 2>/dev/null || true)\n"
            'if [ -n "$CONSOLE_USER" ] && [ "$CONSOLE_USER" != "root" ]; then\n'
            # `VAR=val sudo cmd` does NOT work: sudo's default env_reset
            # strips any inline-exported var before the target command ever
            # sees it (verified live -- SMARTWIRE_JAR never reached the
            # script, so it fell back to relative-path jar discovery, which
            # doesn't match where pkgbuild installs the jar, and the whole
            # step silently failed). `sudo ... env VAR=val cmd` sidesteps
            # this because `env` -- not the inline assignment -- is the
            # command sudo actually execs, so env_reset has nothing to strip.
            "  sudo -u \"$CONSOLE_USER\" -H env SMARTWIRE_JAR=/usr/local/share/java/smartwirejdbc.jar \\\n"
            '    "' + dbeaver_installed_path(package_name(driver)) + '" --install-dbeaver || true\n'
            "else\n"
            '  echo "note: could not identify a logged-in console user -- skipping"\n'
            '  echo "note: automatic DBeaver driver registration. Run this once, as"\n'
            '  echo "note: the user who will use DBeaver:"\n'
            '  echo "note:   ' + dbeaver_installed_path(package_name(driver)) + ' --install-dbeaver"\n'
            "fi"
        )
    lines.append("")
    lines.append("exit 0")
    return "\n".join(lines) + "\n"


_HANDLERS = {"rpm": _build_rpm, "deb": _build_deb, "msi": _build_msi,
             "pkg": _build_pkg}


if __name__ == "__main__":
    sys.exit(main())
