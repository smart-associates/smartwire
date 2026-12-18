"""The native package smartwire-speedups: python_packages.py check-native
refuses a wheel set that is not releasable, and
.github/workflows/pypi-speedups-publish.yml builds every platform, tests each
wheel and publishes only after all jobs pass, from its own environment.

Each refusal test builds a fake wheel set that breaks one rule.
"""
import importlib.util
import pathlib
import re
import sys
import types
import zipfile

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / ".github/workflows/pypi-speedups-publish.yml"
PURE_WORKFLOW = ROOT / ".github/workflows/pypi-publish.yml"
CI = ROOT / ".github/workflows/ci.yml"
SRC = ROOT / "smartwire-drivers/smartwire-python/speedups"

_spec = importlib.util.spec_from_file_location("python_packages", ROOT / "scripts/ci/python_packages.py")
pp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pp)

V = "0.2.15"
PLATFORMS = ["manylinux2014_x86_64.manylinux_2_17_x86_64",
             "manylinux2014_aarch64.manylinux_2_17_aarch64",
             "macosx_10_12_x86_64", "macosx_11_0_arm64", "win_amd64"]
CLASSIFIERS = ["Development Status :: 4 - Beta", "Programming Language :: Python :: 3"]


@pytest.fixture(autouse=True)
def fake_trove(monkeypatch):
    mod = types.ModuleType("trove_classifiers")
    mod.classifiers = set(CLASSIFIERS)
    monkeypatch.setitem(sys.modules, "trove_classifiers", mod)


def _metadata(**change):
    f = {
        "Name": "smartwire-speedups", "Version": V,
        "Summary": "Native decoder for IBM Netezza Performance Server (NPS) and IBM PureData System for Analytics.",
        "Author-email": pp.EMAIL, "Maintainer-email": pp.EMAIL,
        "License-Expression": "Apache-2.0",
        "Project-URL": ["Homepage, " + pp.HOMEPAGE, "Source, " + pp.SOURCE_URL,
                        "Documentation, " + pp.DOCS_PREFIX + "x.md", "Issues, " + pp.ISSUES_URL],
        "Keywords": ",".join(pp.KEYWORDS + ("speedups", "rust", "native")),
        "Classifier": list(CLASSIFIERS),
        "Description-Content-Type": "text/markdown",
    }
    f.update(change)
    lines = ["Metadata-Version: 2.4"]
    for key, value in f.items():
        for v in (value if isinstance(value, list) else [value]):
            lines.append("%s: %s" % (key, v))
    body = ("The accelerator for IBM Netezza Performance Server (NPS) and IBM PureData "
            "System for Analytics.\n\n" + pp.NOTICE + "\n")
    return "\n".join(lines) + "\n\n" + body


def _wheel(dist, platform, tag="cp39-abi3", **change):
    path = dist / ("smartwire_speedups-%s-%s-%s.whl" % (change.get("Version", V), tag, platform))
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("smartwire_speedups-%s.dist-info/METADATA" % change.get("Version", V),
                   _metadata(**change))


def _good(dist, skip=None):
    for p in PLATFORMS:
        if p != skip:
            _wheel(dist, p)
    import io
    import tarfile
    data = ("Metadata-Version: 2.4\nName: smartwire-speedups\nVersion: %s\n\n" % V).encode()
    with tarfile.open(dist / ("smartwire_speedups-%s.tar.gz" % V), "w:gz") as t:
        info = tarfile.TarInfo("smartwire_speedups-%s/PKG-INFO" % V)
        info.size = len(data)
        t.addfile(info, io.BytesIO(data))


def test_the_good_set_passes(tmp_path):
    _good(tmp_path)
    bad, versions = pp.check_native(str(tmp_path), tag="py-vspeedups-" + V)
    assert bad == [] and versions == {"smartwire-speedups": V}


@pytest.mark.parametrize("platform", PLATFORMS)
def test_a_missing_platform_is_refused(tmp_path, platform):
    _good(tmp_path, skip=platform)
    bad, _ = pp.check_native(str(tmp_path))
    assert any("no wheel for" in b for b in bad), bad


def test_a_universal2_wheel_serves_both_macos_architectures(tmp_path):
    _good(tmp_path)
    for f in tmp_path.glob("*macosx*"):
        f.unlink()
    _wheel(tmp_path, "macosx_10_12_universal2")
    assert pp.check_native(str(tmp_path))[0] == []


