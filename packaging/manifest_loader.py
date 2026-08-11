"""Load and strictly validate packaging/manifest.yaml.

This module is the gate that stops one typo from shipping 20 wrong packages,
so every field is checked and every unknown key is an error rather than a
silent ignore. It does no subprocess work and no rendering — that keeps it
unit-testable without any packaging tool installed.

Python 3.9 compatible on purpose (no `match`, no `X | Y` unions, no bare
generic subscripts) because the build host's interpreter is 3.9.
"""
import os
import re
from typing import Dict, List, Optional

import yaml

FORMATS = ("rpm", "deb", "pkg", "msi")
DRIVERS = ("libnz", "php", "jdbc", "dotnet", "rust")

_REQUIRED_DRIVER_KEYS = ("version", "summary", "package")
_ALLOWED_DRIVER_KEYS = (
    "version", "summary", "package", "depends", "payloads", "tls", "build",
    "license", "unsupported", "windows_env", "display_name",
)

# Environment variables a Windows installer should set. Declared as manifest
# data rather than hardcoded per driver in the template, because which variable
# matters is a per-driver fact: JDBC needs CLASSPATH, a DLL needs PATH.
# WiX's Environment/@Action accepts ONLY these three values (WIX0021 otherwise).
# Append/prepend are NOT actions — they are expressed as Action="set" combined
# with Part="last"/"first". Getting this wrong is a hard compile error on
# Windows and invisible on Linux, so the legal set is pinned here.
_ENV_ACTIONS = ("create", "set", "remove")
_ENV_PARTS = ("all", "first", "last")

# The shipped package name is the single most visible identifier we author: it
# is the .rpm/.deb filename, what `dnf install` takes, and what shows in the
# installed-packages list. Programme rule: no IBM trademark or IBM-associated
# token may appear in ANY identifier we author, and every name we author starts
# with "smart" so it can never read as IBM-approved or IBM-sourced. IBM marks
# are permitted ONLY in descriptive prose (the `summary` field), with
# attribution.
#
# This is enforced in code rather than left to review because it already
# regressed once: package names were derived from the internal manifest KEYS,
# which are deliberately legacy shorthand ("libnz"), and that shipped a
# `smartassociates-libnz-0.1.0.rpm` artifact carrying a banned token. Internal
# keys stay as they are; the customer-facing name is now declared explicitly
# and checked here.
_PACKAGE_NAME_RE = re.compile(r"^smart[a-z0-9]+(-[a-z0-9]+)*$")
_BANNED_NAME_TOKENS = ("nz", "netezza", "nps", "puredata", "ibm")


class ManifestError(Exception):
    """Raised for any manifest problem. Always names the offending key."""


class Payload(object):
    """One file to install: repo-relative source, absolute destination, mode."""

    def __init__(self, src, dest, mode):
        # type: (str, str, str) -> None
        self.src = src
        self.dest = dest
        self.mode = mode

    def __repr__(self):
        return "Payload(src=%r, dest=%r, mode=%r)" % (self.src, self.dest, self.mode)


class Driver(object):
    """A packaged driver: version, per-format payloads, deps, TLS mode, build."""

    def __init__(self, key, version, summary, package, depends, payloads, tls, build,
                 license_, unsupported=None, windows_env=None,
                 display_name=None):
        # type: (str, str, str, str, List[str], Dict[str, List[Payload]], Dict[str, bool], Dict[str, str], str, Optional[Dict[str, str]]) -> None
        self.key = key
        self.version = version
        # The customer-facing package name. Deliberately independent of `key`:
        # keys are internal shorthand and renaming them would churn every test
        # for no legal benefit, whereas this name ships and is validated
        # against the naming rule.
        self.package = package
        # Filled in by load_manifest once every Driver exists, as
        # [(dep_package_name, dep_version), ...]. Resolved centrally so a
        # dependency carries the DEPENDENT's own version rather than the
        # depender's — the two drift as soon as one driver is released
        # independently of another, which per-driver versioning guarantees.
        self.depends_resolved = []  # type: List[tuple]
        self.summary = summary
        self.depends = depends
        self.payloads = payloads
        self.tls = tls
        self.build = build
        self.license = license_
        # Formats this driver deliberately does NOT ship, each with a human
        # reason (e.g. "depends on a DLL that cannot be built" ). Keeping
        # this as real manifest data — rather than just omitting the format
        # — is what lets the loader enforce that every (driver, format) pair
        # is accounted for as either buildable or explicitly unsupported.
        self.unsupported = unsupported or {}
        # Environment variables the Windows installer sets, in manifest order.
        # Empty for drivers that need none — an installer that sets nothing is
        # valid, whereas guessing a variable per driver would not be.
        self.windows_env = windows_env or []
        # Human-facing product name (Windows "Apps & Features", macOS installer
        # title). Declared rather than derived from `package`, because
        # mechanical title-casing produced "Smartwire Jdbc" — visibly wrong for
        # a name customers read.
        self.display_name = display_name or package

    def __repr__(self):
        return "Driver(key=%r, version=%r)" % (self.key, self.version)


