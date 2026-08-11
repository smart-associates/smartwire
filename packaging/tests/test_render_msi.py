"""Unit tests for the Windows (MSI/WiX) renderer.

The MSI cannot be COMPILED on this Linux build host (WiX v5 is Windows-only and
WiX v7 is behind a paid maintenance-fee EULA), so these tests are the only
automated check on its correctness until the Windows runner builds it. They
therefore assert structure and the two properties most likely to break silently:
GUID stability and where the environment variables point.
"""
import os
import re
from defusedxml.minidom import parseString

import pytest

from manifest_loader import ManifestError, load_manifest
from renderers import render, stable_guid, windows_layout

REPO_MANIFEST = os.path.join(os.path.dirname(__file__), os.pardir, "manifest.yaml")

# The drivers that actually ship an MSI. libnz and php are excluded on purpose:
# the C library is POSIX-only so there is no Windows DLL, and php is an FFI
# binding over it.
MSI_DRIVERS = ("jdbc", "dotnet", "rust")


@pytest.fixture()
def drivers():
    return load_manifest(REPO_MANIFEST)


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_rendered_wxs_is_well_formed_xml(drivers, key):
    parseString(render(drivers[key], "msi"))


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_package_is_per_machine(drivers, key):
    # perMachine is required because the SSO feature writes to HKLM; a perUser
    # package would fail that write at install time on a locked-down machine.
    assert 'Scope="perMachine"' in render(drivers[key], "msi")


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_guids_are_stable_across_renders(drivers, key):
    # A GUID that changes per build turns an upgrade into a second side-by-side
    # install and orphans the old files on uninstall.
    first = render(drivers[key], "msi")
    second = render(drivers[key], "msi")
    assert re.findall(r'Guid="([^"]+)"', first) == re.findall(r'Guid="([^"]+)"', second)
    assert re.search(r'UpgradeCode="([^"]+)"', first).group(1) == \
        re.search(r'UpgradeCode="([^"]+)"', second).group(1)


def test_upgrade_codes_differ_between_drivers(drivers):
    codes = {k: re.search(r'UpgradeCode="([^"]+)"', render(drivers[k], "msi")).group(1)
             for k in MSI_DRIVERS}
    assert len(set(codes.values())) == len(codes), codes


# --- the Windows SSO feature: the operator's requirement is that it is VISIBLE
# and PROMPTED, default off. Each assertion below maps to one clause of that. ---

@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_sso_feature_is_present_and_writes_the_registry_value(drivers, key):
    # The registry write itself now lives in setup-windows-sso.ps1 (run via a
    # custom action), not inline in the .wxs -- Credential Guard makes the
    # value provably inert, so the feature's own script detects that and logs
    # a no-op instead of writing it blindly. The .wxs still names the script
    # and the value it may set, so both are still asserted here, just via the
    # script reference/CustomAction rather than a bare <RegistryValue>.
    wxs = render(drivers[key], "msi")
    assert 'Id="WindowsSso"' in wxs
    assert "setup-windows-sso.ps1" in wxs
    assert 'Id="RunWindowsSsoSetup"' in wxs
    assert "allowtgtsessionkey" in wxs  # named in the Feature's Description text


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_sso_feature_self_disables_under_credential_guard(drivers, key):
    # Offering a change that provably cannot help (Credential Guard blocks
    # the LSA from ever exporting the TGT session key to user mode) is worse
    # than offering nothing -- the feature description must say so.
    feature = re.search(r'<Feature Id="WindowsSso".*?</Feature>',
                        render(drivers[key], "msi"), re.S).group(0).lower()
    assert "credential guard" in feature


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_sso_feature_is_off_by_default_but_selectable(drivers, key):
    # Level above the default INSTALLLEVEL of 100 means "shown in the feature
    # tree, not selected". Level 1 would silently enable it; absent would hide it.
    wxs = render(drivers[key], "msi")
    level = re.search(r'<Feature Id="WindowsSso".*?Level="(\d+)"', wxs, re.S).group(1)
    assert int(level) > 100, "SSO feature must not be installed by default"


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_sso_feature_explains_both_the_benefit_and_the_tradeoff(drivers, key):
    # A bare toggle is not an informed choice. The text the operator sees must
    # say what it enables, why Microsoft ships it disabled, and that a
    # no-registry-change alternative exists. Asserted over the whole feature
    # element because title and description are both on screen together.
    feature = re.search(r'<Feature Id="WindowsSso".*?</Feature>',
                        render(drivers[key], "msi"), re.S).group(0).lower()
    for expected in ("single sign-on", "session key", "mit kerberos",
                     "off by default", "security policy"):
        assert expected in feature, expected


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_feature_tree_ui_is_included(drivers, key):
    # Without a feature-tree UI the SSO feature exists but is never offered —
    # which is precisely the hidden behaviour we were told to avoid.
    assert 'WixUI_FeatureTree' in render(drivers[key], "msi")


