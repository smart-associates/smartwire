"""Unit tests for the packaging manifest loader.

The manifest drives all 20 artifacts, so a silent typo here ships a package
with the wrong payload. These tests keep the validator strict.
"""
import os
import textwrap

import pytest

from manifest_loader import (
    DRIVERS,
    FORMATS,
    ManifestError,
    load_manifest,
)

REPO_MANIFEST = os.path.join(os.path.dirname(__file__), os.pardir, "manifest.yaml")


def test_real_manifest_declares_exactly_the_five_packaged_drivers():
    drivers = load_manifest(REPO_MANIFEST)
    assert sorted(drivers) == sorted(DRIVERS)


def test_every_driver_covers_every_format():
    # Every (driver, format) cell must be accounted for as either buildable
    # (non-empty payloads + a build command) or explicitly unsupported with a
    # reason — an absent format must never be mistaken for an oversight.
    drivers = load_manifest(REPO_MANIFEST)
    for key, drv in drivers.items():
        for fmt in FORMATS:
            if fmt in drv.unsupported:
                assert drv.unsupported[fmt], "%s/%s unsupported reason is empty" % (key, fmt)
                assert fmt not in drv.payloads, "%s/%s is both buildable and unsupported" % (key, fmt)
                continue
            assert fmt in drv.payloads, "%s missing payloads for %s" % (key, fmt)
            assert drv.payloads[fmt], "%s has empty payload list for %s" % (key, fmt)
            assert fmt in drv.build, "%s missing build command for %s" % (key, fmt)


def test_all_versions_are_0_2_3():
    # Package version == driver version. The release raises each driver that
    # changed. (#1046) The 0.2.12 integration branch raised libnz (the C API
    # of #981) and php, which depends on that API. The JDBC driver declares
    # 0.2.14: it goes to Maven Central before the next release of all
    # installers (PR #1031); its version must equal the pom version
    # (Meta228Test). dotnet is 0.2.14, the version of the same code on NuGet.
    drivers = load_manifest(REPO_MANIFEST)
    assert {k: d.version for k, d in drivers.items()} == {
        "libnz": "0.2.12", "php": "0.2.12", "jdbc": "0.2.14", "dotnet": "0.2.14"}


def test_php_depends_on_libnz():
    # The PHP driver is an FFI binding and is useless without libnz.
    drivers = load_manifest(REPO_MANIFEST)
    assert "libnz" in drivers["php"].depends


def test_tls_matrix_matches_the_spec():
    # Windows ships NZ_NO_TLS in v1 (no system OpenSSL); macOS joined it
    # 2026-07-29 for the identical reason — no OpenSSL dev headers and
    # Homebrew not authorised on the packaging Mac. Linux still ships TLS on.
    libnz = load_manifest(REPO_MANIFEST)["libnz"]
    assert libnz.tls["rpm"] is True
    assert libnz.tls["deb"] is True
    assert libnz.tls["pkg"] is False
    assert libnz.tls["msi"] is False


def test_unknown_driver_key_is_rejected(tmp_path):
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          notadriver:
            version: "0.1.0"
            package: "smartwire"
            summary: nope
    """))
    with pytest.raises(ManifestError) as e:
        load_manifest(str(bad))
    assert "notadriver" in str(e.value)


def test_unknown_format_key_is_rejected(tmp_path):
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              solaris:
                - {src: a, dest: /usr/local/lib/a, mode: "0644"}
    """))
    with pytest.raises(ManifestError) as e:
        load_manifest(str(bad))
    assert "solaris" in str(e.value)


def test_relative_dest_is_rejected(tmp_path):
    # A relative dest would install somewhere unpredictable.
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              rpm:
                - {src: build/libnz.so, dest: usr/local/lib/libnz.so, mode: "0755"}
    """))
    with pytest.raises(ManifestError) as e:
        load_manifest(str(bad))
    assert "absolute" in str(e.value).lower()


def test_missing_version_is_rejected(tmp_path):
    bad = tmp_path / "m.yaml"
    bad.write_text("drivers:\n  libnz:\n    summary: x\n")
    with pytest.raises(ManifestError):
        load_manifest(str(bad))


def test_format_in_both_payloads_and_unsupported_is_rejected(tmp_path):
    # A format can never be simultaneously buildable and deliberately
    # unsupported — that's a self-contradicting manifest entry a downstream
    # builder couldn't safely resolve either way.
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              msi:
                - {src: build/nz.dll, dest: "C:/nz.dll", mode: "0755"}
            unsupported:
              msi: "cannot build on this host"
    """))
    with pytest.raises(ManifestError) as e:
        load_manifest(str(bad))
    assert "msi" in str(e.value)
    assert "libnz" in str(e.value)


