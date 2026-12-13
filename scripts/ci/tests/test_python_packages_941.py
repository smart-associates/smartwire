"""#941: the PyPI checks of scripts/ci/python_packages.py fire, and
.github/workflows/pypi-publish.yml publishes each package from its own
environment with the least permissions.

Each refusal test builds a fake wheel set that breaks one rule and asserts
that check() or match() names it. A test that passes the good set proves
the rules do not refuse the real metadata shape.
"""
import importlib.util
import pathlib
import sys
import types
import zipfile

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / ".github/workflows/pypi-publish.yml"
CI = ROOT / ".github/workflows/ci.yml"
CONSTRAINTS = ROOT / ".github/python-build-constraints.txt"

_spec = importlib.util.spec_from_file_location("python_packages", ROOT / "scripts/ci/python_packages.py")
pp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pp)

V = "0.2.12"
DESCRIPTION = """# pkg

The package for IBM Netezza Performance Server (NPS) and IBM PureData System
for Analytics, from Smart Associates.

## Upgrade from a repository wheel

```
pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida
pip install "{pin}"
pip install --force-reinstall --no-deps smartwire
```

## Links

- [Docs](https://github.com/smart-associates/smartwire/blob/main/README.md)

""" + pp.NOTICE + "\n"
CLASSIFIERS = ["Development Status :: 5 - Production/Stable",
               "Programming Language :: Python :: 3"]


@pytest.fixture(autouse=True)
def fake_trove(monkeypatch):
    """The gates job does not install trove-classifiers; CI's python job and
    pypi-publish.yml do. A fake list keeps this test offline and exact."""
    mod = types.ModuleType("trove_classifiers")
    mod.classifiers = set(CLASSIFIERS) | {"License :: OSI Approved :: MIT License"}
    monkeypatch.setitem(sys.modules, "trove_classifiers", mod)


def _fields(pkg, **change):
    version = change.get("Version", V)
    deps = {None: ["scramp>=1.4.5"], "exact": ["smartwire==" + version],
            "driver": ["SQLAlchemy>=1.4", "smartwire>=" + V],
            "none": [],
            "async": ["pyarrow>=10", "smartwire-async>=" + version,
                      'polars>=0.20; extra == "polars"']}[pkg["requires"]]
    f = {
        "Name": pkg["name"], "Version": V,
        "Summary": "Driver for IBM Netezza Performance Server (NPS) and IBM PureData System for Analytics.",
        "Author": "Smart Associates", "Author-email": pp.EMAIL,
        "Maintainer": "Smart Associates", "Maintainer-email": pp.EMAIL,
        "License-Expression": "Apache-2.0",
        "Project-URL": ["Homepage, " + pp.HOMEPAGE, "Source, " + pp.SOURCE_URL,
                        "Documentation, " + pp.DOCS_PREFIX + "README.md",
                        "Issues, " + pp.ISSUES_URL],
        "Keywords": ",".join(pp.KEYWORDS + tuple(pkg["keywords"])),
        "Classifier": list(CLASSIFIERS),
        "Description-Content-Type": "text/markdown",
        "Requires-Dist": deps,
    }
    f.update(change)
    return f


def _write_wheel(dist, pkg, version=V, body=DESCRIPTION, code=b"x = 1\n", **change):
    fields = _fields(pkg, **change)
    lines = ["Metadata-Version: 2.4"]
    for key, value in fields.items():
        for v in (value if isinstance(value, list) else [value]):
            lines.append("%s: %s" % (key, v))
    prefix = pp.wheel_prefix(pkg["name"])
    path = dist / ("%s%s-py3-none-any.whl" % (prefix, version))
    body = body.replace("{pin}", "%s==%s" % (pkg["name"], fields["Version"]))
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(prefix.rstrip("-") + "/__init__.py", code)
        z.writestr("%s%s.dist-info/METADATA" % (prefix, version),
                   "\n".join(lines) + "\n\n" + body)
    return path