def test_a_wheel_that_is_not_abi3_is_refused(tmp_path):
    _good(tmp_path)
    _wheel(tmp_path, "win_amd64", tag="cp311-cp311")
    bad, _ = pp.check_native(str(tmp_path))
    assert any("not an abi3 wheel" in b for b in bad), bad


def test_a_missing_sdist_is_refused(tmp_path):
    _good(tmp_path)
    next(tmp_path.glob("*.tar.gz")).unlink()
    bad, _ = pp.check_native(str(tmp_path))
    assert any("0 sdists" in b for b in bad), bad


def test_wheels_with_different_versions_are_refused(tmp_path):
    _good(tmp_path)
    _wheel(tmp_path, "win_amd64", Version="0.2.14")
    bad, _ = pp.check_native(str(tmp_path))
    assert any("different versions" in b for b in bad), bad


@pytest.mark.parametrize("tag,expect", [
    ("py-vspeedups-0.2.14", "does not match the package version: want py-vspeedups-0.2.15"),
    ("py-v0.2.15", "is not the tag of the group speedups"),
    ("py-vasync-0.2.15", "is not the tag of the group speedups"),
])
def test_the_tag_must_be_the_speedups_tag_with_the_version(tmp_path, tag, expect):
    _good(tmp_path)
    bad, _ = pp.check_native(str(tmp_path), tag=tag)
    assert any(expect in b for b in bad), bad


def test_a_broken_metadata_rule_is_refused(tmp_path):
    _good(tmp_path)
    _wheel(tmp_path, "win_amd64", **{"Author-email": "x@example.com"})
    bad, _ = pp.check_native(str(tmp_path))
    assert any("author-email" in b for b in bad), bad


def test_the_version_of_the_wheel_must_be_the_version_of_the_crate(tmp_path, monkeypatch):
    _good(tmp_path)
    crate = tmp_path / "crate" / "smartwire-drivers/smartwire-python/speedups"
    crate.mkdir(parents=True)
    (crate / "Cargo.toml").write_text('[package]\nversion = "0.1.0"\n')
    monkeypatch.setattr(pp, "REPO", str(tmp_path / "crate"))
    bad, _ = pp.check_native(str(tmp_path))
    assert any("Cargo.toml version 0.1.0" in b for b in bad), bad


def test_the_sources_have_one_version_and_it_is_a_release():
    version = re.search(r'^version = "([^"]+)"', (SRC / "pyproject.toml").read_text(), re.M).group(1)
    cargo = re.search(r'^version = "([^"]+)"', (SRC / "Cargo.toml").read_text(), re.M).group(1)
    lock = re.search(r'name = "smartwire-speedups"\nversion = "([^"]+)"', (SRC / "Cargo.lock").read_text()).group(1)
    assert version == cargo == lock
    assert pp.RELEASE.match(version)


def test_the_pure_python_commands_skip_the_native_package():
    names = {p["name"] for p in pp.PURE}
    assert "smartwire-speedups" not in names
    assert {p["name"] for p in pp.NATIVE} == {"smartwire-speedups"}
    assert pp.tag_group("py-vspeedups-0.2.15") == "speedups"
    assert pp.tag_group("py-v0.2.15") == "core"


# ---- the workflow ----

def _wf():
    doc = yaml.safe_load(WORKFLOW.read_text())
    return doc, (doc.get("on") or doc.get(True))


def test_the_workflow_runs_on_its_own_tag_and_dispatch_only():
    _, on = _wf()
    assert on["push"] == {"tags": ["py-vspeedups-*"]}
    assert set(on) == {"push", "workflow_dispatch"}
    assert on["workflow_dispatch"]["inputs"]["index"]["options"] == ["testpypi"]
    pure = yaml.safe_load(PURE_WORKFLOW.read_text())
    assert "!py-vspeedups-*" in (pure.get("on") or pure.get(True))["push"]["tags"]


