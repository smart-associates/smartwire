"""#941: the upload rules for crates.io, npm, nuget.org and rubygems.org.

Four parts:
1. The checks of scripts/ci/registry_packages.py fire (tag, crate file list,
   npm file list, NuGet package, gem).
2. .github/workflows/crates-publish.yml, npm-publish.yml, nuget-publish.yml
   and rubygems-publish.yml keep their safety rules. problems() lists each broken rule of a workflow text. One test
   passes the real file. The mutation tests break one rule each in a copy of
   the real text and assert that problems() names it, so no rule passes by
   accident.
3. The manifests obey the registry rules (versions, keywords, repository,
   file lists).
4. The NuGet login of nuget-publish.yml and the RubyGems login of
   rubygems-publish.yml run here against a local HTTP server: each pushes
   with the key of a good answer, and pushes nothing after each bad answer.
"""
import http.server
import importlib.util
import io
import json
import os
import pathlib
import re
import subprocess
import threading
import zipfile

import pytest
import yaml

try:
    import tomllib
except ImportError:  # Python older than 3.11
    import tomli as tomllib

ROOT = pathlib.Path(__file__).resolve().parents[3]
WORKFLOWS = ROOT / ".github/workflows"
CI = WORKFLOWS / "ci.yml"
RUST = ROOT / "smartwire-drivers/smartwire-rust"
NODE = ROOT / "smartwire-drivers/smartwire-node"
DOTNET = ROOT / "smartwire-drivers/smartwire-dotnet"
RUBY = ROOT / "smartwire-drivers/smartwire-ruby"
CSPROJ = DOTNET / "src/SmartAssociates.SmartWire/SmartAssociates.SmartWire.csproj"

_spec = importlib.util.spec_from_file_location("registry_packages", ROOT / "scripts/ci/registry_packages.py")
rp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rp)

# ---- part 1: scripts/ci/registry_packages.py ------------------------------------


def test_a_good_tag_passes():
    assert rp.check_tag("rust-v", "rust-v0.2.13", "0.2.13") == []
    assert rp.check_tag("node-v", "node-v10.0.1", "10.0.1") == []


@pytest.mark.parametrize("prefix, tag, version, expect", [
    ("rust-v", "rust-v0.2.14", "0.2.13", "differs from the manifest version"),
    ("rust-v", "node-v0.2.13", "0.2.13", "is not rust-vX.Y.Z"),
    ("rust-v", "rust-v0.2", "0.2", "is not rust-vX.Y.Z"),
    ("rust-v", "rust-v0.2.13-rc1", "0.2.13", "is not rust-vX.Y.Z"),
    ("rust-v", "rust-v0.2.13\n", "0.2.13", "is not rust-vX.Y.Z"),
    ("rust-v", "rust-v00.2.13", "00.2.13", "is not X.Y.Z"),
    ("node-v", "node-v0.2.13", "", "is not X.Y.Z"),
    ("node-v", "node-v0.2.13", "0.2.13-beta.1", "is not X.Y.Z"),
    ("node-v", "", "0.2.13", "is not node-vX.Y.Z"),
])
def test_a_bad_tag_is_refused(prefix, tag, version, expect):
    bad = rp.check_tag(prefix, tag, version)
    assert any(expect in line for line in bad), bad


CRATE_SRC = ["src/lib.rs", "src/conn.rs", "src/session-settings.json"]
CRATE_GOOD = list(rp.CARGO_FILES) + ["LICENSE", "README.md"] + CRATE_SRC


def test_the_good_crate_list_passes():
    assert rp.check_crate_files(CRATE_GOOD, CRATE_SRC) == []


@pytest.mark.parametrize("listed, tracked, expect", [
    (CRATE_GOOD + ["blog.md"], CRATE_SRC, "blog.md must not be in the package"),
    (CRATE_GOOD + ["examples/live_e2e.rs"], CRATE_SRC, "examples/live_e2e.rs must not be"),
    (CRATE_GOOD + ["target/debug/x"], CRATE_SRC, "target/debug/x must not be"),
    # A file below src/ that git does not track (a local note, a dump).
    (CRATE_GOOD + ["src/notes.txt"], CRATE_SRC, "src/notes.txt must not be"),
    ([f for f in CRATE_GOOD if f != "LICENSE"], CRATE_SRC, "LICENSE is not in the package"),
    ([f for f in CRATE_GOOD if f != "README.md"], CRATE_SRC, "README.md is not in the package"),
    ([f for f in CRATE_GOOD if f != "src/conn.rs"], CRATE_SRC, "src/conn.rs is not in the package"),
    (CRATE_GOOD + ["LICENSE"], CRATE_SRC, "names a file twice"),
    # A failed or empty "git ls-files" must not make every list pass.
    (list(rp.CARGO_FILES) + ["LICENSE", "README.md"], [], "src/lib.rs is not a tracked file"),
    ([], CRATE_SRC, "Cargo.toml is not in the package"),
])
def test_a_bad_crate_list_is_refused(listed, tracked, expect):
    bad = rp.check_crate_files(listed, tracked)
    assert any(expect in line for line in bad), bad


NPM_SRC = ["src/index.ts", "src/wire.ts"]
NPM_GOOD = list(rp.NPM_FILES) + ["dist/index.js", "dist/index.d.ts", "dist/wire.js", "dist/wire.d.ts"]


def test_the_good_npm_list_passes():
    assert rp.check_npm_files(NPM_GOOD, NPM_SRC) == []


@pytest.mark.parametrize("packed, tracked, expect", [
    (NPM_GOOD + ["src/index.ts"], NPM_SRC, "src/index.ts must not be in the package"),
    (NPM_GOOD + ["test/fixtures/catalog-recorded.json"], NPM_SRC, "catalog-recorded.json must not be"),
    (NPM_GOOD + ["build/test/live.js"], NPM_SRC, "build/test/live.js must not be"),
    # An old build output that no source file makes any more.
    (NPM_GOOD + ["dist/old.js"], NPM_SRC, "dist/old.js must not be"),
    (NPM_GOOD + [".npmrc"], NPM_SRC, ".npmrc must not be"),
    ([f for f in NPM_GOOD if f != "dist/wire.js"], NPM_SRC, "dist/wire.js is not in the package"),
    ([f for f in NPM_GOOD if f != "dist/index.d.ts"], NPM_SRC, "dist/index.d.ts is not in the package"),
    ([f for f in NPM_GOOD if f != "LICENSE"], NPM_SRC, "LICENSE is not in the package"),
    ([f for f in NPM_GOOD if f != "session-settings.json"], NPM_SRC, "session-settings.json is not in"),
    # The load reads bulk-load.json at run time: a package without it cannot load.
    ([f for f in NPM_GOOD if f != "bulk-load.json"], NPM_SRC, "bulk-load.json is not in the package"),
    (list(rp.NPM_FILES), [], "src/index.ts is not a tracked file"),
])
def test_a_bad_npm_list_is_refused(packed, tracked, expect):
    bad = rp.check_npm_files(packed, tracked)
    assert any(expect in line for line in bad), bad


def test_npm_pack_json_must_describe_one_package():
    one = json.dumps([{"files": [{"path": "package.json"}, {"path": "dist/index.js"}]}])
    assert rp._npm_packed(one) == ["package.json", "dist/index.js"]
    for text in ("[]", "{}", json.dumps([{"files": []}, {"files": []}])):
        with pytest.raises(ValueError):
            rp._npm_packed(text)


