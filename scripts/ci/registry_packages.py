#!/usr/bin/env python3
"""Checks before an upload to crates.io, npm, nuget.org, rubygems.org or
Packagist (the publishing plan).

.github/workflows/crates-publish.yml, npm-publish.yml, nuget-publish.yml,
rubygems-publish.yml and packagist-publish.yml call this file. An upload to
these registries is permanent: a version number can never be used again. So each check fails closed, and a failed check stops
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

  gem FILE VERSION
      FILE is the output of "gem build". Run the command in the gem
      directory. The gem must hold exactly README.md, LICENSE and the tracked
      files below lib/. RubyGems itself reads the metadata (ruby must be on
      PATH): it must obey the metadata rules of the other packages, its version must equal
      VERSION, and its only dependency is bigdecimal. README.md must have
      the trademark notice.

  composer ARCHIVE
      ARCHIVE is the tar file of "git archive" of the split commit of the
      mirror (the dist archive that Composer users get: GitHub leaves out
      the export-ignore paths of .gitattributes). Run the command in
      smartwire-drivers/smartwire-php. The archive must hold exactly
      composer.json, README.md, LICENSE and the tracked files below src/.
      composer.json must obey the metadata rules below and must have no
      "version" (Packagist reads the version from the tag). README.md must
      have the trademark notice and no relative link.

scripts/ci/tests/test_registry_packages_941.py and
packaging/tests/test_packagist_publish.py test this file.
"""
import json
import pathlib
import re
import subprocess
import sys
import tarfile
import xml.etree.ElementTree as ET
import zipfile

# Cargo writes these files into each package of a git checkout.
CARGO_FILES = (".cargo_vcs_info.json", "Cargo.lock", "Cargo.toml", "Cargo.toml.orig")
CRATE_FILES = ("LICENSE", "README.md")
NPM_FILES = ("LICENSE", "README.md", "bulk-load.json", "catalog-queries.json", "package.json",
             "session-settings.json")
NUPKG_ID = "SmartAssociates.SmartWire"
# NuGet writes these files into each package, and one core-properties file in
# NUPKG_RANDOM. Its name is 32 hex digits, or "nuget" when the SDK makes a
# deterministic package (the SDK of the GitHub runner does that).
NUPKG_FILES = ("[Content_Types].xml", "_rels/.rels", NUPKG_ID + ".nuspec", "README.md",
               "lib/net8.0/" + NUPKG_ID + ".dll", "lib/net10.0/" + NUPKG_ID + ".dll",
               "lib/net11.0/" + NUPKG_ID + ".dll")
NUPKG_RANDOM = re.compile(r"package/services/metadata/core-properties/(?:[0-9a-f]{32}|nuget)\.psmdcp")
NUPKG_TAGS = ("netezza", "ibm-netezza", "nps", "netezza-performance-server", "puredata",
              "puredata-system-for-analytics")
REPOSITORY = "https://github.com/smart-associates/smartwire"
GEM_NAME = "smartwire"
# "gem build" writes these three members. A signed gem has .sig members too:
# the gem is not signed, so a .sig member is an error.
GEM_MEMBERS = ("checksums.yaml.gz", "data.tar.gz", "metadata.gz")
GEM_FILES = ("LICENSE", "README.md")
# bigdecimal: lib/ decodes NUMERIC with it, and it left the default gems in
# Ruby 3.4. Nothing else: see smartwire-drivers/smartwire-ruby/smartwire.gemspec.
GEM_DEPENDENCIES = (("bigdecimal", "runtime", ">= 0"),)
# RubyGems reads the metadata and checks the checksums of the members.
GEM_SPEC_RUBY = r"""
require "rubygems/package"
require "json"
s = Gem::Package.new(ARGV[0]).tap(&:verify).spec
puts JSON.generate(
  "name" => s.name, "version" => s.version.to_s, "platform" => s.platform.to_s,
  "authors" => s.authors, "email" => Array(s.email), "licenses" => s.licenses,
  "homepage" => s.homepage, "metadata" => s.metadata, "summary" => s.summary,
  "description" => s.description, "required_ruby_version" => s.required_ruby_version.to_s,
  "dependencies" => s.dependencies.map { |d| [d.name, d.type.to_s, d.requirement.to_s] },
  "executables" => s.executables, "extensions" => s.extensions, "files" => s.files,
  "cert_chain" => s.cert_chain, "signing_key" => s.signing_key.to_s)
"""
COMPOSER_NAME = "smart-associates/smartwire"
COMPOSER_FILES = ("LICENSE", "README.md", "composer.json")
COMPOSER_KEYWORDS = ("netezza", "ibm-netezza", "nps", "ibm", "puredata", "driver", "ffi")
# The driver needs ext-ffi and nothing else: libsmartwire is not a Composer
# package (README.md tells the user how to get it).
COMPOSER_REQUIRE = {"php": ">=8.0", "ext-ffi": "*"}
# src/SmartWire.php declares every class of the driver in one file. PSR-4
# would find the class SmartWire only: "new SmartWirePDO()" as the first use
# would then fail with "class not found". The classmap finds them all.
COMPOSER_AUTOLOAD = {"classmap": ["src/"]}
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