def _good_set(dist, skip=None, **change_for):
    for pkg in pp.PURE:
        if pkg["name"] != skip:
            _write_wheel(dist, pkg, **change_for.get(pkg["name"], {}))


def _pkg(name):
    return next(p for p in pp.PURE if p["name"] == name)


def test_the_good_set_passes(tmp_path):
    _good_set(tmp_path)
    bad, versions = pp.check(str(tmp_path), tag="py-v" + V)
    assert bad == [], bad
    assert set(versions.values()) == {V}


@pytest.mark.parametrize("name,change,expect", [
    ("smartwire-pyida", {"Version": "0.2.13"}, "different versions"),
    ("smartwire", {"Version": "1.17.6+smart.69"}, "not a plain release number"),
    ("smartwire", {"Version": "0.2.12.post1"}, "not a plain release number"),
    ("smartwire-python", {"Requires-Dist": ["smartwire>=" + V]}, "must be exactly smartwire=="),
    ("smartwire-sqlalchemy", {"Requires-Dist": ["smartwire-python>=1.17.6"]}, "depends on smartwire-python"),
    ("smartwire-pyida", {"Requires-Dist": ["pandas"]}, "no Requires-Dist on smartwire"),
    ("smartwire", {"Summary": "A Netezza driver."}, "the summary does not name"),
    ("smartwire", {"Maintainer-email": "info@example.com"}, "maintainer-email must be"),
    ("smartwire", {"Keywords": "netezza,nps"}, "the keywords lack"),
    ("smartwire-sqlalchemy", {"Keywords": ",".join(pp.KEYWORDS)}, "'sqlalchemy'"),
    ("smartwire", {"Project-URL": ["Homepage, " + pp.HOMEPAGE]}, "Project-URL Source"),
    ("smartwire", {"Classifier": ["Framework :: SQLAlchemy"]}, "not a valid trove classifier"),
    ("smartwire", {"Classifier": CLASSIFIERS + ["License :: OSI Approved :: MIT License"]}, "PEP 639 forbids both"),
    ("smartwire", {"Description-Content-Type": "text/x-rst"}, "text/markdown"),
    # PyPI normalises smartwire_async to the project smartwire-async, but
    # the page then shows the other spelling. The name must be exact.
    ("smartwire-async", {"Name": "smartwire_async"}, "Name is 'smartwire_async'"),
    # smartwire_arrow and smartwire_singer import smartwire_async: without
    # the Requires-Dist, the package installs and the import fails.
    ("smartwire-arrow", {"Requires-Dist": ["pyarrow>=10"]}, "must have smartwire-async>="),
    ("smartwire-singer", {"Requires-Dist": []}, "must have smartwire-async>="),
    ("smartwire-singer", {"Requires-Dist": ["smartwire-async"]}, "must have smartwire-async>="),
    # A lower bound below the release lets pip keep an older smartwire-async.
    ("smartwire-arrow", {"Requires-Dist": ["pyarrow>=10", "smartwire-async>=0.2.0"]},
     "must have smartwire-async>="),
    ("smartwire-async", {"Requires-Dist": ["scramp>=1.4.5"]}, "must have no Requires-Dist"),
    ("smartwire-async", {"Keywords": ",".join(pp.KEYWORDS)}, "'asyncio'"),
    ("smartwire-singer", {"Keywords": "netezza"}, "the keywords lack"),
])
def test_a_broken_rule_is_refused(tmp_path, name, change, expect):
    _good_set(tmp_path, **{name: change})
    bad, _ = pp.check(str(tmp_path))
    assert any(expect in b for b in bad), bad


def test_the_tag_must_equal_the_version(tmp_path):
    _good_set(tmp_path)
    bad, _ = pp.check(str(tmp_path), tag="py-v0.2.11")
    assert any("tag py-v0.2.11 does not match" in b for b in bad), bad