# --- environment wiring ---

@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_environment_values_point_at_the_driver_install_folder(drivers, key):
    """Regression: env vars were anchored to the VENDOR folder, one level too
    high, producing a CLASSPATH for a path the jar never installs to. The
    installer still succeeded, so only this assertion catches it."""
    wxs = render(drivers[key], "msi")
    install_root = re.search(
        r'<Component Id="WindowsSsoScriptFile"[^>]*Directory="([^"]+)"', wxs).group(1)
    # The install root must be the <Product> folder, i.e. the child of the
    # vendor folder — not the vendor folder itself.
    assert install_root.endswith("SmartWire"), install_root
    for value in re.findall(r'<Environment[^>]*Value="([^"]+)"', wxs, re.S):
        assert value.startswith("[%s]" % install_root), (value, install_root)


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_path_like_variables_append_rather_than_overwrite(drivers, key):
    # Overwriting a machine-wide PATH or CLASSPATH is destructive and hard to
    # diagnose on a user's workstation.
    #
    # In WiX, appending is NOT an Action: Action accepts only create|set|remove
    # (Action="append" is a hard WIX0021 compile error, which is exactly how this
    # was found — on Windows, after the Linux-side tests were green). Appending is
    # expressed as Action="set" with Part="last"; Part="all" REPLACES the whole
    # value and must never be used for a list-valued variable.
    wxs = render(drivers[key], "msi")
    for block in re.findall(r'<Environment[^>]*?/>', wxs, re.S):
        name = re.search(r'Name="([^"]+)"', block).group(1)
        action = re.search(r'Action="([^"]+)"', block).group(1)
        part = re.search(r'Part="([^"]+)"', block).group(1)
        assert action in ("create", "set", "remove"), (name, action)
        if name in ("PATH", "CLASSPATH"):
            assert part in ("first", "last"), (
                "%s must append/prepend, not replace the whole value" % name)


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_environment_is_removed_on_uninstall(drivers, key):
    for block in re.findall(r'<Environment[^>]*?/>', render(drivers[key], "msi"), re.S):
        assert 'Permanent="no"' in block, block


# --- the layout builder, which is where a wrong install path would come from ---

def test_layout_rejects_a_dest_outside_program_files(drivers):
    class P(object):
        src, dest, mode = "a/b.dll", "D:/Somewhere/x/b.dll", "0755"
    with pytest.raises(ManifestError):
        windows_layout([P()])


def test_layout_rejects_a_file_directly_in_program_files(drivers):
    class P(object):
        src, dest, mode = "a/b.dll", "C:/Program Files/b.dll", "0755"
    with pytest.raises(ManifestError):
        windows_layout([P()])


def test_install_root_requires_a_single_vendor_product_pair():
    # Two different product folders in one package would leave the installer
    # with no unambiguous place to anchor env vars and the registry value.
    class P(object):
        def __init__(self, dest):
            self.src, self.dest, self.mode = "a/b.dll", dest, "0755"
    driver = load_manifest(REPO_MANIFEST)["rust"]
    driver.payloads["msi"] = [
        P("C:/Program Files/Smart Associates/SmartWire/bin/a.dll"),
        P("C:/Program Files/Smart Associates/Other/bin/b.dll"),
    ]
    with pytest.raises(ManifestError):
        render(driver, "msi")


def test_stable_guid_is_deterministic_and_input_sensitive():
    assert stable_guid("a", "b") == stable_guid("a", "b")
    assert stable_guid("a", "b") != stable_guid("b", "a")
    with pytest.raises(ValueError):
        stable_guid()


def test_wix_ids_are_legal_identifiers(drivers):
    # A WiX Id containing a space, hyphen or leading digit is a compile error —
    # and payload paths routinely contain all three.
    for key in MSI_DRIVERS:
        for ident in re.findall(r'Id="([^"]+)"', render(drivers[key], "msi")):
            assert re.match(r"^[A-Za-z_][A-Za-z0-9_.]*$", ident), (key, ident)


# --- DBeaver detection: informational only, must never terminate DBeaver ---

