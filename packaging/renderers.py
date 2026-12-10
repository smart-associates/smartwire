"""Render a validated Driver into one packaging format's control file.

Pure text in, pure text out — no subprocess, no filesystem writes beyond
reading templates. That keeps every format's output assertable in unit tests
without any packaging tool installed, which matters because .pkg can only be
BUILT on macOS but must still be reviewable on Linux.
"""
import os
import re
import uuid

import jinja2

from manifest_loader import FORMATS, ManifestError

# Namespace for deterministic MSI GUIDs. An MSI's UpgradeCode and per-component
# GUIDs must stay IDENTICAL across rebuilds of the same package: Windows
# Installer keys its upgrade and reference-counting logic on them, so a GUID
# that changes every build turns "upgrade" into "install a second copy side by
# side"
# and leaves the old files behind on uninstall. Deriving them from a fixed
# namespace plus stable strings gives reproducible GUIDs with no state to store.
_GUID_NAMESPACE = uuid.UUID("6f3a1c52-8d47-5b9e-a0c1-2e7d4f8b6a03")

# Windows install roots are expressed in the manifest as real paths so they are
# readable and checkable; WiX needs them as a directory tree rooted at a
# standard folder. Everything below this prefix becomes nested <Directory>.
_WINDOWS_ROOT_PREFIX = "C:/Program Files/"

_TEMPLATE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "templates")

_TEMPLATE_FOR_FORMAT = {
    "rpm": "rpm.spec.j2",
    "deb": "deb-control.j2",
    "pkg": "pkg-distribution.xml.j2",
    "msi": "wix.wxs.j2",
}


def package_name(driver):
    """Shipped package name. Kept in one place so all four formats agree.

    Declared per driver in the manifest and validated there against the naming
    rule — deliberately NOT derived from the internal manifest key, which is
    legacy shorthand and once leaked a forbidden token into a shipped filename.
    """
    return driver.package


def release_build():
    """A monotonic build counter, independent of the manifest's own version.

    GH #11: the manifest's `version` field is bumped by a human for a genuine
    semantic release, but every CI/dev rebuild in between shares that same
    version — and two tools key their upgrade-vs-no-op decision on exactly
    that string (WiX ProductVersion's third field; rpm's Release). Without a
    number that increases on every build regardless of whether the manifest
    version changed, a rebuilt MSI or rpm containing a genuine payload change
    (a hotfix jar, say) is indistinguishable from "nothing changed" to the
    installer, which then silently keeps the OLD payload — see the "silent
    no-op behind a success dialog" description in the issue.

    Sourced from SMARTWIRE_BUILD_NUMBER, which the release process (CI, or a
    human following the release checklist) MUST set to something that only
    ever increases (e.g. the CI run number, or a git commit count). Reading
    from the environment rather than shelling out to git keeps this module's
    "no subprocess" contract (see module docstring) — resolving a real build
    number is the caller's job. Left unset (plain local `python3 build.py`),
    it is always "0": correct for local iteration, where nothing is being
    shipped to a customer and there is no "previous build" to outrank.

    RANGE IS ENFORCED, and that matters more than it looks. Windows Installer
    caps ProductVersion's build field at 65535; WiX only WARNS (WIX1148) and
    still produces an .msi whose upgrade behaviour it documents as
    "unpredictable and undefined". So an out-of-range build number silently
    reintroduces the exact GH #11 failure this function exists to prevent --
    a rebuilt installer that no-ops over the installed one. Two plausible
    values overflow immediately or eventually: a date stamp (260730 from
    `date +%y%m%d`) is already past the cap, and a CI run number climbs past
    it given enough builds. Truncating or wrapping would break the
    monotonicity the whole mechanism depends on, so the only safe response is
    to refuse and make the release process pick a counter that fits.
    """
    raw = os.environ.get("SMARTWIRE_BUILD_NUMBER", "0")
    try:
        value = int(raw)
    except ValueError:
        raise ManifestError(
            "SMARTWIRE_BUILD_NUMBER must be an integer, got %r. It becomes the "
            "third field of the MSI ProductVersion and rpm's Release, both of "
            "which are compared numerically." % raw)
    if not 0 <= value <= 65535:
        raise ManifestError(
            "SMARTWIRE_BUILD_NUMBER=%d is outside the 0..65535 range Windows "
            "Installer allows for ProductVersion's build field. WiX would only "
            "warn (WIX1148) and still emit an .msi whose upgrade behaviour is "
            "undefined, silently restoring the GH #11 no-op-over-install bug. "
            "Use a counter that fits: days since a fixed epoch, or a CI run "
            "number taken modulo nothing -- reset the manifest version instead "
            "once a counter approaches the cap." % value)
    return str(value)