@pytest.mark.parametrize("tag,group", [
    ("py-v0.2.13", "core"), ("py-v1.0.0", "core"),
    ("py-vasync-0.3.29", "async"), ("py-vasync-10.20.30", "async"),
    ("py-v-async-0.3.29", None), ("py-vasync0.3.29", None),
    ("py-v0.2.13-async", None), ("py-vasync-0.3", None),
    ("py-vasync-0.3.29.post1", None), ("py-v0.2.13+smart.1", None),
    ("py-async-v0.3.29", None), ("v0.2.13", None), ("", None),
])
def test_each_tag_belongs_to_at_most_one_group(tag, group):
    assert pp.tag_group(tag) == group
    # Every tag of a group starts with "py-v": the environments allow only
    # tags py-v*, so a tag of another form can never publish.
    if group is not None:
        assert tag.startswith("py-v")


def test_every_group_tag_starts_with_py_v():
    assert all(rules["tag"].startswith("py-v") for rules in pp.GROUPS.values())
    assert {p["group"] for p in pp.PACKAGES} == set(pp.GROUPS)


def _two_groups(tmp_path, core, other, **change_for):
    """A good set with the version core for the group core and the version
    other for the group async."""
    for pkg in pp.PURE:
        change = {"Version": core if pkg["group"] == "core" else other}
        change.update(change_for.get(pkg["name"], {}))
        _write_wheel(tmp_path, pkg, version=change["Version"], **change)


def test_a_tag_checks_only_the_version_of_its_group(tmp_path):
    _two_groups(tmp_path, "0.2.14", "0.3.29")
    assert pp.check(str(tmp_path), tag="py-v0.2.14")[0] == []
    assert pp.check(str(tmp_path), tag="py-vasync-0.3.29")[0] == []


@pytest.mark.parametrize("tag,expect", [
    # The async group did not change its version: its tag must not publish.
    ("py-vasync-0.2.14", "tag py-vasync-0.2.14 does not match the package version: want py-vasync-0.3.29"),
    ("py-v0.3.29", "tag py-v0.3.29 does not match the package version: want py-v0.2.14"),
    ("py-v-async-0.3.29", "is not the tag of a release group"),
    ("py-vasync-0.3.29.post1", "is not the tag of a release group"),
])
def test_a_tag_of_an_unchanged_group_is_refused(tmp_path, tag, expect):
    _two_groups(tmp_path, "0.2.14", "0.3.29")
    bad, _ = pp.check(str(tmp_path), tag=tag)
    assert any(expect in b for b in bad), bad


def test_one_group_has_one_version(tmp_path):
    # smartwire-arrow kept its old version: the tag of the group must not
    # publish smartwire-async and smartwire-singer without it.
    _two_groups(tmp_path, V, "0.3.29", **{"smartwire-arrow": {"Version": "0.3.28"}})
    bad, _ = pp.check(str(tmp_path), tag="py-vasync-0.3.29")
    assert any("the packages of the group async have different versions" in b for b in bad), bad


def test_the_group_async_needs_no_upgrade_commands(tmp_path):
    """The upgrade steps from a repository wheel concern the group core
    only: the group async never had a repository wheel."""
    plain = DESCRIPTION.split("## Upgrade")[0] + "## Links\n\n" + pp.NOTICE + "\n"
    for pkg in pp.PURE:
        _write_wheel(tmp_path, pkg, body=plain if pkg["group"] == "async" else DESCRIPTION)
    assert pp.check(str(tmp_path))[0] == []
    for f in tmp_path.iterdir():
        f.unlink()
    for pkg in pp.PURE:
        _write_wheel(tmp_path, pkg, body=plain)
    bad, _ = pp.check(str(tmp_path))
    core = {p["name"] for p in pp.PURE if p["group"] == "core"}
    assert {b.split(":")[0] for b in bad if "lacks the upgrade command" in b} == core, bad


def test_the_group_command(capsys):
    assert pp.main(["group", "--tag", "py-vasync-0.3.29"]) == 0
    assert capsys.readouterr().out == "async\n"
    assert pp.main(["group", "--tag", "py-v0.2.14"]) == 0
    assert capsys.readouterr().out == "core\n"
    assert pp.main(["group", "--name", "async"]) == 0
    assert capsys.readouterr().out == "async\n"
    # A tag of no group, or an unknown name, prints nothing on stdout: the
    # workflow step then fails and writes no group output.
    for args in (["--tag", "py-v-async-0.3.29"], ["--name", "smartwire-arrow"], ["--name", ""]):
        assert pp.main(["group"] + args) == 1, args
        out = capsys.readouterr()
        assert out.out == "" and "no release group" in out.err, args


