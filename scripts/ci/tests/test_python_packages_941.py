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

IBM is a trademark. Not affiliated with or endorsed by IBM.
"""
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
    deps = {None: ["scramp>=1.4.5"], "exact": ["smartwire==" + V],
            "driver": ["SQLAlchemy>=1.4", "smartwire>=" + V]}[pkg["requires"]]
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
    for pkg in pp.PACKAGES:
        if pkg["name"] != skip:
            _write_wheel(dist, pkg, **change_for.get(pkg["name"], {}))


def _pkg(name):
    return next(p for p in pp.PACKAGES if p["name"] == name)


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
])
def test_a_broken_rule_is_refused(tmp_path, name, change, expect):
    _good_set(tmp_path, **{name: change})
    bad, _ = pp.check(str(tmp_path))
    assert any(expect in b for b in bad), bad


def test_the_tag_must_equal_the_version(tmp_path):
    _good_set(tmp_path)
    bad, _ = pp.check(str(tmp_path), tag="py-v0.2.11")
    assert any("tag py-v0.2.11 does not match" in b for b in bad), bad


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
])
def test_a_broken_long_description_is_refused(tmp_path, body, expect):
    for pkg in pp.PACKAGES:
        _write_wheel(tmp_path, pkg, body=body if pkg["name"] == "smartwire" else DESCRIPTION)
    bad, _ = pp.check(str(tmp_path))
    assert any(expect in b for b in bad), bad


def test_sdist_is_required_with_the_flag(tmp_path):
    _good_set(tmp_path)
    bad, _ = pp.check(str(tmp_path), sdist=True)
    assert sum("0 sdists" in b for b in bad) == len(pp.PACKAGES), bad


def _repo(tmp_path):
    """A fake repository with the committed wheels of the real layout."""
    root = tmp_path / "repo"
    for pkg in pp.PACKAGES:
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
    for pkg in pp.PACKAGES:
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
    assert on["push"] == {"tags": ["py-v*"]}
    assert set(on) == {"push", "workflow_dispatch"}
    assert on["workflow_dispatch"]["inputs"]["index"]["options"] == ["testpypi"]


def test_each_package_publishes_from_its_own_environment():
    doc, _ = _wf()
    jobs = doc["jobs"]
    first = jobs["publish-smartwire"]
    assert "'pypi'" in first["environment"]["name"]
    assert "'testpypi'" in first["environment"]["name"]
    assert first["needs"] == "build"
    others = jobs["publish-others"]
    assert others["needs"] == "publish-smartwire", "smartwire must be on the index first"
    table = {m["package"]: m["environment"] for m in others["strategy"]["matrix"]["include"]}
    want = {p["name"]: p["environment"] for p in pp.PACKAGES if p["name"] != "smartwire"}
    assert table == want
    assert {p["environment"] for p in pp.PACKAGES if p["name"] == "smartwire"} == {"pypi"}
    assert len({p["environment"] for p in pp.PACKAGES}) == len(pp.PACKAGES)
    # Each job downloads only the artifact of its own package.
    for job, name in ((first, "dist-smartwire"), (others, "dist-${{ matrix.package }}")):
        dl = [s for s in job["steps"] if s.get("uses", "").startswith("actions/download-artifact@")]
        assert [s["with"]["name"] for s in dl] == [name]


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
    for name in ("publish-smartwire", "publish-others"):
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
    assert uploads == ["dist-" + p["name"] for p in pp.PACKAGES]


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
    for name in ("rebuild the four Python packages from source",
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