def test_the_commands_exit_1_on_a_failed_rule(tmp_path, capsys, monkeypatch):
    assert rp.main(["tag", "rust-v", "rust-v0.2.13", "0.2.13"]) == 0
    assert rp.main(["tag", "rust-v", "rust-v0.2.13", "0.2.12"]) == 1
    assert "::error::" in capsys.readouterr().out
    assert rp.main(["tag", "rust-v"]) == 2
    assert rp.main(["unknown", "x"]) == 2
    # The real crate directory: its own tracked files pass; one more file fails.
    monkeypatch.chdir(RUST)
    tracked = rp._tracked_src()
    assert "src/lib.rs" in tracked
    good = tmp_path / "list.txt"
    good.write_text("\n".join(list(rp.CARGO_FILES) + list(rp.CRATE_FILES) + tracked) + "\n")
    assert rp.main(["crate-files", str(good)]) == 0
    good.write_text(good.read_text() + "blog.html\n")
    assert rp.main(["crate-files", str(good)]) == 1
    # The real npm directory.
    monkeypatch.chdir(NODE)
    files = list(rp.NPM_FILES)
    for path in rp._tracked_src():
        stem = path[len("src/"):-len(".ts")]
        files += ["dist/%s.js" % stem, "dist/%s.d.ts" % stem]
    pack = tmp_path / "pack.json"
    pack.write_text(json.dumps([{"files": [{"path": p} for p in files]}]))
    assert rp.main(["npm-files", str(pack)]) == 0
    pack.write_text(json.dumps([{"files": [{"path": p} for p in files + ["test/live.ts"]]}]))
    assert rp.main(["npm-files", str(pack)]) == 1


# ---- part 2: the two workflow files ---------------------------------------------

SPECS = {
    "crates-publish.yml": {
        "tag": "rust-v", "environment": "crates-io", "secret": "CARGO_REGISTRY_TOKEN",
        "publish": "cargo publish --locked", "upload": "publish", "publish_permissions": None,
        "files": "registry_packages.py crate-files", "ci_job": "rust",
        "directory": "smartwire-drivers/smartwire-rust", "checkout_in_publish": True,
    },
    # No stored secret: npm logs in with the OIDC token (trusted publishing).
    "npm-publish.yml": {
        "tag": "node-v", "environment": "npm", "secret": None,
        "publish": "npm publish ./package/smartwire-*.tgz --provenance --access public", "upload": "publish",
        "publish_permissions": {"id-token": "write"},
        "files": "registry_packages.py npm-files", "ci_job": "node",
        "directory": "smartwire-drivers/smartwire-node", "checkout_in_publish": False,
    },
    # No stored secret: the last step gets a key for one hour from nuget.org.
    "nuget-publish.yml": {
        "tag": "dotnet-v", "environment": "nuget", "secret": None,
        "publish": 'dotnet nuget push package/SmartAssociates.SmartWire.*.nupkg --api-key "$key" --source "$NUGET_SOURCE"',
        "upload": "nuget push", "publish_permissions": {"id-token": "write"},
        "files": "registry_packages.py nupkg", "ci_job": "dotnet",
        "directory": "smartwire-drivers/smartwire-dotnet", "checkout_in_publish": False,
    },
    # No stored secret: the last step gets a key for 15 minutes from
    # rubygems.org. ci.yml runs the Ruby tests in the job "scripting" with the
    # Perl and PHP tests; only the Ruby test commands count.
    "rubygems-publish.yml": {
        "tag": "ruby-v", "environment": "rubygems", "secret": None,
        "publish": 'GEM_HOST_API_KEY="$key" gem push package/smartwire-*.gem --host "$RUBYGEMS_HOST"',
        "upload": "gem push", "publish_permissions": {"id-token": "write"},
        "files": "registry_packages.py gem", "ci_job": "scripting", "ci_prefix": "ruby smartwire-ruby/test/",
        "directory": "smartwire-drivers", "checkout_in_publish": False,
    },
}
NUGET_ENV = {"NUGET_USER": "${{ vars.NUGET_USER }}",
             "NUGET_TOKEN_URL": "https://www.nuget.org/api/v2/token",
             "NUGET_SOURCE": "https://api.nuget.org/v3/index.json"}
# The owner is the immutable ID of the rubygems.org account of the pending
# trusted publisher (not a secret). The audience and the URL are those of
# rubygems/configure-rubygems-credentials v2.2.0.
RUBYGEMS_ENV = {"RUBYGEMS_OWNER": "258233", "RUBYGEMS_AUDIENCE": "rubygems.org",
                "RUBYGEMS_EXCHANGE_URL": "https://rubygems.org/api/v1/oidc/trusted_publisher/exchange_token",
                "RUBYGEMS_HOST": "https://rubygems.org"}
# The login settings of the last step, and the number of "${{ vars." in the file.
LOGIN = {"nuget-publish.yml": (NUGET_ENV, 1), "rubygems-publish.yml": (RUBYGEMS_ENV, 0), "npm-publish.yml": (None, 0)}
# A line that the last step must hold, with the defect that its loss causes.
LOGIN_GUARD = {"npm-publish.yml": ('[ "$(printf \'%s\\n\' 11.5.1 "$v" | sort -V | head -n 1)" = 11.5.1 ]',
                                   "publish: the npm 11.5.1 check is missing")}
for _name, _spec in SPECS.items():
    _spec["file"] = _name
PINNED = re.compile(r"actions/[a-z-]+@[0-9a-f]{40}")


def _ci_runs(job, prefix=None):
    """The run commands of one driver job in ci.yml: the source of truth for
    the tests that a release must pass. prefix: only the commands that start
    with it (a job that runs the tests of more than one driver)."""
    ci = yaml.safe_load(CI.read_text())
    runs = [st["run"] for st in ci["jobs"][job]["steps"] if "run" in st]
    return [r for r in runs if prefix is None or r.startswith(prefix)]


def _spec_ci_runs(spec):
    return _ci_runs(spec["ci_job"], spec.get("ci_prefix"))


def _norm(run):
    return " ".join(word for word in run.split() if word != "--locked")