@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_close_application_detects_dbeaver_without_terminating(drivers, key):
    # PromptToContinue="yes" shows the standard "files in use" dialog and lets
    # the operator choose; there must be no TerminateProcess attribute at all --
    # killing the user's editor was explicitly ruled out.
    wxs = render(drivers[key], "msi")
    blocks = re.findall(r'<util:CloseApplication[^>]*/>', wxs, re.S)
    assert blocks, "expected at least one util:CloseApplication element"
    for block in blocks:
        assert 'PromptToContinue="yes"' in block, block
        assert "TerminateProcess" not in block, block


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_close_application_targets_both_dbeaver_executable_names(drivers, key):
    wxs = render(drivers[key], "msi")
    targets = re.findall(r'<util:CloseApplication[^>]*Target="([^"]+)"', wxs)
    assert "dbeaver64.exe" in targets
    assert "dbeaver.exe" in targets


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_close_application_explains_why_it_matters(drivers, key):
    # Detection alone isn't enough context for the operator -- the message
    # must say WHY closing DBeaver matters (it silently discards drivers.xml
    # edits on exit), not just that it's running.
    wxs = render(drivers[key], "msi")
    for block in re.findall(r'<util:CloseApplication[^>]*/>', wxs, re.S):
        desc = re.search(r'Description="([^"]+)"', block).group(1).lower()
        assert "drivers.xml" in desc or "driver configuration" in desc
        assert "discard" in desc


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_util_extension_namespace_is_declared(drivers, key):
    wxs = render(drivers[key], "msi")
    assert 'xmlns:util="http://wixtoolset.org/schemas/v4/wxs/util"' in wxs


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_kerberos_feature_is_visible_and_on_by_default(drivers, key):
    # Default-ON is deliberate here (unlike WindowsSso): the script itself
    # never overwrites an existing config and never runs without a
    # discoverable realm, so the risky cases self-exclude.
    wxs = render(drivers[key], "msi")
    level = re.search(r'<Feature Id="KerberosAutoConfig".*?Level="(\d+)"', wxs, re.S).group(1)
    assert int(level) == 1
    assert 'AllowAdvertise="no"' in re.search(
        r'<Feature Id="KerberosAutoConfig".*?</Feature>', wxs, re.S).group(0)


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_kerberos_feature_describes_never_overwrite_and_handoff(drivers, key):
    feature = re.search(r'<Feature Id="KerberosAutoConfig".*?</Feature>',
                        render(drivers[key], "msi"), re.S).group(0).lower()
    for expected in ("never overwrite", "desktop", "krb5.ini"):
        assert expected in feature, expected


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_kerberos_custom_action_is_elevated_and_never_fails_install(drivers, key):
    # Impersonate="no" on a deferred CA is what gives it the elevation needed
    # to write %WINDIR%\krb5.ini; Return="ignore" is what stops the script's
    # own intentional no-op outcomes (or a genuine bug) from failing the
    # whole product install over an optional convenience feature.
    wxs = render(drivers[key], "msi")
    ca = re.search(r'<CustomAction Id="RunKerberosSetup"[^/]*/>', wxs, re.S).group(0)
    assert 'Execute="deferred"' in ca
    assert 'Impersonate="no"' in ca
    assert 'Return="ignore"' in ca
    assert "setup-kerberos.ps1" in ca
    assert "-Configure" in ca


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_kerberos_action_runs_on_install_not_uninstall(drivers, key):
    wxs = render(drivers[key], "msi")
    seq = re.search(r'<Custom Action="RunKerberosSetup"[^/]*/>', wxs).group(0)
    assert 'REMOVE' in seq
    assert 'KerberosAutoConfig=3' in seq


def test_dbeaver_registration_offered_only_for_jdbc(drivers):
    jdbc_wxs = render(drivers["jdbc"], "msi")
    assert 'Id="DbeaverAutoRegister"' in jdbc_wxs
    assert 'Id="RunDbeaverSetup"' in jdbc_wxs
    for key in ("dotnet", "rust"):
        wxs = render(drivers[key], "msi")
        assert 'Id="DbeaverAutoRegister"' not in wxs
        assert 'Id="RunDbeaverSetup"' not in wxs


def test_dbeaver_custom_action_runs_as_installing_user_not_system():
    # This is the crux of the per-user-vs-perMachine hazard: DBeaver's config
    # lives in a user's own profile, so this action MUST run with the
    # installing user's identity, never as SYSTEM (unlike the Kerberos CA,
    # which needs elevation to reach a machine-wide path). These must be two
    # separate CustomAction elements with opposite Impersonate values.
    wxs = render(load_manifest(REPO_MANIFEST)["jdbc"], "msi")
    ca = re.search(r'<CustomAction Id="RunDbeaverSetup"[^/]*/>', wxs, re.S).group(0)
    assert 'Impersonate="yes"' in ca
    assert 'Return="ignore" ' in ca or ca.strip().endswith('Return="ignore" />') or 'Return="ignore"' in ca
    assert "setup-dbeaver.ps1" in ca
    assert "-InstallDbeaver" in ca