def test_every_platform_is_built_and_tested_on_its_own_runner():
    doc, _ = _wf()
    rows = doc["jobs"]["build"]["strategy"]["matrix"]["include"]
    assert {r["label"] for r in rows} == {"linux-x86_64", "linux-aarch64", "macos-x86_64",
                                          "macos-arm64", "windows-x86_64"}
    assert doc["jobs"]["build"]["strategy"]["fail-fast"] is False
    # Python 3.9 is not on the ubuntu-latest image (26.04): pin the x86_64 runner.
    runners = {r["label"]: r["os"] for r in rows}
    assert runners["linux-x86_64"] == "ubuntu-24.04"
    assert all(r["os"] != "ubuntu-latest" for r in rows if r["python"] == "3.9")
    runs = "\n".join(s.get("run", "") for s in doc["jobs"]["build"]["steps"])
    # The same command as the CI job, with the extension required.
    assert "SMARTWIRE_REQUIRE_NATIVE=1 python test/native_decode_diff_test.py" in runs
    assert "SMARTWIRE_REQUIRE_NATIVE=1 python test/native_decode_diff_test.py" in CI.read_text()
    assert "--locked" in runs and "--compatibility manylinux2014" in runs


def test_publish_needs_every_build_and_nothing_else_uploads():
    doc, _ = _wf()
    jobs = doc["jobs"]
    assert jobs["publish"]["needs"] == "verify"
    assert set(jobs["verify"]["needs"]) == {"build", "sdist"}
    assert jobs["build"]["needs"] == "check" and jobs["sdist"]["needs"] == "check"
    for name, job in jobs.items():
        uses = [s.get("uses", "") for s in job["steps"]]
        assert any(u.startswith("pypa/gh-action-pypi-publish@") for u in uses) == (name == "publish"), name
    runs = "\n".join(s.get("run", "") for j in jobs.values() for s in j["steps"])
    assert "check-native dist" in runs and "twine check --strict" in runs


def test_only_the_publish_job_gets_the_oidc_token_and_an_environment():
    doc, _ = _wf()
    assert doc["permissions"] == {"contents": "read"}
    for name, job in doc["jobs"].items():
        if name == "publish":
            assert job["permissions"] == {"id-token": "write"}
            env = job["environment"]["name"]
            assert "'pypi-speedups'" in env and "'testpypi-speedups'" in env
            assert "pypi-speedups" == next(p for p in pp.NATIVE)["environment"]
        else:
            assert "permissions" not in job and "environment" not in job, name


def test_a_manual_run_never_publishes_to_pypi():
    doc, _ = _wf()
    step = next(s for s in doc["jobs"]["publish"]["steps"]
                if s.get("uses", "").startswith("pypa/gh-action-pypi-publish@"))
    url = step["with"]["repository-url"]
    assert "github.event_name == 'push' && 'https://upload.pypi.org/legacy/' || 'https://test.pypi.org/legacy/'" in url


def test_every_action_is_pinned_to_a_commit():
    doc, _ = _wf()
    for job in doc["jobs"].values():
        for s in job["steps"]:
            if "uses" in s:
                assert re.match(r"^[\w./-]+@[0-9a-f]{40}$", s["uses"]), s["uses"]


def test_the_tag_check_refuses_a_commit_off_main():
    doc, _ = _wf()
    text = "\n".join(s.get("run", "") for s in doc["jobs"]["check"]["steps"])
    assert "merge-base --is-ancestor" in text and "group --tag" in text


def test_a_missing_cargo_version_is_refused(tmp_path, monkeypatch):
    _good(tmp_path)
    crate = tmp_path / "crate" / "smartwire-drivers/smartwire-python/speedups"
    crate.mkdir(parents=True)
    (crate / "Cargo.toml").write_text("[package]\nname = \"x\"\n")
    monkeypatch.setattr(pp, "REPO", str(tmp_path / "crate"))
    bad, _ = pp.check_native(str(tmp_path))
    assert any("no version in" in b for b in bad), bad
    (crate / "Cargo.toml").unlink()
    bad, _ = pp.check_native(str(tmp_path))
    assert any("cannot read" in b for b in bad), bad


def test_the_sdist_wheel_runs_the_differential_test():
    doc, _ = _wf()
    runs = "\n".join(s.get("run", "") for s in doc["jobs"]["sdist"]["steps"])
    assert "SMARTWIRE_REQUIRE_NATIVE=1 python test/native_decode_diff_test.py" in runs
    assert "from-sdist-wheel" in runs.split("native_decode_diff_test")[0].split("pip install")[-1]
    build = "\n".join(s.get("run", "") for s in doc["jobs"]["build"]["steps"])
    assert "rustc -V" in build