def problems(text, spec, ci_runs):
    """Each broken safety rule of one publish workflow, as a sentence."""
    bad = []
    doc = yaml.safe_load(text)
    on = doc.get("on") or doc.get(True)
    jobs = doc["jobs"]
    if on != {"push": {"tags": [spec["tag"] + "*"]}, "workflow_dispatch": None}:
        bad.append("the triggers are not the tag pattern and workflow_dispatch")
    if doc.get("permissions") != {"contents": "read"}:
        bad.append("the workflow permissions are not contents: read")
    if "continue-on-error" in text:
        bad.append("continue-on-error hides a failed step")
    if "|| true" in text:
        bad.append("'|| true' hides a failed command")
    if list(jobs) != ["check", "publish"]:
        bad.append("the jobs are not check, publish")
        return bad
    check, publish = jobs["check"], jobs["publish"]
    for name, job in jobs.items():
        if job.get("runs-on") != "ubuntu-latest":
            bad.append("%s: not on a GitHub-hosted runner" % name)
        for st in job["steps"]:
            if "uses" in st and not PINNED.fullmatch(st["uses"]):
                bad.append("%s: %s is not an actions/* action at a full commit SHA" % (name, st["uses"]))
    if len(re.findall(r"^\s*-?\s*uses:", text, re.M)) != sum(
            1 for job in jobs.values() for st in job["steps"] if "uses" in st):
        bad.append("a 'uses' is outside the job steps")

    # The check job: no secret, no environment, no OIDC token.
    if "environment" in check or "permissions" in check or "if" in check:
        bad.append("check: has an environment, permissions or a condition")
    if "secrets." in json.dumps(check):
        bad.append("check: reads a secret")
    steps = check["steps"]
    first = steps[0]
    if not (first.get("uses", "").startswith("actions/checkout@")
            and first.get("with") == {"persist-credentials": False, "fetch-depth": 0}):
        bad.append("check: the first step is not a full checkout without credentials")
    runs = [st for st in steps if "run" in st]
    anc = [st for st in runs if "merge-base --is-ancestor" in st["run"]]
    if not (len(anc) == 1 and runs and runs[0] is anc[0]
            and anc[0].get("if") == "github.event_name == 'push'"
            and '"$GITHUB_SHA" origin/main' in anc[0]["run"] and "exit 1" in anc[0]["run"]):
        bad.append("check: the first command does not refuse a tag off origin/main")
    tag = [st for st in runs if 'registry_packages.py tag %s "$GITHUB_REF_NAME" "$version"' % spec["tag"] in st["run"]]
    if not (len(tag) == 1 and tag[0].get("if") == "github.event_name == 'push'"
            and len(runs) > 1 and runs[1] is tag[0]):
        bad.append("check: the second command does not compare the tag with the manifest version")
    for st in steps:
        if "if" in st and st not in anc + tag:
            bad.append("check: a step has a condition")
    have = [_norm(st["run"]) for st in runs]
    for run in ci_runs:
        if _norm(run) not in have:
            bad.append("check: the ci.yml command %r is missing" % _norm(run))
    files = [st for st in runs if spec["files"] in st["run"]]
    if len(files) != 1:
        bad.append("check: no file list check")
    if check.get("defaults") != {"run": {"working-directory": spec["directory"]}}:
        bad.append("check: the working directory is not the driver directory")

    # The publish job: after the check job, on a tag only, in the protected
    # environment; its last step is the one upload and the one use of the secret.
    if publish.get("needs") != "check":
        bad.append("publish: does not need the check job")
    if publish.get("if") != "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/%s')" % spec["tag"]:
        bad.append("publish: can run without a tag push")
    env = publish.get("environment")
    if not (isinstance(env, dict) and env.get("name") == spec["environment"]):
        bad.append("publish: the environment is not %s" % spec["environment"])
    if publish.get("permissions") != spec["publish_permissions"]:
        bad.append("publish: the permissions are not %s" % spec["publish_permissions"])
    psteps = publish["steps"]
    last = psteps[-1]
    command = [line.strip() for line in last.get("run", "").splitlines() if spec["upload"] in line]
    if command != [spec["publish"]]:
        bad.append("publish: the last step is not the upload command")
    if spec["secret"]:
        secret = "${{ secrets.%s }}" % spec["secret"]
        if list(last.get("env", {}).values()) != [secret] or "if" in last:
            bad.append("publish: the last step does not get exactly the secret %s" % spec["secret"])
        if text.count("secrets.") != 1:
            bad.append("a secret is used outside the last step")
    else:
        login_env, variables = LOGIN[spec["file"]]
        if last.get("env") != login_env or last.get("shell") != "bash" or "if" in last:
            bad.append("publish: the last step does not have exactly the login settings")
        if "secrets." in text or text.count("${{ vars.") != variables:
            bad.append("a secret or one more variable is used")
        if "set -euo pipefail" not in last.get("run", "").splitlines()[:1]:
            bad.append("publish: the last step does not start with set -euo pipefail")
        guard = LOGIN_GUARD.get(spec["file"])
        if guard and not any(line.strip().startswith(guard[0]) for line in last.get("run", "").splitlines()):
            bad.append(guard[1])
    for st in psteps[:-1]:
        if "run" in st:
            bad.append("publish: a command runs before the upload")
    has_checkout = any(st.get("uses", "").startswith("actions/checkout@") for st in psteps)
    if has_checkout != spec["checkout_in_publish"]:
        bad.append("publish: the checkout rule is broken")
    for st in psteps:
        if st.get("uses", "").startswith("actions/checkout@") and st.get("with") != {"persist-credentials": False}:
            bad.append("publish: the checkout keeps credentials or takes another ref")
    uploads = [line for line in text.splitlines()
               if not line.lstrip().startswith("#") and re.search(r"\b(cargo publish|npm publish|nuget push|gem push)\b", line)
               and "--dry-run" not in line]
    if len(uploads) != 1:
        bad.append("more than one upload command")
    if "Re-run failed jobs" not in text:
        bad.append("the header does not say how to recover a failed publish")
    return bad


@pytest.mark.parametrize("name", sorted(SPECS))
def test_the_real_workflow_keeps_every_rule(name):
    spec = SPECS[name]
    assert problems((WORKFLOWS / name).read_text(), spec, _spec_ci_runs(spec)) == []


