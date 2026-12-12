#!/usr/bin/env python3
"""Checks before an upload to crates.io, npm or nuget.org (Issue #941).

.github/workflows/crates-publish.yml, npm-publish.yml and nuget-publish.yml
call this file. An upload to these registries is permanent: a version number
can never be used again. So each check fails closed, and a failed check stops
the workflow before the publish job.

Commands (each one exits 1 and prints every failed rule):

  tag PREFIX TAG VERSION
      The tag must be PREFIX + X.Y.Z, and X.Y.Z must equal VERSION (the
      version of the manifest).

  crate-files LIST_FILE
      LIST_FILE holds the output of "cargo package --list". Run the command
      in the crate directory. The package must hold exactly: the files that
      Cargo writes, README.md, LICENSE and the tracked files below src/.

  npm-files PACK_JSON
      PACK_JSON holds the output of "npm pack --json". Run the command in
      the package directory. The package must hold exactly: package.json,
      README.md, LICENSE, the two JSON catalogs, and dist/NAME.js plus
      dist/NAME.d.ts for each tracked src/NAME.ts.

  nupkg FILE VERSION
      FILE is the output of "dotnet pack". The package must hold exactly the
      assembly, README.md and the files that NuGet writes. Its metadata must
      obey the rules of Issue #941, its version must equal VERSION, and its
      README.md must have the trademark notice and no relative link.

scripts/ci/tests/test_registry_packages_941.py tests this file.
"""
import json
import pathlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

# Cargo writes these files into each package of a git checkout.
CARGO_FILES = (".cargo_vcs_info.json", "Cargo.lock", "Cargo.toml", "Cargo.toml.orig")
CRATE_FILES = ("LICENSE", "README.md")
NPM_FILES = ("LICENSE", "README.md", "catalog-queries.json", "package.json",
             "session-settings.json")
NUPKG_ID = "SmartAssociates.SmartWire"
# NuGet writes these files into each package, and one core-properties file in
# NUPKG_RANDOM. Its name is 32 hex digits, or "nuget" when the SDK makes a
# deterministic package (the SDK of the GitHub runner does that).
NUPKG_FILES = ("[Content_Types].xml", "_rels/.rels", NUPKG_ID + ".nuspec", "README.md",
               "lib/net8.0/" + NUPKG_ID + ".dll")
NUPKG_RANDOM = re.compile(r"package/services/metadata/core-properties/(?:[0-9a-f]{32}|nuget)\.psmdcp")
NUPKG_TAGS = ("netezza", "ibm-netezza", "nps", "netezza-performance-server", "puredata",
              "puredata-system-for-analytics")
REPOSITORY = "https://github.com/smart-associates/smartwire"
NOTICE = ("IBM®, Netezza® and PureData® are trademarks or registered trademarks of International "
          "Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed "
          "by, or sponsored by IBM. These marks are used only to describe compatibility.")
# A relative link or image works on GitHub only, not on the registry page.
RELATIVE_LINK = re.compile(r"\]\((?!https://|#)[^)]*\)|<img[^>]+src=\"(?!https://)")
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def check_tag(prefix, tag, version):
    """The failed rules of a release tag, as a list of sentences."""
    bad = []
    if not VERSION.fullmatch(version):
        bad.append("the manifest version %r is not X.Y.Z" % version)
    if not tag.startswith(prefix) or not VERSION.fullmatch(tag[len(prefix):]):
        bad.append("the tag %r is not %sX.Y.Z" % (tag, prefix))
    elif tag[len(prefix):] != version:
        bad.append("the tag version %s differs from the manifest version %s"
                   % (tag[len(prefix):], version))
    return bad


def _compare(got, want, what):
    bad = []
    got, want = list(got), set(want)
    for name in sorted(set(got) - want):
        bad.append("%s: %s must not be in the package" % (what, name))
    for name in sorted(want - set(got)):
        bad.append("%s: %s is not in the package" % (what, name))
    if len(got) != len(set(got)):
        bad.append("%s: the list names a file twice" % what)
    return bad


def check_crate_files(listed, tracked_src):
    """listed: the lines of "cargo package --list". tracked_src: the tracked
    files below src/, relative to the crate directory."""
    tracked_src = list(tracked_src)
    bad = []
    if "src/lib.rs" not in tracked_src:
        bad.append("crate: src/lib.rs is not a tracked file")
    want = set(CARGO_FILES) | set(CRATE_FILES) | set(tracked_src)
    return bad + _compare(listed, want, "crate")