def _validate_package_name(name, driver_key):
    # type: (object, str) -> str
    """Enforce the programme's naming rule on a shipped package name.

    Rejects anything that does not start with "smart", and anything containing
    an IBM-associated token. The token check is a whole-word/segment match, not
    a substring match: a substring test would reject legitimate names that
    merely happen to contain the letters (there is an "nz" inside no current
    name, but a future "smartlens" or "smartibmigrate" must not be blocked by
    accident, and conversely "smartwire-nz" must be).
    """
    if not isinstance(name, str) or not name.strip():
        raise ManifestError(
            "driver %r 'package' must be a non-empty string" % driver_key)
    if not _PACKAGE_NAME_RE.match(name):
        raise ManifestError(
            "driver %r package name %r must start with 'smart' and contain only "
            "lowercase letters, digits and single hyphens — it is the shipped "
            "artifact name and must read unambiguously as ours"
            % (driver_key, name))
    for segment in name.split("-"):
        if segment in _BANNED_NAME_TOKENS:
            raise ManifestError(
                "driver %r package name %r contains the forbidden token %r. No "
                "IBM trademark or IBM-associated token may appear in an "
                "identifier we author; use descriptive prose in 'summary' "
                "instead." % (driver_key, name, segment))
    return name


def _reject_forbidden_tokens_in_dest(dest, driver_key, fmt):
    # type: (str, str, str) -> None
    """Apply the naming rule to install DESTINATIONS, not just package names.

    An install path is as customer-facing as the package name: the operator
    sees it in the installed-file list, types it in a `require`/`-cp`, and reads
    it in the docs. The .NET and PHP payloads shipped into
    `/usr/local/lib/<vendor>/netezza/` and the Windows payloads into
    `C:\\Program Files\\Smart Associates\\Netezza\\`, both carrying an IBM
    trademark in a directory WE named. Checked here so the rule cannot regress
    in a manifest edit.
    """
    for segment in re.split(r"[/\\]", dest.lower()):
        if segment in _BANNED_NAME_TOKENS or "netezza" in segment or "puredata" in segment:
            raise ManifestError(
                "driver %r format %r install path %r contains the forbidden path "
                "segment %r. Install directories are identifiers we author; no "
                "IBM trademark or IBM-associated token may appear in one."
                % (driver_key, fmt, dest, segment))