SHA = "3d3c42e5aac5ba805825da76410c181273ba90b1"
# (old text, new text, the rule that must fire). An empty new text removes the
# guard. Every old text must be in both workflow files unless a name is given.
MUTATIONS = [
    (None, "@" + SHA + " # v7.0.1", "@v7", "full commit SHA"),
    (None, "actions/checkout@" + SHA, "rust-lang/crates-io-auth-action@" + SHA, "not an actions/* action"),
    (None, "permissions:\n  contents: read\n", "permissions:\n  contents: write\n", "workflow permissions"),
    (None, "permissions:\n  contents: read\n", "", "workflow permissions"),
    (None, "    runs-on: ubuntu-latest\n    defaults:", "    runs-on: ubuntu-latest\n    continue-on-error: true\n    defaults:",
     "continue-on-error"),
    (None, "          if ! git merge-base --is-ancestor \"$GITHUB_SHA\" origin/main; then",
     "          if ! git merge-base --is-ancestor \"$GITHUB_SHA\" origin/main || true; then", "'|| true'"),
    (None, "git merge-base --is-ancestor", "git merge-base --fork-point", "refuse a tag off origin/main"),
    (None, '"$GITHUB_SHA" origin/main', '"$GITHUB_SHA" HEAD', "refuse a tag off origin/main"),
    (None, "with: {persist-credentials: false, fetch-depth: 0}", "with: {persist-credentials: false}", "full checkout"),
    (None, '"$GITHUB_REF_NAME" "$version"', '"$GITHUB_REF_NAME" "$GITHUB_REF_NAME"', "compare the tag"),
    (None, "    needs: check\n", "", "does not need the check job"),
    (None, "    if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/", "    if: startsWith(github.ref, 'refs/heads/",
     "can run without a tag push"),
    (None, "  workflow_dispatch:\n", "  workflow_dispatch:\n  pull_request_target:\n", "triggers"),
    (None, "      - name: Publish (permanent)", "      - run: echo done\n      - name: Publish (permanent)",
     "a command runs before the upload"),
    (None, "Re-run failed jobs", "Run it again", "how to recover"),
    ("crates-publish.yml", '    tags: ["rust-v*"]', '    tags: ["v*"]', "triggers"),
    ("crates-publish.yml", "      name: crates-io\n", "      name: release\n", "environment is not crates-io"),
    ("crates-publish.yml", "      - run: cargo test --locked --all-features\n", "", "'cargo test --all-features' is missing"),
    ("crates-publish.yml", "registry_packages.py crate-files", "registry_packages.py tag", "no file list check"),
    ("crates-publish.yml", "        run: cargo publish --locked\n", "        run: cargo publish --locked --no-verify\n",
     "last step is not the upload command"),
    ("crates-publish.yml", "secrets.CARGO_REGISTRY_TOKEN", "secrets.OTHER", "exactly the secret"),
    ("crates-publish.yml", "        run: cargo publish --locked --dry-run\n", "        run: cargo publish --locked\n",
     "more than one upload command"),
    ("crates-publish.yml", "        with: {persist-credentials: false}\n      - name: Publish",
     "        with: {persist-credentials: false, ref: main}\n      - name: Publish", "takes another ref"),
    ("crates-publish.yml", "      - run: cargo test --locked\n",
     "      - run: cargo test --locked\n        env: {T: \"${{ secrets.CARGO_REGISTRY_TOKEN }}\"}\n", "check: reads a secret"),
    ("npm-publish.yml", "      name: npm\n", "      name: release\n", "environment is not npm"),
    ("npm-publish.yml", "      - run: npm test\n", "", "'npm test' is missing"),
    ("npm-publish.yml", "      - run: npm run lint\n", "", "'npm run lint' is missing"),
    ("npm-publish.yml", "registry_packages.py npm-files", "registry_packages.py tag", "no file list check"),
    ("npm-publish.yml", " --provenance --access public\n", " --access public\n", "last step is not the upload command"),
    ("npm-publish.yml", "npm publish ./package/smartwire-*.tgz", "npm publish", "last step is not the upload command"),
    ("npm-publish.yml", "    permissions:\n      id-token: write\n", "", "publish: the permissions"),
    ("npm-publish.yml", "    permissions:\n      id-token: write\n", "    permissions:\n      id-token: write\n      contents: write\n",
     "publish: the permissions"),
    ("npm-publish.yml", "          npm publish ./package/smartwire-*.tgz --provenance --access public\n",
     "          npm publish ./package/smartwire-*.tgz --provenance --access public\n        env:\n          NODE_AUTH_TOKEN: ${{ secrets.NPM_TOKEN }}\n",
     "the login settings"),
    ("npm-publish.yml", "          set -euo pipefail\n", "", "set -euo pipefail"),
    ("npm-publish.yml", "head -n 1)\" = 11.5.1 ]", "head -n 1)\" = 10.0.0 ]", "the npm 11.5.1 check is missing"),
    ("npm-publish.yml", "    steps:\n      - uses: actions/download-artifact@",
     "    steps:\n      - uses: actions/checkout@" + SHA + "\n      - uses: actions/download-artifact@", "checkout rule"),
    ("npm-publish.yml", "    runs-on: ubuntu-latest\n    environment:", "    runs-on: [self-hosted, smartwire-lab]\n    environment:",
     "not on a GitHub-hosted runner"),
    ("nuget-publish.yml", "      name: nuget\n", "      name: release\n", "environment is not nuget"),
    ("nuget-publish.yml", "      - run: dotnet run --project tests/AuthSecurityTest\n", "", "tests/AuthSecurityTest' is missing"),
    ("nuget-publish.yml", "registry_packages.py nupkg", "registry_packages.py tag", "no file list check"),
    ("nuget-publish.yml", "    permissions:\n      id-token: write\n", "", "publish: the permissions"),
    ("nuget-publish.yml", "    runs-on: ubuntu-latest\n    environment:", "    runs-on: [self-hosted, smartwire-lab]\n    environment:",
     "not on a GitHub-hosted runner"),
    ("nuget-publish.yml", "NUGET_TOKEN_URL: https://www.nuget.org/api/v2/token", "NUGET_TOKEN_URL: https://example.org/api/v2/token",
     "exactly the login settings"),
    ("nuget-publish.yml", "NUGET_USER: ${{ vars.NUGET_USER }}", "NUGET_USER: someone", "exactly the login settings"),
    ("nuget-publish.yml", "NUGET_USER: ${{ vars.NUGET_USER }}", "NUGET_USER: ${{ secrets.NUGET_USER }}", "exactly the login settings"),
    ("nuget-publish.yml", "          set -euo pipefail\n", "", "set -euo pipefail"),
    ("nuget-publish.yml", '--api-key "$key" --source "$NUGET_SOURCE"', '--api-key "$key" --source "$NUGET_SOURCE" --skip-duplicate',
     "last step is not the upload command"),
    ("nuget-publish.yml", "    steps:\n      - uses: actions/download-artifact@",
     "    steps:\n      - uses: NuGet/login@8d196754b4036150537f80ac539e15c2f1028841\n      - uses: actions/download-artifact@",
     "not an actions/* action"),
    ("rubygems-publish.yml", "      name: rubygems\n", "      name: release\n", "environment is not rubygems"),
    ("rubygems-publish.yml", '    tags: ["ruby-v*"]', '    tags: ["v*"]', "triggers"),
    ("rubygems-publish.yml", "      - run: ruby smartwire-ruby/test/gem_deps_test.rb\n", "", "gem_deps_test.rb' is missing"),
    ("rubygems-publish.yml", "      - run: ruby smartwire-ruby/test/connect_298_test.rb\n", "", "connect_298_test.rb' is missing"),
    ("rubygems-publish.yml", "registry_packages.py gem", "registry_packages.py tag", "no file list check"),
    ("rubygems-publish.yml", "    permissions:\n      id-token: write\n", "", "publish: the permissions"),
    ("rubygems-publish.yml", "    runs-on: ubuntu-latest\n    environment:", "    runs-on: [self-hosted, smartwire-lab]\n    environment:",
     "not on a GitHub-hosted runner"),
    ("rubygems-publish.yml", 'RUBYGEMS_OWNER: "258233"', 'RUBYGEMS_OWNER: "1"', "exactly the login settings"),
    ("rubygems-publish.yml", 'RUBYGEMS_OWNER: "258233"', "RUBYGEMS_OWNER: ${{ vars.RUBYGEMS_OWNER }}", "exactly the login settings"),
    ("rubygems-publish.yml", "RUBYGEMS_AUDIENCE: rubygems.org", "RUBYGEMS_AUDIENCE: https://rubygems.org", "exactly the login settings"),
    ("rubygems-publish.yml", "RUBYGEMS_EXCHANGE_URL: https://rubygems.org/", "RUBYGEMS_EXCHANGE_URL: https://example.org/",
     "exactly the login settings"),
    ("rubygems-publish.yml", "          set -euo pipefail\n", "", "set -euo pipefail"),
    ("rubygems-publish.yml", ' --host "$RUBYGEMS_HOST"\n', "\n", "last step is not the upload command"),
    ("rubygems-publish.yml", "    steps:\n      - uses: actions/download-artifact@",
     "    steps:\n      - uses: rubygems/configure-rubygems-credentials@c6ca7f4bac0e29c9bde8eeae0a0a986b27efa05f\n"
     "      - uses: actions/download-artifact@", "not an actions/* action"),
    ("rubygems-publish.yml", "      - uses: actions/download-artifact@",
     "      - run: gem push package/smartwire-*.gem\n      - uses: actions/download-artifact@", "more than one upload command"),
]
CASES = [(name, old, new, expect) for only, old, new, expect in MUTATIONS
         for name in sorted(SPECS) if only in (None, name)]


@pytest.mark.parametrize("name, old, new, expect", CASES)
def test_a_broken_workflow_rule_is_named(name, old, new, expect):
    spec = SPECS[name]
    text = (WORKFLOWS / name).read_text()
    assert old in text, "the mutation does not apply to %s any more" % name
    broken = text.replace(old, new)
    bad = problems(broken, spec, _spec_ci_runs(spec))
    assert any(expect in line for line in bad), bad


# ---- part 3: the manifests --------------------------------------------------------

REPOSITORY = "https://github.com/smart-associates/smartwire"
AUTHOR = "Smart Associates Limited <smartwire-support@smart.associates>"
NOTICE = ("IBM®, Netezza® and PureData® are trademarks or registered trademarks of International "
          "Business Machines Corporation. Smart Associates Limited is not affiliated with, endorsed "
          "by, or sponsored by IBM. These marks are used only to describe compatibility.")
# A relative link or image works on GitHub only, not on the registry page.
RELATIVE_LINK = re.compile(r"\]\((?!https://|#)[^)]*\)|<img[^>]+src=\"(?!https://)")


def _cargo():
    return tomllib.loads((RUST / "Cargo.toml").read_text(encoding="utf-8"))


def test_the_crate_manifest_obeys_the_crates_io_rules():
    doc = _cargo()
    pkg = doc["package"]
    assert pkg["name"] == "smartwire" and doc["lib"]["name"] == "smartwire_rs"
    assert rp.VERSION.fullmatch(pkg["version"])
    assert pkg["license"] == "MIT" and pkg["authors"] == [AUTHOR]
    assert pkg["repository"] == REPOSITORY
    assert pkg["homepage"] == "https://smart-associates.biz"
    assert pkg["documentation"] == "https://docs.rs/smartwire"
    assert pkg["readme"] == "README.md"
    assert "Tested on NPS 7.2 and NPS 11.2" in pkg["description"]
    # crates.io: 5 keywords at most, 20 characters each at most.
    assert 1 <= len(pkg["keywords"]) <= 5
    for word in pkg["keywords"]:
        assert re.fullmatch(r"[a-z0-9][a-z0-9_+-]{0,19}", word), word
    assert {"netezza", "ibm-netezza", "nps", "puredata"} <= set(pkg["keywords"])
    assert 1 <= len(pkg["categories"]) <= 5 and "database" in pkg["categories"]
    assert pkg["include"] == ["/src/**", "/README.md", "/LICENSE"]
    assert (RUST / "LICENSE").read_text() == (NODE / "LICENSE").read_text()