def check_npm_files(packed, tracked_src):
    """packed: the file paths of "npm pack --json". tracked_src: the tracked
    files below src/, relative to the package directory."""
    bad = []
    want = set(NPM_FILES)
    modules = [p for p in tracked_src if p.endswith(".ts")]
    if "src/index.ts" not in modules:
        bad.append("npm: src/index.ts is not a tracked file")
    for path in modules:
        stem = path[len("src/"):-len(".ts")]
        want.add("dist/%s.js" % stem)
        want.add("dist/%s.d.ts" % stem)
    return bad + _compare(packed, want, "npm")


def check_nuspec(text, version):
    """The failed metadata rules of a .nuspec text."""
    bad = []
    root = ET.fromstring(text)
    space = root.tag[:root.tag.index("}") + 1] if root.tag.startswith("{") else ""
    meta = root.find(space + "metadata")
    if meta is None:
        return ["nupkg: the nuspec has no metadata"]

    def value(name):
        node = meta.find(space + name)
        return (node.text or "").strip() if node is not None else None

    def rule(ok, sentence):
        if not ok:
            bad.append("nupkg: " + sentence)

    rule(value("id") == NUPKG_ID, "the id is not %s" % NUPKG_ID)
    rule(VERSION.fullmatch(version) is not None, "the expected version %r is not X.Y.Z" % version)
    rule(value("version") == version, "the version %s differs from %s" % (value("version"), version))
    rule(value("authors") == "Smart Associates Limited", "the authors are not Smart Associates Limited")
    licence = meta.find(space + "license")
    rule(licence is not None and licence.get("type") == "expression" and (licence.text or "").strip() == "MIT",
         "the licence is not the expression MIT")
    rule((value("projectUrl") or "").rstrip("/") == "https://smart-associates.biz", "the project URL is wrong")
    rule(value("readme") == "README.md", "the readme is not README.md")
    rule("Tested on NPS 7.2 and NPS 11.2" in (value("description") or ""),
         "the description lacks 'Tested on NPS 7.2 and NPS 11.2'")
    tags = (value("tags") or "").split()
    missing = [t for t in NUPKG_TAGS if t not in tags]
    rule(not missing, "the tags lack %s" % missing)
    repo = meta.find(space + "repository")
    rule(repo is not None and repo.get("type") == "git" and repo.get("url") == REPOSITORY
         and re.fullmatch(r"[0-9a-f]{40}", repo.get("commit") or "") is not None,
         "the repository is not %s with a commit" % REPOSITORY)
    deps = meta.find(space + "dependencies")
    count = 0 if deps is None else len(deps.findall(".//" + space + "dependency"))
    rule(count == 0, "the package has a dependency")
    return bad


def check_nupkg(path, version):
    """The failed rules of a .nupkg file: file list, metadata, README."""
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        fixed = [n for n in names if not NUPKG_RANDOM.fullmatch(n)]
        bad = _compare(fixed, NUPKG_FILES, "nupkg")
        if len(names) - len(fixed) != 1:
            bad.append("nupkg: not exactly one core-properties file")
        if bad:
            return bad
        bad += check_nuspec(z.read(NUPKG_ID + ".nuspec").decode("utf-8-sig"), version)
        readme = z.read("README.md").decode("utf-8")
    if NOTICE not in readme:
        bad.append("nupkg: README.md lacks the trademark notice")
    if RELATIVE_LINK.search(readme):
        bad.append("nupkg: README.md has a relative link")
    return bad


def _tracked_src():
    """The tracked files below ./src. A failed git call is an error, never an
    empty list."""
    out = subprocess.run(["git", "ls-files", "-z", "--", "src"], check=True,
                         stdout=subprocess.PIPE).stdout.decode("utf-8")
    return [p for p in out.split("\0") if p]


def _npm_packed(text):
    """The file paths in the output of "npm pack --json" (one package)."""
    data = json.loads(text)
    if not isinstance(data, list) or len(data) != 1:
        raise ValueError("npm pack --json must describe exactly one package")
    return [f["path"] for f in data[0]["files"]]


def main(argv):
    if len(argv) == 4 and argv[0] == "tag":
        bad = check_tag(argv[1], argv[2], argv[3])
    elif len(argv) == 2 and argv[0] == "crate-files":
        text = pathlib.Path(argv[1]).read_text(encoding="utf-8")
        bad = check_crate_files(text.split(), _tracked_src())
    elif len(argv) == 2 and argv[0] == "npm-files":
        text = pathlib.Path(argv[1]).read_text(encoding="utf-8")
        bad = check_npm_files(_npm_packed(text), _tracked_src())
    elif len(argv) == 3 and argv[0] == "nupkg":
        bad = check_nupkg(argv[1], argv[2])
    else:
        sys.stderr.write(__doc__)
        return 2
    for line in bad:
        print("::error::" + line)
    if bad:
        return 1
    print("OK: %s" % " ".join(argv))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