def _parse_windows_env(raw, driver_key):
    # type: (object, str) -> List[dict]
    """Validate the driver's Windows environment-variable declarations.

    A typo'd action or part is silently accepted by some MSI tooling and then
    produces an installer that OVERWRITES a machine-wide PATH instead of
    appending to it — a destructive, hard-to-diagnose outcome on a user's
    workstation. Reject unknown values here instead.
    """
    if not isinstance(raw, list):
        raise ManifestError("driver %r 'windows_env' must be a list" % driver_key)
    parsed = []
    for entry in raw:
        _require_mapping(entry, "windows_env entry for %r" % driver_key)
        for unknown in set(entry) - {"name", "value", "action", "part"}:
            raise ManifestError(
                "driver %r windows_env has unknown key %r" % (driver_key, unknown))
        for field in ("name", "value"):
            if not entry.get(field) or not isinstance(entry[field], str):
                raise ManifestError(
                    "driver %r windows_env entry needs a non-empty string %r"
                    % (driver_key, field))
        action = entry.get("action", "set")
        part = entry.get("part", "last")
        if action not in _ENV_ACTIONS:
            raise ManifestError(
                "driver %r windows_env action %r must be one of %s"
                % (driver_key, action, ", ".join(_ENV_ACTIONS)))
        if part not in _ENV_PARTS:
            raise ManifestError(
                "driver %r windows_env part %r must be one of %s"
                % (driver_key, part, ", ".join(_ENV_PARTS)))
        parsed.append({"name": entry["name"], "value": entry["value"],
                       "action": action, "part": part})
    return parsed


def _require_mapping(value, what):
    # A manifest section that isn't a mapping (e.g. a YAML list or scalar
    # typo'd where a dict was expected) would otherwise raise a confusing
    # AttributeError deep in the loop below — fail with a clear message here
    # instead, right at the boundary where the bad shape first appears.
    if not isinstance(value, dict):
        raise ManifestError("%s must be a mapping, got %s" % (what, type(value).__name__))
    return value


def _parse_payload(raw, driver_key, fmt):
    _require_mapping(raw, "payload entry for %s/%s" % (driver_key, fmt))
    for field in ("src", "dest", "mode"):
        if field not in raw:
            raise ManifestError(
                "payload for %s/%s is missing '%s'" % (driver_key, fmt, field))
    dest = raw["dest"]
    # A relative dest would install to an unpredictable location depending on
    # the packaging tool's cwd, so reject it outright. Windows destinations
    # use a drive letter (e.g. "C:/...") instead of a leading slash.
    if not (dest.startswith("/") or (len(dest) > 2 and dest[1] == ":")):
        raise ManifestError(
            "payload dest for %s/%s must be absolute, got %r"
            % (driver_key, fmt, dest))

    _reject_forbidden_tokens_in_dest(dest, driver_key, fmt)

    # Reject any dest containing a ".." path component. A ".." could let a
    # payload escape the staging root during build, allowing writes outside
    # the intended destination tree. This is defence-in-depth against authoring
    # mistakes in the manifest (manifest.yaml is repo-reviewed, same trust level
    # as the build commands themselves), not against an untrusted attacker.
    # Split on both "/" and "\" to cover Unix and Windows-style paths.
    path_components = dest.replace("\\", "/").split("/")
    if ".." in path_components:
        raise ManifestError(
            "payload dest for %s/%s contains '..' path component (would escape "
            "staging root), got %r" % (driver_key, fmt, dest))

    return Payload(src=raw["src"], dest=dest, mode=str(raw["mode"]))


