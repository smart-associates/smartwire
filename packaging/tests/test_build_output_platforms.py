"""Build outputs are compared per build platform (rpm/deb/msi on Linux, pkg
on the Mac); a substituted copy within one platform still fails."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import verify_installers as vi  # noqa: E402


def test_mismatch_within_one_platform_fails():
    seen = {"lib.a (linux build)": {"aa": ["x.rpm"], "bb": ["x.deb"]}}
    assert vi.build_output_mismatches(seen)


def test_native_outputs_of_two_platforms_do_not_collide():
    seen = {"lib.a (linux build)": {"aa": ["x.rpm", "x.deb"]},
            "lib.a (darwin build)": {"bb": ["x.pkg"]}}
    assert vi.build_output_mismatches(seen) == []


def test_every_format_has_a_build_platform():
    assert set(vi._BUILD_PLATFORM) == {"rpm", "deb", "msi", "pkg"}