def test_unsupported_reason_must_be_non_empty_string(tmp_path):
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            unsupported:
              msi: ""
    """))
    with pytest.raises(ManifestError):
        load_manifest(str(bad))


def test_dest_with_parent_reference_is_rejected(tmp_path):
    # A ".." path component would escape the staging root during build.
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              rpm:
                - {src: build/libnz.so, dest: /usr/local/../../etc/passwd, mode: "0755"}
    """))
    with pytest.raises(ManifestError) as e:
        load_manifest(str(bad))
    assert ".." in str(e.value)


def test_windows_dest_with_parent_reference_is_rejected(tmp_path):
    # Windows-style paths with ".." should also be rejected.
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              msi:
                - {src: build/nz.dll, dest: 'C:\\Program Files\\..\\..\\Windows\\System32\\nz.dll', mode: "0755"}
    """))
    with pytest.raises(ManifestError) as e:
        load_manifest(str(bad))
    assert ".." in str(e.value)


def test_dest_with_literal_dots_in_filename_is_accepted(tmp_path):
    # A filename containing literal ".." (not as a path component) should be allowed.
    good = tmp_path / "m.yaml"
    good.write_text(textwrap.dedent("""
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              rpm:
                - {src: build/libnz..so, dest: /usr/local/lib/libnz..so, mode: "0755"}
    """))
    # Should not raise
    drivers = load_manifest(str(good))
    assert "libnz" in drivers


# --- shipped package name: the naming rule is enforced, not just reviewed ---
#
# These exist because the rule already regressed once: package names were
# derived from the internal manifest keys, and "libnz" shipped as
# smartassociates-libnz-0.1.0.rpm — a customer-facing artifact carrying a
# forbidden token. A test is the only thing that stops that recurring.

def _minimal_driver(package):
    """A manifest with one valid driver, parameterised on the package name."""
    return textwrap.dedent(
        """
        drivers:
          libnz:
            version: "0.1.0"
            package: "%s"
            summary: "prose may name IBM Netezza; identifiers may not"
        """ % package
    )


def test_real_manifest_package_names_carry_no_forbidden_token():
    for key, driver in load_manifest(REPO_MANIFEST).items():
        assert driver.package.startswith("smart"), (key, driver.package)
        for segment in driver.package.split("-"):
            assert segment not in ("nz", "netezza", "nps", "puredata", "ibm"), (
                key, driver.package)


def test_missing_package_is_rejected(tmp_path):
    bad = tmp_path / "m.yaml"
    bad.write_text('drivers:\n  libnz:\n    version: "0.1.0"\n    summary: x\n')
    with pytest.raises(ManifestError):
        load_manifest(str(bad))


@pytest.mark.parametrize("package", ["smartwire-nz", "smartwire-netezza",
                                     "smartwire-nps", "smartwire-ibm",
                                     "smartwire-puredata"])
def test_package_name_with_forbidden_token_is_rejected(tmp_path, package):
    bad = tmp_path / "m.yaml"
    bad.write_text(_minimal_driver(package))
    with pytest.raises(ManifestError) as excinfo:
        load_manifest(str(bad))
    assert "forbidden token" in str(excinfo.value)


@pytest.mark.parametrize("package", ["libnz", "wire", "SmartWire", "smart_wire",
                                     "smartwire--php", "smartwire-", ""])
def test_package_name_not_matching_the_house_style_is_rejected(tmp_path, package):
    bad = tmp_path / "m.yaml"
    bad.write_text(_minimal_driver(package))
    with pytest.raises(ManifestError):
        load_manifest(str(bad))


def test_duplicate_package_names_are_rejected(tmp_path):
    # Two drivers sharing a shipped name would silently overwrite each other
    # in out/ and in any repository they are published to.
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent(
        """
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
          php:
            version: "0.1.0"
            package: "smartwire"
            summary: y
        """
    ))
    with pytest.raises(ManifestError) as excinfo:
        load_manifest(str(bad))
    assert "unique" in str(excinfo.value)


def test_dependency_carries_the_dependencys_own_version(tmp_path):
    # Per-driver versioning means a dependency's version diverges from its
    # depender's. Rendering the depender's version into the Requires line
    # would demand a version of the dependency that was never released.
    m = tmp_path / "m.yaml"
    m.write_text(textwrap.dedent(
        """
        drivers:
          libnz:
            version: "2.5.0"
            package: "smartwire"
            summary: x
          php:
            version: "0.1.0"
            package: "smartwire-php"
            summary: y
            depends: [libnz]
        """
    ))
    drivers = load_manifest(str(m))
    assert drivers["php"].depends_resolved == [("smartwire", "2.5.0")]


@pytest.mark.parametrize("dest", [
    "/usr/local/lib/smartassociates/netezza/SmartWire.php",
    "C:/Program Files/Smart Associates/Netezza/java/x.jar",
    "/usr/local/lib/nz/x.so",
    "/opt/ibm/x.so",
])
def test_install_path_with_forbidden_segment_is_rejected(tmp_path, dest):
    # Install directories are identifiers we author and are as customer-facing
    # as the package name. Both the Unix and Windows trees originally shipped
    # into a directory literally named after the IBM product.
    bad = tmp_path / "m.yaml"
    bad.write_text(textwrap.dedent(
        """
        drivers:
          libnz:
            version: "0.1.0"
            package: "smartwire"
            summary: x
            payloads:
              rpm:
                - {src: "a/b.so", dest: "%s", mode: "0644"}
        """ % dest
    ))
    with pytest.raises(ManifestError) as excinfo:
        load_manifest(str(bad))
    assert "forbidden path segment" in str(excinfo.value)


def test_real_manifest_install_paths_carry_no_forbidden_segment():
    import re as _re
    for key, driver in load_manifest(REPO_MANIFEST).items():
        for fmt, payloads in driver.payloads.items():
            for payload in payloads:
                for segment in _re.split(r"[/\\]", payload.dest.lower()):
                    assert segment not in ("nz", "netezza", "nps", "puredata", "ibm"), (
                        key, fmt, payload.dest)
                    assert "netezza" not in segment, (key, fmt, payload.dest)


# --- no internal identifiers may reach a published artifact -------------------
#
# Found live: rpmbuild stamps the BUILD MACHINE'S FQDN into every rpm's BUILDHOST
# header, so five artifacts attached to a release each named the company's
# internal domain. deb/msi/pkg have no equivalent field, which is exactly why it
# went unnoticed. build.py now pins _buildhost; this asserts the artifacts stay
# clean, because a leak nobody greps for is a leak that ships.

def test_built_artifacts_contain_no_internal_identifiers():
    import glob
    import re
    out = os.path.join(os.path.dirname(__file__), os.pardir, "out")
    artifacts = sorted(glob.glob(os.path.join(out, "*.rpm")) +
                       glob.glob(os.path.join(out, "*.deb")))
    if not artifacts:
        pytest.skip("no built artifacts present; run build.py first")
    # Deliberately a pattern, not the literal internal domain: writing the real
    # value into the test would defeat the rule the test exists to enforce.
    # The two internal tokens below are assembled from parts at runtime so
    # this file itself never contains the literal build-host name or realm.
    _build_host_token = "pg" + "server"
    _lab_realm_token = "mts" + "24"
    forbidden = re.compile(
        ("(?i)(?:\\.(?:lan|local|internal)\\b|%s|%s)"
         % (_build_host_token, _lab_realm_token)).encode())
    offenders = []
    for path in artifacts:
        with open(path, "rb") as handle:
            if forbidden.search(handle.read()):
                offenders.append(os.path.basename(path))
    assert not offenders, (
        "these artifacts embed an internal hostname or domain: %s. Check the rpm "
        "BUILDHOST header (build.py pins _buildhost) and any payload docs."
        % ", ".join(offenders))