def test_a_missing_package_is_refused(tmp_path):
    _good_set(tmp_path, skip="smartwire-python")
    bad, _ = pp.check(str(tmp_path))
    assert any("smartwire-python: 0 wheels" in b for b in bad), bad


@pytest.mark.parametrize("body,expect", [
    (DESCRIPTION.replace("Not affiliated with or endorsed by IBM.\n", "") , "must end with"),
    (DESCRIPTION + "\nMore text.\n", "must end with"),
    (DESCRIPTION.replace("IBM PureData System\nfor Analytics", "PureData"), "first paragraph"),
    ("[Docs](docs/README.md)\n" + DESCRIPTION, "not an absolute https:// URL"),
    (DESCRIPTION.replace("https://github", "http://github"), "not an absolute https:// URL"),
    # #941 review: the upgrade steps from a repository wheel must stay on
    # every page; the pin must be the version of the page.
    (DESCRIPTION.replace("pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida\n", ""),
     "lacks the upgrade command 'pip uninstall"),
    (DESCRIPTION.replace("pip install --force-reinstall --no-deps smartwire\n", ""),
     "lacks the upgrade command 'pip install --force-reinstall"),
    (DESCRIPTION.replace('"{pin}"', '"smartwire==0.2.11"'),
     "lacks the upgrade command 'pip install \"smartwire==0.2.12\"'"),
    # Every PyPI page carries the full trademark notice of the family, not
    # only its last sentence.
    (DESCRIPTION.replace(pp.NOTICE, "IBM is a trademark. " + pp.DISCLAIMER), "the trademark notice"),
])
def test_a_broken_long_description_is_refused(tmp_path, body, expect):
    for pkg in pp.PURE:
        _write_wheel(tmp_path, pkg, body=body if pkg["name"] == "smartwire" else DESCRIPTION)
    bad, _ = pp.check(str(tmp_path))
    assert any(expect in b for b in bad), bad


def test_sdist_is_required_with_the_flag(tmp_path):
    _good_set(tmp_path)
    bad, _ = pp.check(str(tmp_path), sdist=True)
    assert sum("0 sdists" in b for b in bad) == len(pp.PURE), bad


def _repo(tmp_path):
    """A fake repository with the committed wheels of the real layout."""
    root = tmp_path / "repo"
    for pkg in pp.PURE:
        if pkg["committed"]:
            (root / pkg["src"]).parent.joinpath("wheels").mkdir(parents=True, exist_ok=True)
    return root


def _commit(root, folder, pkg, **kw):
    wheels = root / "smartwire-drivers" / folder / "wheels"
    wheels.mkdir(parents=True, exist_ok=True)
    return _write_wheel(wheels, pkg, **kw)


def _built(tmp_path, **kw):
    dist = tmp_path / "dist"
    dist.mkdir()
    for pkg in pp.PURE:
        _write_wheel(dist, pkg, **kw.get(pkg["name"], {}))
    return dist


def _committed_good(root):
    _commit(root, "smartwire-python", _pkg("smartwire"))
    _commit(root, "smartwire-sqlalchemy", _pkg("smartwire"))
    _commit(root, "smartwire-sqlalchemy", _pkg("smartwire-sqlalchemy"))
    _commit(root, "smartwire-pyida", _pkg("smartwire"))
    _commit(root, "smartwire-pyida", _pkg("smartwire-pyida"))


def test_match_passes_identical_code(tmp_path):
    root = _repo(tmp_path)
    _committed_good(root)
    bad, checked = pp.match(str(_built(tmp_path)), root=str(root))
    assert bad == [] and checked == 5, bad