def test_each_crate_dependency_comes_from_crates_io():
    """crates.io refuses a package with a path or git dependency."""
    doc = _cargo()
    tables = [doc.get("dependencies", {}), doc.get("dev-dependencies", {}), doc.get("build-dependencies", {})]
    for target in doc.get("target", {}).values():
        tables += [target.get("dependencies", {}), target.get("dev-dependencies", {})]
    for table in tables:
        for name, dep in table.items():
            if isinstance(dep, dict):
                assert not {"path", "git", "registry", "registry-index"} & set(dep), name
                assert dep.get("version"), name
    for name, dep in doc.get("dependencies", {}).items():
        assert isinstance(dep, dict) and dep.get("optional") is True, "%s: the default build has no dependency" % name


def test_cargo_lock_has_the_manifest_version():
    lock = tomllib.loads((RUST / "Cargo.lock").read_text(encoding="utf-8"))
    own = [p for p in lock["package"] if p["name"] == "smartwire"]
    assert [p["version"] for p in own] == [_cargo()["package"]["version"]]
    assert "source" not in own[0]


def test_the_npm_manifest_obeys_the_npm_rules():
    pkg = json.loads((NODE / "package.json").read_text(encoding="utf-8"))
    assert pkg["name"] == "smartwire" and rp.VERSION.fullmatch(pkg["version"])
    assert pkg["license"] == "MIT" and pkg["author"] == AUTHOR
    assert pkg["homepage"] == "https://smart-associates.biz"
    # npm compares repository.url with the repository of the workflow run
    # before it accepts a provenance statement.
    assert pkg["repository"] == {"type": "git", "url": "git+" + REPOSITORY + ".git",
                                 "directory": "smartwire-drivers/smartwire-node"}
    assert pkg["publishConfig"] == {"access": "public", "registry": "https://registry.npmjs.org/", "provenance": True}
    assert {"netezza", "ibm-netezza", "nps", "netezza-performance-server", "puredata",
            "puredata-system-for-analytics"} <= set(pkg["keywords"])
    assert "Tested on NPS 7.2 and NPS 11.2" in pkg["description"]
    assert pkg["files"] == ["dist/", "session-settings.json", "catalog-queries.json", "bulk-load.json", "README.md", "LICENSE"]
    assert "dependencies" not in pkg, "the driver has no runtime dependency"
    # npm runs these scripts at "npm publish" and at "npm pack". None may exist:
    # the publish job must run no code of the repository.
    assert not {"prepublish", "prepublishOnly", "prepack", "postpack", "prepare", "publish", "postpublish",
                "preinstall", "install", "postinstall"} & set(pkg["scripts"])
    lock = json.loads((NODE / "package-lock.json").read_text(encoding="utf-8"))
    assert lock["version"] == pkg["version"] == lock["packages"][""]["version"]


@pytest.mark.parametrize("readme", [RUST / "README.md", NODE / "README.md"], ids=["rust", "node"])
def test_the_readme_works_alone_on_the_registry_page(readme):
    text = readme.read_text(encoding="utf-8")
    assert NOTICE in text
    assert RELATIVE_LINK.findall(text) == []
    assert "is not on crates.io" not in text and "is not on npm" not in text
    assert "NPS 7.2" in text and "11.2" in text


def _csproj():
    import xml.etree.ElementTree as ET
    return ET.parse(CSPROJ).getroot()


def test_the_nuget_project_keeps_the_assembly_of_the_installers():
    """Version is the assembly version in the committed installers. Only
    PackageVersion follows the dotnet-v tag. A property that changes the
    assembly bytes (RepositoryUrl) is set only in the NuGet build."""
    root = _csproj()
    plain = {el.tag: el.text for group in root.findall("PropertyGroup") if group.get("Condition") is None
             for el in group}
    assert rp.VERSION.fullmatch(plain["Version"]) and rp.VERSION.fullmatch(plain["PackageVersion"])
    assert plain["PackageId"] == rp.NUPKG_ID and plain["Authors"] == "Smart Associates Limited"
    assert plain["PackageLicenseExpression"] == "MIT" and plain["PackageReadmeFile"] == "README.md"
    assert set(rp.NUPKG_TAGS) <= set(plain["PackageTags"].split())
    for name in ("RepositoryUrl", "RepositoryType", "PublishRepositoryUrl", "Copyright", "Company", "Product"):
        assert name not in plain, "%s changes the assembly; set it only in the NuGet build" % name
    cond = [g for g in root.findall("PropertyGroup") if g.get("Condition") is not None]
    assert [g.get("Condition") for g in cond] == ["'$(SmartWireNuGetBuild)' == 'true'"]
    assert {el.tag: el.text for el in cond[0]} == {"RepositoryUrl": rp.REPOSITORY, "RepositoryType": "git"}
    text = (WORKFLOWS / "nuget-publish.yml").read_text()
    assert "dotnet pack -c Release -p:SmartWireNuGetBuild=true " in text
    assert "-getProperty:PackageVersion" in text
    readme = (DOTNET / "README.md").read_text(encoding="utf-8")
    assert rp.NOTICE in readme and rp.RELATIVE_LINK.findall(readme) == []
    assert "dotnet add package SmartAssociates.SmartWire" in readme


# ---- the NuGet package check --------------------------------------------------------

NUSPEC = """<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2012/06/nuspec.xsd">
  <metadata>
    <id>SmartAssociates.SmartWire</id>
    <version>0.2.13</version>
    <authors>Smart Associates Limited</authors>
    <license type="expression">MIT</license>
    <licenseUrl>https://licenses.nuget.org/MIT</licenseUrl>
    <readme>README.md</readme>
    <projectUrl>https://smart-associates.biz/</projectUrl>
    <description>A driver. Tested on NPS 7.2 and NPS 11.2.</description>
    <tags>netezza ibm-netezza nps netezza-performance-server puredata puredata-system-for-analytics sql</tags>
    <repository type="git" url="https://github.com/smart-associates/smartwire" commit="%s" />
    <dependencies><group targetFramework="net8.0" /><group targetFramework="net10.0" /><group targetFramework="net11.0" /></dependencies>
  </metadata>
</package>""" % ("ab" * 20)
PSMDCP = "package/services/metadata/core-properties/%s.psmdcp" % ("0f" * 16)


def _nupkg(path, nuspec=NUSPEC, readme=None, drop=(), add=()):
    files = {"[Content_Types].xml": "x", "_rels/.rels": "x", PSMDCP: "x",
             "SmartAssociates.SmartWire.nuspec": "\ufeff" + nuspec,
             "README.md": "# driver\n\n*%s*\n" % rp.NOTICE if readme is None else readme,
             "lib/net8.0/SmartAssociates.SmartWire.dll": "MZ",
             "lib/net10.0/SmartAssociates.SmartWire.dll": "MZ",
             "lib/net11.0/SmartAssociates.SmartWire.dll": "MZ"}
    for name in add:
        files[name] = "x"
    with zipfile.ZipFile(path, "w") as z:
        for name, data in files.items():
            if name not in drop:
                z.writestr(name, data)
    return str(path)


def test_the_good_nupkg_passes(tmp_path):
    assert rp.check_nupkg(_nupkg(tmp_path / "p.nupkg"), "0.2.13") == []
    assert rp.main(["nupkg", _nupkg(tmp_path / "q.nupkg"), "0.2.13"]) == 0
    assert rp.main(["nupkg", _nupkg(tmp_path / "q.nupkg"), "0.2.14"]) == 1


def test_the_deterministic_core_properties_name_passes(tmp_path):
    # The SDK of the GitHub runner names the file "nuget.psmdcp". The first tag
    # run refused the package for this name.
    fixed = "package/services/metadata/core-properties/nuget.psmdcp"
    assert rp.check_nupkg(_nupkg(tmp_path / "p.nupkg", drop=(PSMDCP,), add=(fixed,)), "0.2.13") == []


@pytest.mark.parametrize("name", [
    "package/services/metadata/core-properties/other.psmdcp",
    "package/services/metadata/core-properties/nuget.psmdcp.exe",
    "package/services/metadata/core-properties/sub/nuget.psmdcp",
])
def test_another_core_properties_name_is_refused(tmp_path, name):
    bad = rp.check_nupkg(_nupkg(tmp_path / "p.nupkg", drop=(PSMDCP,), add=(name,)), "0.2.13")
    assert any("must not be in the package" in line for line in bad), bad