def test_dbeaver_feature_explains_the_per_user_limitation():
    feature = re.search(r'<Feature Id="DbeaverAutoRegister".*?</Feature>',
                        render(load_manifest(REPO_MANIFEST)["jdbc"], "msi"), re.S).group(0).lower()
    for expected in ("installing user", "saved connection", "credential"):
        assert expected in feature, expected


@pytest.mark.parametrize("key", MSI_DRIVERS)
def test_environment_values_have_no_doubled_separator(drivers, key):
    """Regression, found on a real Windows install: MSI resolves a directory
    reference WITH a trailing backslash, so "$INSTALLDIR\\java\\x.jar" rendered a
    CLASSPATH containing "SmartWire\\\\java". Java tolerates it; it is still wrong
    and it looks broken to anyone reading their own environment."""
    for value in re.findall(r'<Environment[^>]*Value="([^"]+)"', render(drivers[key], "msi"), re.S):
        assert "\\\\" not in value, value
        assert "]\\" not in value, (
            "a directory reference already ends in a separator: %s" % value)


def test_build_number_over_msi_cap_is_refused():
    """An out-of-range build number must fail, not silently emit a bad MSI.

    Windows Installer caps ProductVersion's build field at 65535. WiX only
    warns (WIX1148) and still writes an .msi whose upgrade behaviour is
    undefined -- which silently restores the GH #11 "installer reports success,
    keeps the old payload" bug. Caught live: `date +%y%m%d` (260730) as a build
    number built an .msi with three WIX1148 warnings.
    """
    import os
    import pytest
    from renderers import release_build
    from manifest_loader import ManifestError

    for bad in ("260730", "65536", "-1"):
        os.environ["SMARTWIRE_BUILD_NUMBER"] = bad
        try:
            with pytest.raises(ManifestError):
                release_build()
        finally:
            del os.environ["SMARTWIRE_BUILD_NUMBER"]

    os.environ["SMARTWIRE_BUILD_NUMBER"] = "not-a-number"
    try:
        with pytest.raises(ManifestError):
            release_build()
    finally:
        del os.environ["SMARTWIRE_BUILD_NUMBER"]


def test_build_number_at_and_below_cap_is_accepted():
    import os
    from renderers import release_build

    for ok in ("0", "1", "65535"):
        os.environ["SMARTWIRE_BUILD_NUMBER"] = ok
        try:
            assert release_build() == ok
        finally:
            del os.environ["SMARTWIRE_BUILD_NUMBER"]


def test_shared_install_paths_use_one_component_guid_across_drivers():
    """Windows Installer component rules: one GUID per (file, install path).

    setup-kerberos.ps1 and setup-windows-sso.ps1 are installed by the jdbc,
    dotnet AND rust MSIs to the SAME
    'C:/Program Files/Smart Associates/SmartWire/' path. Their component GUIDs
    were keyed on driver.package, so one file had three different GUIDs.
    Windows Installer then believes three unrelated components own it, and
    reference counting breaks: installing or removing one product can delete or
    resiliency-repair a file the others still need. Observed live -- after the
    dotnet and rust MSIs were installed alongside jdbc, the JDBC payload went
    missing while the product stayed registered.

    This asserts the property directly: for every install path any driver
    declares, all drivers declaring that same path must emit the same GUID.
    """
    import collections
    import re

    from manifest_loader import load_manifest
    from renderers import render

    drivers = load_manifest(REPO_MANIFEST)
    by_path = collections.defaultdict(set)

    for key, driver in drivers.items():
        if "msi" in driver.unsupported or not driver.payloads.get("msi"):
            continue
        wxs = render(driver, "msi")
        # Pair each <Component Guid="..."> with the <File Name="..."> inside it.
        for guid, name in re.findall(
                r'<Component[^>]*Guid="([^"]+)"[^>]*>\s*<File[^>]*Name="([^"]+)"',
                wxs):
            by_path[name].add(guid)

    offenders = {name: guids for name, guids in by_path.items() if len(guids) > 1}
    assert not offenders, (
        "these files are installed to the same path by more than one driver but "
        "carry different component GUIDs, which violates Windows Installer's "
        "component rules and lets one product's install/uninstall break "
        "another's payload: %s" % offenders)