def check_gem_spec(spec, version):
    """The failed metadata rules of a gem. spec: the JSON of GEM_SPEC_RUBY."""
    bad = []

    def rule(ok, sentence):
        if not ok:
            bad.append("gem: " + sentence)

    meta = spec.get("metadata") or {}
    rule(spec.get("name") == GEM_NAME, "the name is not %s" % GEM_NAME)
    rule(VERSION.fullmatch(version) is not None, "the expected version %r is not X.Y.Z" % version)
    rule(spec.get("version") == version, "the version %s differs from %s" % (spec.get("version"), version))
    rule(spec.get("platform") == "ruby", "the platform is not ruby")
    rule(spec.get("authors") == ["Smart Associates Limited"], "the authors are not Smart Associates Limited")
    rule(spec.get("email") == ["smartwire-support@smart.associates"],
         "the email is not smartwire-support@smart.associates")
    rule(spec.get("licenses") == ["MIT"], "the licence is not MIT")
    rule(spec.get("homepage") == REPOSITORY, "the homepage is not %s" % REPOSITORY)
    rule((meta.get("source_code_uri") or "").startswith(REPOSITORY + "/"), "the source_code_uri is not in %s" % REPOSITORY)
    rule(meta.get("rubygems_mfa_required") == "true", "rubygems_mfa_required is not \"true\"")
    rule(meta.get("allowed_push_host") == "https://rubygems.org", "allowed_push_host is not https://rubygems.org")
    description = spec.get("description") or ""
    rule("Tested on NPS 7.2 and NPS 11.2" in description, "the description lacks 'Tested on NPS 7.2 and NPS 11.2'")
    rule(NOTICE in description, "the description lacks the trademark notice")
    rule(spec.get("required_ruby_version") == ">= 3.0", "the required Ruby version is not >= 3.0")
    deps = [tuple(d) for d in spec.get("dependencies") or []]
    rule(deps == list(GEM_DEPENDENCIES), "the dependencies %s are not %s" % (deps, list(GEM_DEPENDENCIES)))
    rule(not spec.get("executables"), "the gem has an executable")
    rule(not spec.get("extensions"), "the gem has a native extension")
    rule(not spec.get("cert_chain") and not spec.get("signing_key"), "the gem is signed")
    return bad


def _gem_spec(path):
    """The metadata of a .gem file, read by RubyGems. A failed read is an
    error, never an empty result."""
    out = subprocess.run(["ruby", "-e", GEM_SPEC_RUBY, str(path)], check=True, stdout=subprocess.PIPE)
    return json.loads(out.stdout.decode("utf-8"))


def check_gem(path, version, tracked_lib, spec=None):
    """The failed rules of a .gem file: members, file list, metadata, README.
    tracked_lib: the tracked files below lib/, relative to the gem directory.
    spec: the metadata (default: read by RubyGems from the file)."""
    tracked_lib = list(tracked_lib)
    bad = []
    if "lib/smartwire.rb" not in tracked_lib:
        bad.append("gem: lib/smartwire.rb is not a tracked file")
    with tarfile.open(path) as outer:
        members = outer.getnames()
        bad += _compare(members, GEM_MEMBERS, "gem member")
        if bad:
            return bad
        data = tarfile.open(fileobj=outer.extractfile("data.tar.gz"), mode="r:gz")
        names = [m.name for m in data.getmembers() if not m.isdir()]
        bad += _compare(names, set(GEM_FILES) | set(tracked_lib), "gem")
        readme = data.extractfile("README.md").read().decode("utf-8") if "README.md" in names else ""
    spec = _gem_spec(path) if spec is None else spec
    bad += check_gem_spec(spec, version)
    if sorted(spec.get("files") or []) != sorted(names):
        bad.append("gem: the metadata file list differs from the files in the gem")
    if NOTICE not in readme:
        bad.append("gem: README.md lacks the trademark notice")
    return bad