def test_match_refuses_changed_code(tmp_path):
    root = _repo(tmp_path)
    _committed_good(root)
    dist = _built(tmp_path, **{"smartwire": {"code": b"x = 2\n"}})
    bad, _ = pp.match(str(dist), root=str(root))
    assert sum("differs from driver-src rebuild" in b for b in bad) == 3, bad


def test_match_refuses_a_stale_copy_and_an_old_name(tmp_path):
    root = _repo(tmp_path)
    _committed_good(root)
    # The pre-#941 name: no committed package has it, so before #941 it
    # was never compared and stayed behind in silence.
    _commit(root, "smartwire-pyida", _pkg("smartwire-python"), version="1.17.6+smart.69")
    _commit(root, "smartwire-sqlalchemy", _pkg("smartwire"), version="0.2.11")
    bad, _ = pp.match(str(_built(tmp_path)), root=str(root))
    assert any("smartwire_python-1.17.6+smart.69" in b and "not the wheel of a committed package" in b
               for b in bad), bad
    assert any("smartwire-0.2.11" in b and "stale copy" in b for b in bad), bad


def test_match_refuses_a_requires_dist_change(tmp_path):
    root = _repo(tmp_path)
    _committed_good(root)
    dist = _built(tmp_path, **{"smartwire-pyida": {"Requires-Dist": ["smartwire>=0.2.13"]}})
    bad, _ = pp.match(str(dist), root=str(root))
    assert any("Requires-Dist differs" in b for b in bad), bad


# --- the workflow --------------------------------------------------------

def _wf():
    doc = yaml.safe_load(WORKFLOW.read_text())
    return doc, (doc.get("on") or doc.get(True))


def test_the_workflow_file_name_is_the_registered_one():
    assert WORKFLOW.exists(), "PyPI trusts exactly .github/workflows/pypi-publish.yml"


def test_the_workflow_runs_on_py_tags_and_dispatch_only():
    _, on = _wf()
    assert on["push"] == {"tags": ["py-v*", "!py-vspeedups-*"]}
    assert set(on) == {"push", "workflow_dispatch"}
    assert on["workflow_dispatch"]["inputs"]["index"]["options"] == ["testpypi"]


# The publish jobs of each release group: (first job, its package, the job
# of the other packages). The first package is the one that the others need
# at install time.
# pypi-publish.yml publishes the pure-Python groups. The group speedups has
# its own workflow (test_speedups_publish.py).
PURE_GROUPS = [g for g in pp.GROUPS if g in {p["group"] for p in pp.PURE}]
GROUP_JOBS = {"core": ("publish-smartwire", "smartwire", "publish-others"),
              "async": ("publish-async", "smartwire-async", "publish-async-others")}


def test_each_package_publishes_from_its_own_environment():
    doc, _ = _wf()
    jobs = doc["jobs"]
    assert set(GROUP_JOBS) == set(PURE_GROUPS)
    assert {n for n in jobs if n.startswith("publish-")} == {
        n for first, _, others in GROUP_JOBS.values() for n in (first, others)}
    published = {}
    for group, (first_name, package, others_name) in GROUP_JOBS.items():
        first, others = jobs[first_name], jobs[others_name]
        env = next(p["environment"] for p in pp.PURE if p["name"] == package)
        assert "'%s'" % env in first["environment"]["name"]
        assert "'test%s'" % env in first["environment"]["name"]
        assert first["needs"] == "build"
        assert others["needs"] == first_name, "%s must be on the index first" % package
        table = {m["package"]: m["environment"] for m in others["strategy"]["matrix"]["include"]}
        want = {p["name"]: p["environment"] for p in pp.PURE
                if p["group"] == group and p["name"] != package}
        assert table == want
        published[package] = group
        published.update((name, group) for name in table)
        # Each job downloads only the artifact of its own package.
        for job, name in ((first, "dist-" + package), (others, "dist-${{ matrix.package }}")):
            dl = [s for s in job["steps"] if s.get("uses", "").startswith("actions/download-artifact@")]
            assert [s["with"]["name"] for s in dl] == [name]
    # Every package publishes from exactly one job of its own group.
    assert published == {p["name"]: p["group"] for p in pp.PURE}
    assert {p["environment"] for p in pp.PURE if p["name"] == "smartwire"} == {"pypi"}
    assert len({p["environment"] for p in pp.PURE}) == len(pp.PURE)