def msi_version(driver):
    """The MSI's ProductVersion: manifest major.minor + a monotonic build field.

    Windows Installer's <MajorUpgrade> only compares the FIRST THREE fields
    of ProductVersion, and the manifest's `version` is otherwise static
    across rebuilds (see GH #11) — so parking release_build() in the third
    field is the only way to make ProductVersion increase on every release
    without requiring a manifest edit for every hotfix. The manifest's own
    third field (if present) is intentionally NOT used here: once a release
    genuinely bumps `version`, the build counter resets the comparison base,
    which is fine because release_build() itself keeps climbing regardless.
    """
    major, minor = (driver.version.split(".") + ["0", "0"])[:2]
    return "%s.%s.%s" % (major, minor, release_build())


def stable_guid(*parts):
    """A deterministic upper-case GUID for the given identifying strings.

    Same inputs always yield the same GUID, so an MSI rebuilt from the same
    manifest keeps its UpgradeCode and component GUIDs. See _GUID_NAMESPACE for
    why that matters — a drifting GUID silently converts an upgrade into a
    side-by-side second install.
    """
    if not parts or any(not isinstance(p, str) or not p for p in parts):
        raise ValueError("stable_guid requires at least one non-empty string")
    return str(uuid.uuid5(_GUID_NAMESPACE, "\x1f".join(parts))).upper()


def _wix_id(*parts):
    """A WiX Id: letters, digits, underscore and period only, must not start
    with a digit. Anything else in an Id is a compile error, and payload paths
    routinely contain hyphens, spaces and dots."""
    raw = "_".join(parts)
    ident = re.sub(r"[^A-Za-z0-9_.]", "_", raw)
    if not ident or not (ident[0].isalpha() or ident[0] == "_"):
        ident = "d_" + ident
    # WiX Ids are limited to 72 chars for non-generated identifiers; keep well
    # inside it while staying unique by appending a short hash of the original.
    if len(ident) > 60:
        ident = ident[:52] + "_" + stable_guid(raw)[:8].replace("-", "")
    return ident


def windows_layout(payloads):
    """Turn Windows payload dests into the nested structure WiX needs.

    Returns a list of directory dicts (deepest paths represented as nested
    children) plus, on each, the files that land directly in it. Doing this in
    Python rather than in the template keeps the template declarative and makes
    the tree independently unit-testable — the tree is the part most likely to
    be wrong, and a wrong tree installs files to the wrong place.
    """
    root = {"segments": (), "children": {}, "files": []}
    for payload in payloads:
        dest = payload.dest.replace("\\", "/")
        if not dest.startswith(_WINDOWS_ROOT_PREFIX):
            raise ManifestError(
                "Windows payload dest %r must live under %r so the installer can "
                "root it at the standard Program Files folder"
                % (payload.dest, _WINDOWS_ROOT_PREFIX))
        relative = dest[len(_WINDOWS_ROOT_PREFIX):]
        parts = [p for p in relative.split("/") if p]
        if len(parts) < 2:
            raise ManifestError(
                "Windows payload dest %r must include at least one directory "
                "below Program Files" % payload.dest)
        dirs, filename = parts[:-1], parts[-1]
        node = root
        for depth, segment in enumerate(dirs):
            key = segment.lower()
            if key not in node["children"]:
                node["children"][key] = {
                    "name": segment,
                    "id": _wix_id("dir", *dirs[: depth + 1]),
                    "children": {},
                    "files": [],
                }
            node = node["children"][key]
        node["files"].append({
            "name": filename,
            "src": payload.src,
            "id": _wix_id("file", filename),
            "component_id": _wix_id("cmp", filename),
            "guid": stable_guid("component", payload.dest),
        })
    return _flatten_layout(root)


def _flatten_layout(node):
    """Depth-first ordered directory list, children before use in the template."""
    out = []
    for child in sorted(node["children"].values(), key=lambda d: d["name"].lower()):
        out.append({
            "id": child["id"],
            "name": child["name"],
            "files": child["files"],
            "children": _flatten_layout(child),
        })
    return out


def _environment():
    # keep_trailing_newline matters: rpm specs and Debian control files are
    # line-oriented and some tools reject a missing final newline.
    return jinja2.Environment(
        loader=jinja2.FileSystemLoader(_TEMPLATE_DIR),
        keep_trailing_newline=True,
        trim_blocks=True,
        lstrip_blocks=True,
        undefined=jinja2.StrictUndefined,
    )


def setup_dir(name):
    """The setup-script directory of package `name`, the same on every format.

    Every package has its own directory, so two packages never ship the same
    path: rpm and pkg would otherwise share one owner-less copy, and a removal
    of one package could not remove its files (Issue #903).
    """
    return "/usr/local/share/%s/setup" % name