@pytest.mark.parametrize("old, new, expect", [
    ("<id>SmartAssociates.SmartWire</id>", "<id>SmartWire</id>", "the id is not"),
    ("<version>0.2.13</version>", "<version>0.2.11</version>", "differs from 0.2.13"),
    ("<authors>Smart Associates Limited</authors>", "<authors>root</authors>", "the authors are not"),
    ('<license type="expression">MIT</license>', '<license type="expression">Apache-2.0</license>', "the licence is not"),
    ('<license type="expression">MIT</license>', "", "the licence is not"),
    ("<readme>README.md</readme>", "", "the readme is not"),
    ("https://smart-associates.biz/", "https://example.org/", "the project URL is wrong"),
    (" Tested on NPS 7.2 and NPS 11.2.", "", "the description lacks"),
    (" puredata ", " ", "the tags lack ['puredata']"),
    ('url="https://github.com/smart-associates/smartwire"', 'url="https://github.com/other/smartwire"', "the repository is not"),
    ('<repository type="git" url="https://github.com/smart-associates/smartwire" commit="%s" />' % ("ab" * 20), "",
     "the repository is not"),
    ('<group targetFramework="net10.0" />', '<group targetFramework="net10.0"><dependency id="X" version="1.0.0" /></group>',
     "has a dependency"),
])
def test_a_bad_nuspec_is_refused(tmp_path, old, new, expect):
    assert old in NUSPEC
    bad = rp.check_nupkg(_nupkg(tmp_path / "p.nupkg", nuspec=NUSPEC.replace(old, new)), "0.2.13")
    assert any(expect in line for line in bad), bad


@pytest.mark.parametrize("change, expect", [
    ({"add": ["lib/net8.0/SmartAssociates.SmartWire.pdb"]}, "SmartWire.pdb must not be in the package"),
    ({"add": ["content/session.conf"]}, "content/session.conf must not be"),
    ({"drop": ["README.md"]}, "README.md is not in the package"),
    ({"drop": ["lib/net8.0/SmartAssociates.SmartWire.dll"]}, "SmartWire.dll is not in the package"),
    ({"drop": ["lib/net10.0/SmartAssociates.SmartWire.dll"]}, "net10.0/SmartAssociates.SmartWire.dll is not in the package"),
    ({"drop": ["lib/net11.0/SmartAssociates.SmartWire.dll"]}, "net11.0/SmartAssociates.SmartWire.dll is not in the package"),
    ({"drop": [PSMDCP]}, "not exactly one core-properties file"),
    ({"readme": "# driver for IBM Netezza\n"}, "lacks the trademark notice"),
    ({"readme": "see [the guide](INSTALL.md)\n\n*%s*\n" % rp.NOTICE}, "has a relative link"),
])
def test_a_bad_nupkg_is_refused(tmp_path, change, expect):
    bad = rp.check_nupkg(_nupkg(tmp_path / "p.nupkg", **change), "0.2.13")
    assert any(expect in line for line in bad), bad


# ---- part 4: the NuGet login of the publish step, against a local server -----------

JWT, KEY = "oidc-jwt-" + "j" * 24, "nuget-key-" + "k" * 24
GOOD_OIDC = (200, json.dumps({"value": JWT}))
GOOD_TOKEN = (200, json.dumps({"apiKey": KEY, "expires": "soon"}))


class _Server(http.server.ThreadingHTTPServer):
    def __init__(self, oidc, token):
        self.answers, self.seen = {"GET": oidc, "POST": token}, []

        class Handler(http.server.BaseHTTPRequestHandler):
            def _answer(self, method):
                size = int(self.headers.get("Content-Length") or 0)
                self.server.seen.append((method, self.path, dict(self.headers), self.rfile.read(size).decode()))
                code, body = self.server.answers[method]
                self.send_response(code)
                self.send_header("Content-Length", str(len(body.encode())))
                self.end_headers()
                self.wfile.write(body.encode())

            def do_GET(self):
                self._answer("GET")

            def do_POST(self):
                self._answer("POST")

            def log_message(self, *args):
                pass

        super().__init__(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.serve_forever, daemon=True).start()


def _login(tmp_path, oidc=GOOD_OIDC, token=GOOD_TOKEN, user="smartuser", packages=1, down=False):
    """Run the real last step of nuget-publish.yml. "dotnet" is a recorder."""
    doc = yaml.safe_load((WORKFLOWS / "nuget-publish.yml").read_text())
    step = doc["jobs"]["publish"]["steps"][-1]
    work, tools = tmp_path / "work", tmp_path / "bin"
    (work / "package").mkdir(parents=True)
    tools.mkdir()
    for i in range(packages):
        (work / "package" / ("SmartAssociates.SmartWire.0.2.%d.nupkg" % (13 + i))).write_bytes(b"PK")
    pushed = tmp_path / "pushed.json"
    recorder = tools / "dotnet"
    recorder.write_text("#!/usr/bin/env python3\nimport json, sys\njson.dump(sys.argv[1:], open(%r, 'w'))\n" % str(pushed))
    recorder.chmod(0o755)
    server = _Server(oidc, token)
    base = "http://127.0.0.1:%d" % server.server_address[1]
    if down:
        server.shutdown()
        server.server_close()
    env = {"PATH": "%s:%s" % (tools, os.environ["PATH"]), "HOME": str(tmp_path), "NO_PROXY": "127.0.0.1",
           "RUNNER_TEMP": str(tmp_path), "TMPDIR": str(tmp_path),
           "ACTIONS_ID_TOKEN_REQUEST_URL": base + "/oidc?api-version=2", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "request-token",
           "NUGET_USER": user, "NUGET_TOKEN_URL": base + "/api/v2/token", "NUGET_SOURCE": NUGET_ENV["NUGET_SOURCE"]}
    try:
        run = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]], cwd=work, env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
    finally:
        if not down:
            server.shutdown()
            server.server_close()
    args = json.loads(pushed.read_text()) if pushed.exists() else None
    left = [p.name for p in tmp_path.iterdir() if p.name.startswith("tmp.")]
    return run, args, server.seen, left


def test_the_nuget_login_pushes_with_the_key_of_nuget_org(tmp_path):
    run, args, seen, left = _login(tmp_path)
    assert run.returncode == 0, run.stdout + run.stderr
    assert args == ["nuget", "push", "package/SmartAssociates.SmartWire.0.2.13.nupkg", "--api-key", KEY,
                    "--source", "https://api.nuget.org/v3/index.json"]
    (m1, path1, head1, _), (m2, path2, head2, body2) = seen
    assert (m1, path1) == ("GET", "/oidc?api-version=2&audience=https%3A%2F%2Fwww.nuget.org")
    assert head1["Authorization"] == "bearer request-token"
    assert (m2, path2) == ("POST", "/api/v2/token")
    assert head2["Authorization"] == "Bearer " + JWT and head2["Content-Type"] == "application/json"
    assert json.loads(body2) == {"username": "smartuser", "tokenType": "ApiKey"}
    # The log shows the token and the key only in the mask commands.
    lines = run.stdout.splitlines()
    assert "::add-mask::" + JWT in lines and "::add-mask::" + KEY in lines
    for secret in (JWT, KEY, "request-token"):
        shown = [line for line in lines + run.stderr.splitlines() if secret in line]
        assert all(line.startswith("::add-mask::") for line in shown), shown
    assert left == [], "the answer file stays on the runner"