def test_the_owner_registered_environments():
    """PyPI refuses an upload whose environment differs from the pending
    publisher that the owner registered (2026-12-12)."""
    env = {p["name"]: p["environment"] for p in pp.PURE}
    assert env["smartwire-async"] == "pypi-async"
    assert env["smartwire-arrow"] == "pypi-arrow"
    assert env["smartwire-singer"] == "pypi-singer"
    # The header table of the workflow names the same environment and
    # PyPI project, so a reader sees what PyPI expects.
    import re
    for name in ("smartwire-async", "smartwire-arrow", "smartwire-singer"):
        row = r"^#\s+%s\s+%s\s+%s$" % (re.escape(name), re.escape(env[name]), re.escape(name))
        assert re.search(row, WORKFLOW.read_text(), re.M), name


def test_a_tag_publishes_only_its_own_group():
    """PyPI refuses a version that it already has. A tag of one group must
    not run the publish jobs of the other group."""
    doc, _ = _wf()
    jobs = doc["jobs"]
    build = jobs["build"]
    assert build["outputs"]["group"] == "${{ steps.group.outputs.group }}"
    step = [st for st in build["steps"] if st.get("id") == "group"]
    assert len(step) == 1
    run = step[0]["run"]
    assert 'python_packages.py group --tag "$TAG"' in run
    assert 'python_packages.py group --name "$INPUT_GROUP"' in run
    assert '"group=$group" >> "$GITHUB_OUTPUT"' in run
    # The group step runs before the build and before every upload.
    steps = build["steps"]
    assert steps.index(step[0]) < min(i for i, st in enumerate(steps)
                                      if "python_packages.py build" in st.get("run", ""))
    for group, (first_name, _, others_name) in GROUP_JOBS.items():
        assert jobs[first_name]["if"] == "needs.build.outputs.group == '%s'" % group
        # A dependent job with its own "if" (for example always()) could run
        # when the first job of the group was skipped. GitHub skips a job
        # whose need was skipped only when the job has no such condition.
        assert "if" not in jobs[others_name], others_name


def test_a_manual_run_picks_one_group():
    _, on = _wf()
    group = on["workflow_dispatch"]["inputs"]["group"]
    assert group["type"] == "choice"
    assert group["options"] == PURE_GROUPS


def test_the_split_step_names_every_package():
    doc, _ = _wf()
    split = [st for st in doc["jobs"]["build"]["steps"] if st.get("name") == "Split the files by package"]
    assert len(split) == 1
    words = split[0]["run"].replace(";", " ").split()
    for pkg in pp.PURE:
        assert pp.wheel_prefix(pkg["name"]).rstrip("-") in words, pkg["name"]


def test_only_the_publish_jobs_get_the_oidc_token():
    doc, _ = _wf()
    assert doc["permissions"] == {"contents": "read"}
    for name, job in doc["jobs"].items():
        if name.startswith("publish-"):
            assert job["permissions"] == {"id-token": "write"}, name
        else:
            assert "permissions" not in job, name


def test_a_manual_run_never_publishes_to_pypi():
    doc, _ = _wf()
    names = [n for n in doc["jobs"] if n.startswith("publish-")]
    assert len(names) == 2 * len(PURE_GROUPS)
    for name in names:
        job = doc["jobs"][name]
        pub = [s for s in job["steps"] if s.get("uses", "").startswith("pypa/gh-action-pypi-publish@")]
        assert len(pub) == 1
        url = pub[0]["with"]["repository-url"]
        assert url == ("${{ github.event_name == 'push' && 'https://upload.pypi.org/legacy/'"
                       " || 'https://test.pypi.org/legacy/' }}"), url
        assert "github.event_name == 'push'" in job["environment"]["name"]
        assert "password" not in pub[0]["with"], "Trusted Publishing: no stored token"