def owned_dirs(name, payloads):
    """Directories that the package `name` creates and must own (Issue #908).

    rpm removes on erase only the directories that a package lists with %dir.
    Without them, an erase leaves empty /usr/local/share/<name>/setup and
    /usr/local/lib/smartwire folders. Only a directory whose own name starts
    with "smartwire" (and the folders under it) belongs to us. A shared
    system directory such as /usr/local/lib or /usr/local/share/java is never
    listed: rpm would then try to remove it, or conflict with filesystem.
    """
    dirs = set()
    for path in [setup_dir(name) + "/x"] + [p.dest for p in payloads]:
        parts = path.split("/")[:-1]
        for i, part in enumerate(parts):
            if part.startswith("smartwire"):
                for j in range(i + 1, len(parts) + 1):
                    dirs.add("/".join(parts[:j]))
                break
    return sorted(dirs)


def render(driver, fmt):
    """Render `driver` for `fmt`. Raises ManifestError if the pair is invalid."""
    if fmt not in FORMATS:
        raise ManifestError("unknown format %r" % fmt)
    # A driver can lack payloads for a format for two different reasons: it is
    # deliberately unsupported (manifest carries a human reason under
    # `unsupported`), or the manifest simply never declared payloads for it.
    # Surface the real reason when one is on record instead of a generic
    # "no payloads" — that's what lets an operator distinguish "not built yet"
    # from "will never be built, here's why".
    if not driver.payloads.get(fmt):
        reason = driver.unsupported.get(fmt)
        if reason:
            raise ManifestError(
                "driver %r format %r is unsupported: %s" % (driver.key, fmt, reason))
        raise ManifestError("driver %r has no payloads for format %r" % (driver.key, fmt))
    template = _environment().get_template(_TEMPLATE_FOR_FORMAT[fmt])
    extra = _format_extras(driver, fmt)
    return template.render(
        driver=driver,
        fmt=fmt,
        name=package_name(driver),
        setup_dir=setup_dir(package_name(driver)),
        payloads=driver.payloads[fmt],
        owned_dirs=owned_dirs(package_name(driver), driver.payloads[fmt]),
        tls=driver.tls.get(fmt, False),
        # Resolved by the loader so each dependency carries its own version,
        # not this driver's — the two diverge as soon as one is released alone.
        depends=driver.depends_resolved,
        # Common to every format so rpm's Release field (the other half of
        # the GH #11 fix — see release_build's docstring) doesn't need its
        # own per-format extras entry just for this.
        build_number=release_build(),
        **extra
    )


def _pkg_extras(driver):
    """Context for the macOS distribution XML."""
    return {
        "product_name": driver.display_name,
        # Reverse-DNS bundle identifier, the macOS convention. Uses the shipped
        # package name so it inherits the naming rule's validation.
        "identifier": "biz.smartassociates.%s" % driver.package.replace("-", "."),
        "component_pkg": "%s-%s-component.pkg" % (driver.package, driver.version),
    }


def _format_extras(driver, fmt):
    """Per-format template context that only that format needs.

    Kept out of the common kwargs so a template can never silently depend on
    another format's data (StrictUndefined makes such a mistake a hard error).
    """
    if fmt == "pkg":
        return _pkg_extras(driver)
    if fmt != "msi":
        return {}
    layout = windows_layout(driver.payloads["msi"])
    flat = list(_iter_dirs(layout))
    if not flat:
        raise ManifestError("driver %r has no Windows directories to install into"
                            % driver.key)
    return {
        "product_name": driver.display_name,
        # See msi_version's docstring / GH #11 — the value actually stamped
        # into <Package Version>, distinct from driver.version.
        "msi_version": msi_version(driver),
        "upgrade_code": stable_guid("upgrade", driver.package),
        "layout": layout,
        "flat_dirs": flat,
        "windows_env": _windows_env(driver, _install_root_id(layout, driver)),
        "env_component_guid": stable_guid("env-component", driver.package),
        "sso_component_guid": _shared_script_guid(layout, driver, "setup-windows-sso.ps1"),
        "env_directory_id": _install_root_id(layout, driver),
        "license_rtf": "packaging/templates/license.rtf",
        # The Kerberos auto-config script is generic (works for any Java/.NET/
        # Rust client on the machine, not just JDBC), so every MSI driver ships
        # the SAME shared script rather than each maintaining its own copy --
        # keeping one implementation is what keeps behaviour identical across
        # drivers (same lesson as setup-dbeaver.sh/.ps1/Cli.java staying in
        # lock-step).
        "kerberos_script_src": "smartwire-drivers/smartwire-jdbc/setup/setup-kerberos.ps1",
        "kerberos_script_component_guid": _shared_script_guid(layout, driver, "setup-kerberos.ps1"),
        "kerberos_ca_guid": stable_guid("kerberos-ca", driver.package),
        # Backs the WindowsSso feature. NOT a bare <RegistryValue> any more --
        # Windows Defender Credential Guard makes allowtgtsessionkey provably
        # inert, so the feature's custom action detects that (same check as
        # setup-kerberos.ps1's audit) and logs a clear no-op instead of
        # silently "succeeding" at writing a value that cannot help anyone.
        "windows_sso_script_src": "smartwire-drivers/smartwire-jdbc/setup/setup-windows-sso.ps1",
        # DBeaver only ever loads a JDBC driver, so the driver-registration
        # script/feature is offered for the jdbc package only.
        "offer_dbeaver_registration": driver.package == "smartwire-jdbc",
        "dbeaver_script_src": "smartwire-drivers/smartwire-jdbc/setup/setup-dbeaver.ps1",
        "dbeaver_script_component_guid": _shared_script_guid(layout, driver, "setup-dbeaver.ps1"),
        "dbeaver_ca_guid": stable_guid("dbeaver-ca", driver.package),
    }