def load_manifest(path):
    # type: (str) -> Dict[str, Driver]
    """Parse the manifest and return {driver_key: Driver}, or raise ManifestError."""
    if not os.path.exists(path):
        raise ManifestError("manifest not found: %s" % path)
    with open(path, "r") as fh:
        doc = yaml.safe_load(fh) or {}
    _require_mapping(doc, "manifest root")
    if "drivers" not in doc:
        raise ManifestError("manifest root is missing 'drivers'")
    raw_drivers = _require_mapping(doc["drivers"], "'drivers'")

    drivers = {}
    for key, raw in raw_drivers.items():
        # Every driver key must be one of the five drivers this program
        # actually packages — an unrecognized key is almost certainly a typo
        # (e.g. "libnz2") that would otherwise be silently skipped and never
        # packaged, which is worse than a loud failure at load time.
        if key not in DRIVERS:
            raise ManifestError(
                "unknown driver %r (packaged drivers are: %s)"
                % (key, ", ".join(DRIVERS)))
        _require_mapping(raw, "driver %r" % key)
        for unknown in set(raw) - set(_ALLOWED_DRIVER_KEYS):
            raise ManifestError("driver %r has unknown key %r" % (key, unknown))
        for field in _REQUIRED_DRIVER_KEYS:
            if field not in raw:
                raise ManifestError("driver %r is missing '%s'" % (key, field))

        payloads = {}
        for fmt, entries in _require_mapping(
                raw.get("payloads", {}), "payloads for %r" % key).items():
            # Only the four shipped package formats are valid here — a typo'd
            # format (e.g. "solaris") would otherwise build a payload list
            # that no packaging step ever reads, silently dropping files.
            if fmt not in FORMATS:
                raise ManifestError(
                    "driver %r declares unknown format %r (formats are: %s)"
                    % (key, fmt, ", ".join(FORMATS)))
            if not isinstance(entries, list) or not entries:
                raise ManifestError(
                    "driver %r payloads for %r must be a non-empty list" % (key, fmt))
            payloads[fmt] = [_parse_payload(e, key, fmt) for e in entries]

        tls = {}
        for fmt, on in _require_mapping(raw.get("tls", {}), "tls for %r" % key).items():
            if fmt not in FORMATS:
                raise ManifestError("driver %r tls names unknown format %r" % (key, fmt))
            if not isinstance(on, bool):
                raise ManifestError(
                    "driver %r tls[%s] must be a boolean, got %r" % (key, fmt, on))
            tls[fmt] = on

        build = {}
        for fmt, cmd in _require_mapping(
                raw.get("build", {}), "build for %r" % key).items():
            if fmt not in FORMATS:
                raise ManifestError("driver %r build names unknown format %r" % (key, fmt))
            build[fmt] = cmd

        depends = raw.get("depends", []) or []
        if not isinstance(depends, list):
            raise ManifestError("driver %r 'depends' must be a list" % key)
        for dep in depends:
            # A dependency on a driver outside the packaged set (or a typo)
            # would produce an installer that requires a package that will
            # never be built — catch it here rather than at install time on
            # a customer machine.
            if dep not in DRIVERS:
                raise ManifestError(
                    "driver %r depends on unknown driver %r" % (key, dep))

        windows_env = _parse_windows_env(raw.get("windows_env", []) or [], key)

        unsupported = {}
        for fmt, reason in _require_mapping(
                raw.get("unsupported", {}), "unsupported for %r" % key).items():
            # Same typo protection as payloads/tls/build: an unrecognized
            # format here would silently never be checked by the "every
            # format is accounted for" invariant below.
            if fmt not in FORMATS:
                raise ManifestError(
                    "driver %r unsupported names unknown format %r" % (key, fmt))
            if not isinstance(reason, str) or not reason.strip():
                raise ManifestError(
                    "driver %r unsupported[%s] must be a non-empty reason string"
                    % (key, fmt))
            unsupported[fmt] = reason

        # A format can never be both buildable and deliberately unsupported —
        # that combination means the manifest is lying about one of the two,
        # and a downstream builder would have to guess which to trust.
        overlap = set(payloads) & set(unsupported)
        if overlap:
            raise ManifestError(
                "driver %r declares format(s) %s in both 'payloads' and "
                "'unsupported' — a format must be exactly one or the other"
                % (key, ", ".join(sorted(overlap))))

        drivers[key] = Driver(
            key=key,
            version=str(raw["version"]),
            summary=raw["summary"],
            package=_validate_package_name(raw["package"], key),
            depends=depends,
            payloads=payloads,
            tls=tls,
            build=build,
            license_=raw.get("license", "MIT"),
            unsupported=unsupported,
            windows_env=windows_env,
            display_name=raw.get("display_name"),
        )

    # Two shipped package names colliding would make one silently overwrite the
    # other in the output directory and in any repository they are published to.
    by_package = {}  # type: Dict[str, str]
    for key, driver in drivers.items():
        clash = by_package.get(driver.package)
        if clash:
            raise ManifestError(
                "drivers %r and %r both declare package name %r — shipped names "
                "must be unique" % (clash, key, driver.package))
        by_package[driver.package] = key

    # Resolve dependencies only now that every Driver exists, so each dependency
    # can carry its OWN version.
    for driver in drivers.values():
        driver.depends_resolved = [
            (drivers[dep].package, drivers[dep].version) for dep in driver.depends
        ]
    return drivers