def test_every_action_is_pinned_by_full_commit_sha():
    import re
    for line in WORKFLOW.read_text().splitlines():
        m = re.search(r"uses:\s*([^\s#]+)", line)
        if m:
            assert re.fullmatch(r"[\w.-]+/[\w.-]+@[0-9a-f]{40}", m.group(1)), line


def test_the_build_job_runs_every_check():
    doc, _ = _wf()
    text = "\n".join(s.get("run", "") for s in doc["jobs"]["build"]["steps"])
    for needed in ("python_packages.py build dist", "python_packages.py check dist --sdist --tag",
                   "python_packages.py match dist", "twine check --strict"):
        assert needed in text, needed
    uploads = [s["with"]["name"] for s in doc["jobs"]["build"]["steps"]
               if s.get("uses", "").startswith("actions/upload-artifact@")]
    assert uploads == ["dist-" + p["name"] for p in pp.PURE]


# --- the review of PR #1048 ----------------------------------------------

def _pins():
    return dict(line.split("==") for line in CONSTRAINTS.read_text().splitlines()
                if line and not line.startswith("#"))


def test_the_build_tools_come_from_the_constraints_file():
    """NIT 4: one file pins the build tools, also in build isolation."""
    pins = _pins()
    assert {"build", "setuptools", "wheel", "twine", "trove-classifiers"} <= set(pins)
    want = "${{ github.workspace }}/.github/python-build-constraints.txt"
    doc, _ = _wf()
    assert doc["jobs"]["build"]["env"]["PIP_CONSTRAINT"] == want
    ci = yaml.safe_load(CI.read_text())
    steps = {st.get("name"): st for st in ci["jobs"]["python"]["steps"]}
    for name in ("rebuild the Python packages from source",
                 "python packages build byte-reproducibly (#941)"):
        assert steps[name]["env"]["PIP_CONSTRAINT"] == want, name
    for text in (WORKFLOW.read_text(), CI.read_text()):
        assert "build==" not in text and "twine==" not in text, "a pin outside the file"


def test_a_tag_must_be_on_main():
    """NIT 6: the build job refuses a py-v* tag on a commit off main."""
    doc, _ = _wf()
    steps = doc["jobs"]["build"]["steps"]
    assert steps[0]["uses"].startswith("actions/checkout@")
    assert steps[0]["with"]["fetch-depth"] == 0
    assert steps[0]["with"]["persist-credentials"] is False
    anc = [st for st in steps if "merge-base --is-ancestor" in st.get("run", "")]
    assert len(anc) == 1
    assert anc[0]["if"] == "github.event_name == 'push'"
    assert '"$GITHUB_SHA" origin/main' in anc[0]["run"] and "exit 1" in anc[0]["run"]
    # The check runs before the build and before any upload.
    assert steps.index(anc[0]) < min(i for i, st in enumerate(steps) if "python_packages.py" in st.get("run", ""))


def test_the_header_says_how_to_recover_a_partial_publish():
    """SHOULD 3: no skip-existing; a re-run must upload the same bytes."""
    text = WORKFLOW.read_text()
    assert "Re-run failed jobs" in text
    assert "skip-existing" not in text.replace("does not skip existing", "")


def test_ci_builds_twice_and_runs_the_alias_upgrade():
    ci = yaml.safe_load(CI.read_text())
    runs = "\n".join(st.get("run", "") for st in ci["jobs"]["python"]["steps"])
    assert "python_packages.py build build-dist" in runs
    assert "git worktree add --detach" in runs
    assert 'python_packages.py same build-dist "$RUNNER_TEMP/build2"' in runs
    assert "test/alias_upgrade_941_test.py build-dist" in runs


def _sdist(path, mtime, uid, mode, gz_mtime):
    import gzip, io, tarfile
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as t:
        for name, data in (("pkg-1/PKG-INFO", b"Name: pkg\n"), ("pkg-1/run.sh", b"#!/bin/sh\n")):
            info = tarfile.TarInfo(name)
            info.size, info.mtime, info.uid, info.gid = len(data), mtime, uid, uid
            info.mode = mode | (0o111 if name.endswith(".sh") else 0)
            info.uname = info.gname = "builder%d" % uid
            t.addfile(info, io.BytesIO(data))
    with open(path, "wb") as f, gzip.GzipFile(filename="x.tar", mode="wb", fileobj=f, mtime=gz_mtime) as g:
        g.write(raw.getvalue())