def _install_root_path(layout, driver):
    """The driver's install root as a concrete path string.

    Needed because Windows Installer keys component identity on the INSTALL
    PATH: a file installed to the same path by two products MUST use the same
    component GUID. See _shared_script_guid.
    """
    if len(layout) != 1 or len(layout[0]["children"]) != 1:
        raise ManifestError(
            "driver %r Windows payloads must sit under one '<Vendor>/<Product>' "
            "folder pair below Program Files" % driver.key)
    vendor = layout[0]["name"]
    product = layout[0]["children"][0]["name"]
    return "%s%s/%s" % (_WINDOWS_ROOT_PREFIX, vendor, product)


def _shared_script_guid(layout, driver, filename):
    """Component GUID for a setup script that EVERY driver installs to the same
    path.

    Windows Installer's component rules: one component GUID per (file, install
    path), shared by every product that installs it. These GUIDs were keyed on
    driver.package instead, so setup-kerberos.ps1 and setup-windows-sso.ps1 --
    installed by the jdbc, dotnet and rust MSIs to the SAME
    'Program Files/Smart Associates/SmartWire/' path -- carried three DIFFERENT
    GUIDs. That breaks reference counting: Windows Installer believes three
    unrelated components own one file, so installing or removing one product
    can delete or resiliency-repair a file the others still need. Observed on a
    live workstation: after installing the dotnet and rust MSIs alongside the
    jdbc one, the JDBC payload went missing while the product stayed
    registered.

    Keying on the path makes all three products agree, which is what the rules
    require.
    """
    root = _install_root_path(layout, driver)
    return stable_guid("component", "%s/%s" % (root, filename))


def _install_root_id(layout, driver):
    """The driver's own install folder — Program Files/<Vendor>/<Product>.

    Environment variables and the registry component must anchor HERE, not at
    the vendor folder. Anchoring one level too high shipped a CLASSPATH of
    "...\\Smart Associates\\java\\driver.jar" for a jar that actually installs
    to "...\\Smart Associates\\SmartWire\\java\\driver.jar" — an installer that
    completes successfully and leaves the driver unloadable.
    """
    if len(layout) != 1 or len(layout[0]["children"]) != 1:
        raise ManifestError(
            "driver %r Windows payloads must all sit under a single "
            "'<Vendor>/<Product>' folder pair below Program Files so the "
            "installer has one unambiguous install root; got %s"
            % (driver.key, [d["name"] for d in layout]))
    return layout[0]["children"][0]["id"]


def _iter_dirs(dirs):
    """Yield every directory in the layout, parents before children."""
    for d in dirs:
        yield d
        for nested in _iter_dirs(d["children"]):
            yield nested


def _windows_env(driver, directory_id):
    """Build the <Environment> rows declared by the manifest for this driver."""
    rows = []
    for index, spec in enumerate(driver.windows_env):
        rows.append({
            "id": _wix_id("env", driver.package, str(index)),
            "name": spec["name"],
            # [DIRID] is a WiX/MSI formatted-string reference resolved at install
            # time to the real path, so the value follows a relocated install.
            # MSI resolves a directory reference WITH a trailing backslash, so a
            # manifest value of "$INSTALLDIR\\java\\x.jar" would render as
            # "...\\SmartWire\\\\java\\x.jar". Observed live on a real install:
            # CLASSPATH came out with a doubled separator. Consume the author's
            # separator when one follows the placeholder.
            "value": (spec["value"]
                      .replace("$INSTALLDIR\\", "[%s]" % directory_id)
                      .replace("$INSTALLDIR", "[%s]" % directory_id)),
            "action": spec.get("action", "set"),
            "part": spec.get("part", "last"),
        })
    return rows