@pytest.mark.parametrize("change, expect", [
    ({"oidc": (500, "down")}, "OIDC provider answered HTTP 500"),
    ({"oidc": (200, "{}")}, "OIDC answer has no token"),
    ({"oidc": (200, '{"value": ""}')}, "OIDC answer has no token"),
    ({"oidc": (200, '{"value": null}')}, "OIDC answer has no token"),
    ({"oidc": (200, "<html>")}, "OIDC answer has no token"),
    ({"token": (401, '{"error": "No matching trust policy"}')}, "answered HTTP 401: No matching trust policy"),
    ({"token": (403, "<html>forbidden</html>")}, "answered HTTP 403"),
    ({"token": (500, "")}, "answered HTTP 500"),
    # Only 200 is a good answer, also when the body has a key.
    ({"token": (201, json.dumps({"apiKey": KEY}))}, "answered HTTP 201"),
    ({"token": (200, "{}")}, "has no apiKey"),
    ({"token": (200, '{"apiKey": ""}')}, "has no apiKey"),
    ({"token": (200, '{"apiKey": null}')}, "has no apiKey"),
    ({"token": (200, '{"apiKey": 5}')}, "has no apiKey"),
    ({"token": (200, "not json")}, "has no apiKey"),
    ({"user": ""}, "NUGET_USER is empty"),
    ({"packages": 2}, "Not exactly one package file"),
    ({"packages": 0}, "Not exactly one package file"),
    ({"down": True}, "No answer from the GitHub OIDC provider"),
])
def test_the_nuget_login_fails_closed(tmp_path, change, expect):
    run, args, seen, left = _login(tmp_path, **change)
    assert run.returncode != 0
    assert args is None, "the push ran after a failed login"
    assert "::error::" in run.stdout and expect in run.stdout, run.stdout + run.stderr
    assert KEY not in run.stdout + run.stderr
    if "user" in change or "packages" in change:
        assert seen == [], "a request went out before the input checks"
    assert left == []


# ---- the gem (rubygems-publish.yml) ------------------------------------------------

GEM_LIB = ["lib/smartwire.rb", "lib/smartwire/version.rb", "lib/smartwire/session-settings.json"]
GEM_SPEC = {
    "name": "smartwire", "version": "0.2.13", "platform": "ruby",
    "authors": ["Smart Associates Limited"], "email": ["smartwire-support@smart.associates"],
    "licenses": ["MIT"], "homepage": rp.REPOSITORY,
    "metadata": {"source_code_uri": rp.REPOSITORY + "/tree/main/smartwire-drivers/smartwire-ruby",
                 "rubygems_mfa_required": "true", "allowed_push_host": "https://rubygems.org"},
    "summary": "x", "description": "A driver. Tested on NPS 7.2 and NPS 11.2. " + rp.NOTICE,
    "required_ruby_version": ">= 3.0", "dependencies": [["bigdecimal", "runtime", ">= 0"]],
    "executables": [], "extensions": [], "files": sorted(["LICENSE", "README.md"] + GEM_LIB),
    "cert_chain": [], "signing_key": "",
}


def _gem(path, files=None, members=None, readme=None):
    """A .gem file: an outer tar of three members; data.tar.gz holds the files."""
    import tarfile
    files = ["LICENSE", "README.md"] + GEM_LIB if files is None else files

    def tar_bytes(entries, gz):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz" if gz else "w") as tar:
            for name, data in entries.items():
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        return buf.getvalue()

    text = "# driver\n\n*%s*\n" % rp.NOTICE if readme is None else readme
    data = {name: (text.encode() if name == "README.md" else b"x") for name in files}
    outer = {"metadata.gz": b"m", "data.tar.gz": tar_bytes(data, True), "checksums.yaml.gz": b"c"}
    for name in members or ():
        outer[name] = b"s"
    pathlib.Path(path).write_bytes(tar_bytes(outer, False))
    return str(path)


def test_the_good_gem_passes(tmp_path):
    assert rp.check_gem(_gem(tmp_path / "g.gem"), "0.2.13", GEM_LIB, spec=dict(GEM_SPEC)) == []


@pytest.mark.parametrize("key, value, expect", [
    ("name", "smartwire-ruby", "the name is not smartwire"),
    ("version", "0.2.12", "differs from 0.2.13"),
    ("platform", "x86_64-linux", "the platform is not ruby"),
    ("authors", ["Smart Associates"], "the authors are not"),
    ("email", ["root@localhost"], "the email is not"),
    ("licenses", ["Apache-2.0"], "the licence is not MIT"),
    ("licenses", [], "the licence is not MIT"),
    ("homepage", "https://example.org", "the homepage is not"),
    ("metadata", {"rubygems_mfa_required": "true", "allowed_push_host": "https://rubygems.org"}, "source_code_uri"),
    ("metadata", {"source_code_uri": rp.REPOSITORY + "/x", "allowed_push_host": "https://rubygems.org"},
     "rubygems_mfa_required"),
    ("metadata", {"source_code_uri": rp.REPOSITORY + "/x", "rubygems_mfa_required": "true"}, "allowed_push_host"),
    ("description", "A driver. " + rp.NOTICE, "lacks 'Tested on NPS 7.2 and NPS 11.2'"),
    ("description", "A driver. Tested on NPS 7.2 and NPS 11.2.", "lacks the trademark notice"),
    ("required_ruby_version", ">= 0", "required Ruby version"),
    ("dependencies", [], "the dependencies"),
    ("dependencies", [["bigdecimal", "runtime", ">= 0"], ["base64", "runtime", ">= 0"]], "the dependencies"),
    ("dependencies", [["bigdecimal", "runtime", ">= 0"], ["fiddle", "runtime", ">= 0"]], "the dependencies"),
    ("dependencies", [["bigdecimal", "development", ">= 0"]], "the dependencies"),
    ("executables", ["smartwire"], "has an executable"),
    ("extensions", ["ext/extconf.rb"], "has a native extension"),
    ("cert_chain", ["-----BEGIN CERTIFICATE-----"], "is signed"),
    ("files", ["LICENSE"], "metadata file list differs"),
])
def test_a_bad_gemspec_is_refused(tmp_path, key, value, expect):
    spec = dict(GEM_SPEC)
    spec[key] = value
    bad = rp.check_gem(_gem(tmp_path / "g.gem"), "0.2.13", GEM_LIB, spec=spec)
    assert any(expect in line for line in bad), bad


@pytest.mark.parametrize("change, expect", [
    ({"files": ["LICENSE", "README.md"] + GEM_LIB + ["test/connect_238_test.rb"]}, "test/connect_238_test.rb must not be"),
    ({"files": ["LICENSE", "README.md"] + GEM_LIB + ["blog.html"]}, "blog.html must not be"),
    ({"files": ["LICENSE", "README.md"] + GEM_LIB + ["smartwire.gemspec"]}, "smartwire.gemspec must not be"),
    ({"files": ["README.md"] + GEM_LIB}, "LICENSE is not in the package"),
    ({"files": ["LICENSE", "README.md"] + GEM_LIB[:2]}, "session-settings.json is not in the package"),
    ({"members": ["metadata.gz.sig"]}, "metadata.gz.sig must not be"),
    ({"readme": "# driver for IBM Netezza\n"}, "README.md lacks the trademark notice"),
])
def test_a_bad_gem_is_refused(tmp_path, change, expect):
    spec = dict(GEM_SPEC)
    if "files" in change:
        spec["files"] = sorted(change["files"])
    bad = rp.check_gem(_gem(tmp_path / "g.gem", **change), "0.2.13", GEM_LIB, spec=spec)
    assert any(expect in line for line in bad), bad


def test_a_gem_without_lib_smartwire_rb_is_refused(tmp_path):
    bad = rp.check_gem(_gem(tmp_path / "g.gem"), "0.2.13", GEM_LIB[1:], spec=dict(GEM_SPEC))
    assert any("lib/smartwire.rb is not a tracked file" in line for line in bad), bad


def _ruby_version():
    out = subprocess.run(["ruby", "-e", 'load ARGV[0]; print SmartWire::VERSION',
                          str(RUBY / "lib/smartwire/version.rb")], check=True, stdout=subprocess.PIPE)
    return out.stdout.decode()