def test_normalise_sdist_removes_time_owner_and_umask(tmp_path):
    import tarfile
    _sdist(tmp_path / "a.tar.gz", 1000, 1001, 0o664, 5)
    _sdist(tmp_path / "b.tar.gz", 2000, 0, 0o644, 9)
    assert (tmp_path / "a.tar.gz").read_bytes() != (tmp_path / "b.tar.gz").read_bytes()
    (tmp_path / "na").mkdir()
    (tmp_path / "nb").mkdir()
    pp.normalise_sdist(str(tmp_path / "a.tar.gz"), str(tmp_path / "na/p.tar.gz"), 777)
    pp.normalise_sdist(str(tmp_path / "b.tar.gz"), str(tmp_path / "nb/p.tar.gz"), 777)
    assert pp.same(str(tmp_path / "na"), str(tmp_path / "nb")) == ([], 1)
    with tarfile.open(tmp_path / "na/p.tar.gz") as t:
        got = {m.name: (m.mtime, m.uid, m.uname, oct(m.mode)) for m in t.getmembers()}
        assert t.extractfile("pkg-1/PKG-INFO").read() == b"Name: pkg\n"
    assert got == {"pkg-1/PKG-INFO": (777, 0, "root", "0o644"),
                   "pkg-1/run.sh": (777, 0, "root", "0o755")}


def test_same_names_every_difference(tmp_path):
    a, b = tmp_path / "a", tmp_path / "b"
    a.mkdir()
    b.mkdir()
    (a / "x.whl").write_bytes(b"1")
    (b / "x.whl").write_bytes(b"2")
    (a / "only-a.whl").write_bytes(b"")
    bad, count = pp.same(str(a), str(b))
    assert count == 2
    assert any("x.whl: the bytes differ" in m for m in bad), bad
    assert any("only-a.whl: only in" in m for m in bad), bad
    empty = tmp_path / "e"
    empty.mkdir()
    assert any("no files" in m for m in pp.same(str(empty), str(empty))[0])


# --- the source of the group async ----------------------------------------

def test_the_source_of_the_group_async_declares_what_it_imports():
    """The real pyproject.toml files, before any build: a package that
    imports smartwire_async at run time must declare smartwire-async with
    its own version as the lower bound, or pip installs it and the import
    fails. The name must be the PyPI project name, and the wheel must carry
    the MIT licence text of the registry packages."""
    import re
    import tomllib
    group = [p for p in pp.PURE if p["group"] == "async"]
    assert [p["name"] for p in group] == ["smartwire-async", "smartwire-arrow", "smartwire-singer"]
    mit = (ROOT / "smartwire-drivers/smartwire-node/LICENSE").read_text()
    for pkg in group:
        src = ROOT / pkg["src"]
        project = tomllib.loads((src / "pyproject.toml").read_text())["project"]
        assert project["name"] == pkg["name"]
        assert project["license"] == "MIT" and project["license-files"] == ["LICENSE"]
        assert (src / "LICENSE").read_text() == mit, pkg["name"]
        mod = src / pkg["name"].replace("-", "_")
        init = (mod / "__init__.py").read_text()
        version = re.search(r'^__version__ = "([^"]+)"$', init, re.M).group(1)
        code = "\n".join(f.read_text() for f in sorted(mod.glob("*.py")))
        uses_async = re.search(r"^\s*(?:import|from) smartwire_async\b", code, re.M)
        deps = project.get("dependencies", [])
        if pkg["name"] == "smartwire-async":
            assert deps == [], "smartwire-async uses the standard library only"
        else:
            assert uses_async, pkg["name"]
            assert "smartwire-async>=" + version in deps, (pkg["name"], deps)
