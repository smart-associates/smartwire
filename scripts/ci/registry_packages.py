#!/usr/bin/env python3
"""Checks before an upload to crates.io or to npm (Issue #941).

.github/workflows/crates-publish.yml and .github/workflows/npm-publish.yml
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

scripts/ci/tests/test_registry_packages_941.py tests this file.
"""
import json
import pathlib
import re
import subprocess
import sys

# Cargo writes these files into each package of a git checkout.
CARGO_FILES = (".cargo_vcs_info.json", "Cargo.lock", "Cargo.toml", "Cargo.toml.orig")
CRATE_FILES = ("LICENSE", "README.md")
NPM_FILES = ("LICENSE", "README.md", "catalog-queries.json", "package.json",
             "session-settings.json")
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