def test_the_real_gem_builds_and_passes_the_check(tmp_path, monkeypatch):
    """gem build of the real gemspec, then the check with the metadata that
    RubyGems reads. The same commands run in rubygems-publish.yml."""
    version = _ruby_version()
    assert rp.VERSION.fullmatch(version)
    out = tmp_path / ("smartwire-%s.gem" % version)
    subprocess.run(["gem", "build", "smartwire.gemspec", "--output", str(out)], cwd=RUBY, check=True,
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    monkeypatch.chdir(RUBY)
    assert rp.main(["gem", str(out), version]) == 0
    assert rp.main(["gem", str(out), "9.9.9"]) == 1
    # The data files that lib/ reads at run time are tracked below lib/, so the gem holds them.
    lib = rp._tracked_src("lib")
    for name in ("session-settings.json", "catalog-queries.json", "error-rules.json"):
        assert "lib/smartwire/" + name in lib


def test_the_ruby_driver_files_for_the_gem():
    assert (RUBY / "LICENSE").read_text() == (NODE / "LICENSE").read_text()
    readme = (RUBY / "README.md").read_text(encoding="utf-8")
    assert rp.NOTICE in readme
    assert "gem install smartwire" in readme
    assert "ruby -I /path/to/smartwire-drivers/smartwire-ruby/lib" in readme, "keep the source-tree install text"
    spec = (RUBY / "smartwire.gemspec").read_text(encoding="utf-8")
    assert "s.version = SmartWire::VERSION" in spec
    text = (WORKFLOWS / "rubygems-publish.yml").read_text()
    assert "gem build smartwire.gemspec --output" in text and "bash test/gem_smoke.sh" in text
    ci = CI.read_text()
    assert "bash test/gem_smoke.sh" in ci and "registry_packages.py gem" in ci


# ---- the RubyGems login of the publish step, against a local server ------------------

GEM_JWT, GEM_KEY = "oidc-jwt-" + "g" * 24, "rubygems_" + "r" * 48
GOOD_EXCHANGE = (201, json.dumps({"rubygems_api_key": GEM_KEY, "name": "GitHub smartwire 2026-12-12T11:00:00Z",
                                  "scopes": ["push_rubygem"], "owner": "smartassociates",
                                  "expires_at": "2026-12-12T11:15:00Z"}))


def _gem_login(tmp_path, oidc=(200, json.dumps({"value": GEM_JWT})), exchange=GOOD_EXCHANGE, owner="258233",
               gems=1, down=False):
    """Run the real last step of rubygems-publish.yml. "gem" is a recorder."""
    doc = yaml.safe_load((WORKFLOWS / "rubygems-publish.yml").read_text())
    step = doc["jobs"]["publish"]["steps"][-1]
    work, tools = tmp_path / "work", tmp_path / "bin"
    (work / "package").mkdir(parents=True)
    tools.mkdir()
    for i in range(gems):
        (work / "package" / ("smartwire-0.2.%d.gem" % (13 + i))).write_bytes(b"gem")
    pushed = tmp_path / "pushed.json"
    recorder = tools / "gem"
    recorder.write_text("#!/usr/bin/env python3\nimport json, os, sys\n"
                        "json.dump([sys.argv[1:], os.environ.get('GEM_HOST_API_KEY')], open(%r, 'w'))\n" % str(pushed))
    recorder.chmod(0o755)
    server = _Server(oidc, exchange)
    base = "http://127.0.0.1:%d" % server.server_address[1]
    if down:
        server.shutdown()
        server.server_close()
    env = {"PATH": "%s:%s" % (tools, os.environ["PATH"]), "HOME": str(tmp_path), "NO_PROXY": "127.0.0.1",
           "RUNNER_TEMP": str(tmp_path), "TMPDIR": str(tmp_path),
           "ACTIONS_ID_TOKEN_REQUEST_URL": base + "/oidc?api-version=2", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "request-token",
           "RUBYGEMS_OWNER": owner, "RUBYGEMS_AUDIENCE": RUBYGEMS_ENV["RUBYGEMS_AUDIENCE"],
           "RUBYGEMS_EXCHANGE_URL": base + "/api/v1/oidc/trusted_publisher/exchange_token",
           "RUBYGEMS_HOST": RUBYGEMS_ENV["RUBYGEMS_HOST"]}
    try:
        run = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]], cwd=work, env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
    finally:
        if not down:
            server.shutdown()
            server.server_close()
    record = json.loads(pushed.read_text()) if pushed.exists() else None
    left = [p.name for p in tmp_path.iterdir() if p.name.startswith("tmp.")]
    return run, record, server.seen, left


def test_the_rubygems_login_pushes_with_the_key_of_rubygems_org(tmp_path):
    run, record, seen, left = _gem_login(tmp_path)
    assert run.returncode == 0, run.stdout + run.stderr
    args, key = record
    assert args == ["push", "package/smartwire-0.2.13.gem", "--host", "https://rubygems.org"]
    assert key == GEM_KEY
    (m1, path1, head1, _), (m2, path2, head2, body2) = seen
    assert (m1, path1) == ("GET", "/oidc?api-version=2&audience=rubygems.org")
    assert head1["Authorization"] == "bearer request-token"
    assert (m2, path2) == ("POST", "/api/v1/oidc/trusted_publisher/exchange_token")
    assert head2["Content-Type"] == "application/json" and head2["Accept"] == "application/json"
    assert "Authorization" not in head2
    # The owner is a string, as the action sends it and the server requires.
    assert json.loads(body2) == {"jwt": GEM_JWT, "owner": "258233"}
    lines = run.stdout.splitlines()
    assert "::add-mask::" + GEM_JWT in lines and "::add-mask::" + GEM_KEY in lines
    for secret in (GEM_JWT, GEM_KEY, "request-token"):
        shown = [line for line in lines + run.stderr.splitlines() if secret in line]
        assert all(line.startswith("::add-mask::") for line in shown), shown
    # The log shows the fields of the key without the key.
    assert any('"scopes":["push_rubygem"]' in line for line in lines)
    assert left == [], "the answer file stays on the runner"


@pytest.mark.parametrize("change, expect", [
    ({"oidc": (500, "down")}, "OIDC provider answered HTTP 500"),
    ({"oidc": (200, "{}")}, "OIDC answer has no token"),
    ({"oidc": (200, '{"value": ""}')}, "OIDC answer has no token"),
    ({"oidc": (200, "<html>")}, "OIDC answer has no token"),
    ({"exchange": (400, '{"error":"Unknown owner \\"258233\\""}')}, 'answered HTTP 400: {"error":"Unknown owner'),
    ({"exchange": (404, '{"error":"Not Found"}')}, "answered HTTP 404"),
    ({"exchange": (422, '{"errors":{"jti":["must be unique"]}}')}, "answered HTTP 422"),
    ({"exchange": (500, "")}, "answered HTTP 500"),
    # Only 201 is a good answer, also when the body has a key.
    ({"exchange": (200, json.dumps({"rubygems_api_key": GEM_KEY}))}, "answered HTTP 200"),
    ({"exchange": (201, "{}")}, "has no rubygems_api_key"),
    ({"exchange": (201, '{"rubygems_api_key": ""}')}, "has no rubygems_api_key"),
    ({"exchange": (201, '{"rubygems_api_key": null}')}, "has no rubygems_api_key"),
    ({"exchange": (201, '{"rubygems_api_key": 5}')}, "has no rubygems_api_key"),
    ({"exchange": (201, "not json")}, "has no rubygems_api_key"),
    ({"owner": ""}, "RUBYGEMS_OWNER is not an account ID"),
    ({"owner": "smartassociates"}, "RUBYGEMS_OWNER is not an account ID"),
    ({"gems": 2}, "Not exactly one gem file"),
    ({"gems": 0}, "Not exactly one gem file"),
    ({"down": True}, "No answer from the GitHub OIDC provider"),
])
def test_the_rubygems_login_fails_closed(tmp_path, change, expect):
    run, record, seen, left = _gem_login(tmp_path, **change)
    assert run.returncode != 0
    assert record is None, "the push ran after a failed login"
    assert "::error::" in run.stdout and expect in run.stdout, run.stdout + run.stderr
    assert GEM_KEY not in run.stdout + run.stderr
    assert GEM_JWT not in run.stdout.replace("::add-mask::" + GEM_JWT, "") + run.stderr
    if "owner" in change or "gems" in change:
        assert seen == [], "a request went out before the input checks"
    assert left == []