def check_composer_json(doc):
    """The failed metadata rules of the composer.json of the PHP driver."""
    bad = []

    def rule(ok, sentence):
        if not ok:
            bad.append("composer: " + sentence)

    if not isinstance(doc, dict):
        return ["composer: composer.json is not a JSON object"]
    support = doc.get("support") if isinstance(doc.get("support"), dict) else {}
    rule(doc.get("name") == COMPOSER_NAME, "the name is not %s" % COMPOSER_NAME)
    # A "version" field overrides the tag. Packagist then lists a wrong
    # version, or refuses the tag.
    rule("version" not in doc, "composer.json has a version field; Packagist must read the version from the tag")
    rule(doc.get("type") == "library", "the type is not library")
    rule(doc.get("license") == "MIT", "the licence is not MIT")
    rule(doc.get("authors") == [{"name": "Smart Associates Limited", "email": "smartwire-support@smart.associates"}],
         "the authors are not Smart Associates Limited")
    rule(doc.get("homepage") == REPOSITORY, "the homepage is not %s" % REPOSITORY)
    rule(support.get("issues") == REPOSITORY + "/issues", "support.issues is not %s/issues" % REPOSITORY)
    rule(support.get("source") == REPOSITORY + "/tree/main/smartwire-drivers/smartwire-php",
         "support.source is not the PHP folder of %s" % REPOSITORY)
    rule("Tested on NPS 7.2 and NPS 11.2" in (doc.get("description") or ""),
         "the description lacks 'Tested on NPS 7.2 and NPS 11.2'")
    keywords = doc.get("keywords") or []
    missing = [k for k in COMPOSER_KEYWORDS if k not in keywords]
    rule(not missing, "the keywords lack %s" % missing)
    rule(doc.get("require") == COMPOSER_REQUIRE, "require is not %s" % COMPOSER_REQUIRE)
    rule(doc.get("autoload") == COMPOSER_AUTOLOAD, "autoload is not %s" % COMPOSER_AUTOLOAD)
    # Composer runs the scripts of the root package only, but a script in a
    # library is a surprise for the reader. The package has none.
    rule("scripts" not in doc, "composer.json has scripts")
    return bad


def check_composer(path, tracked_src):
    """The failed rules of the dist archive of the PHP driver (a tar file
    of "git archive"). tracked_src: the tracked files below src/."""
    tracked_src = list(tracked_src)
    bad = []
    if "src/SmartWire.php" not in tracked_src:
        bad.append("composer: src/SmartWire.php is not a tracked file")
    with tarfile.open(path) as tar:
        members = [m for m in tar.getmembers() if not m.isdir()]
        names = [m.name for m in members]
        bad += _compare(names, set(COMPOSER_FILES) | set(tracked_src), "composer")
        for m in members:
            if not m.isfile():
                bad.append("composer: %s is not a regular file" % m.name)

        def read(name):
            return tar.extractfile(name).read().decode("utf-8") if name in names else ""

        manifest, readme = read("composer.json"), read("README.md")
    try:
        doc = json.loads(manifest)
    except ValueError:
        bad.append("composer: composer.json is not valid JSON")
    else:
        bad += check_composer_json(doc)
    if NOTICE not in readme:
        bad.append("composer: README.md lacks the trademark notice")
    if RELATIVE_LINK.search(readme):
        bad.append("composer: README.md has a relative link")
    return bad


def _tracked_src(folder="src"):
    """The tracked files below ./FOLDER. A failed git call is an error, never
    an empty list."""
    out = subprocess.run(["git", "ls-files", "-z", "--", folder], check=True,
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
    elif len(argv) == 3 and argv[0] == "gem":
        bad = check_gem(argv[1], argv[2], _tracked_src("lib"))
    elif len(argv) == 2 and argv[0] == "composer":
        bad = check_composer(argv[1], _tracked_src())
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
