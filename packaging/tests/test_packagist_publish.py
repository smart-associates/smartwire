"""The publish rules of the PHP driver on Packagist (the publishing plan).

.github/workflows/packagist-publish.yml pushes the split history of
smartwire-drivers/smartwire-php to the mirror smart-associates/smartwire-php
and asks Packagist to read it. Four parts:
1. problems() lists each broken safety rule of the workflow text. One test
   passes the real file. The mutation tests break one rule each in a copy of
   the real text and assert that problems() names it, so no rule passes by
   accident.
2. The real push step runs against a local "mirror" behind a fake ssh: it
   pushes main and the tag, a second run changes nothing, and it never
   forces. The fake ssh checks the key file and the host key options. A
   hook on the mirror changes the refs after the push, and the read-back
   fails. The real fast-forward step of the check job runs against a local
   "public mirror".
3. The real Packagist step runs against a local HTTP server: it sends the
   documented request, and it fails closed on each bad answer.
4. scripts/ci/registry_packages.py composer refuses a bad dist archive, and
   the real archive of the PHP folder passes.
"""
import http.server
import importlib.util
import io
import json
import os
import pathlib
import re
import shutil
import stat
import subprocess
import tarfile
import threading

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/packagist-publish.yml"
CI = ROOT / ".github/workflows/ci.yml"
PHP = ROOT / "smartwire-drivers/smartwire-php"

_spec = importlib.util.spec_from_file_location("registry_packages", ROOT / "scripts/ci/registry_packages.py")
rp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rp)

PINNED = re.compile(r"actions/[a-z-]+@[0-9a-f]{40}")
# The host keys of github.com, as GitHub publishes them
# (https://api.github.com/meta, "ssh_keys"; the SHA256 fingerprints are on
# https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints).
GITHUB_HOST_KEYS = (
    "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n"
    "github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9n"
    "kt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=\n"
    "github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYr"
    "nZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2Y"
    "EFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6"
    "XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kq"
    "x5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=\n")
PUSH_ENV = {"PHP_MIRROR_DEPLOY_KEY": "${{ secrets.PHP_MIRROR_DEPLOY_KEY }}",
            "MIRROR_URL": "git@github.com:smart-associates/smartwire-php.git",
            "GITHUB_HOST_KEYS": GITHUB_HOST_KEYS}
# https://packagist.org/apidoc, "Update a package".
PACKAGIST_ENV = {"PACKAGIST_USERNAME": "${{ vars.PACKAGIST_USERNAME }}",
                 "PACKAGIST_API_TOKEN": "${{ secrets.PACKAGIST_API_TOKEN }}",
                 "PACKAGIST_UPDATE_URL": "https://packagist.org/api/update-package",
                 "MIRROR_REPOSITORY": "https://github.com/smart-associates/smartwire-php"}
SPLIT = 'git subtree split -q --prefix=smartwire-drivers/smartwire-php "$GITHUB_SHA"'
TREE = '"$GITHUB_SHA:smartwire-drivers/smartwire-php"'
PUSH = 'git -C "$work/repo.git" push --atomic "$MIRROR_URL" "${refs[@]}"'
FF_ENV = {"MIRROR_HTTPS": "https://github.com/smart-associates/smartwire-php"}
FF_FAIL = ('fail "The branch main of the mirror ($main) is not an ancestor of the split commit $split, so the push '
           'cannot be a fast-forward. Do not force the mirror. The owner decides the repair."')


def _ci_php_runs():
    """The PHP test commands of the job "scripting" in ci.yml: the source of
    truth for the tests that a release must pass."""
    ci = yaml.safe_load(CI.read_text())
    return [st["run"] for st in ci["jobs"]["scripting"]["steps"] if st.get("run", "").startswith("php ")]


# ---- part 1: the workflow text ---------------------------------------------------


def problems(text, ci_runs):
    """Each broken safety rule of packagist-publish.yml, as a sentence."""
    bad = []
    doc = yaml.safe_load(text)
    on = doc.get("on") or doc.get(True)
    jobs = doc["jobs"]
    if on != {"push": {"tags": ["php-v*"]}, "workflow_dispatch": None}:
        bad.append("the triggers are not the tag pattern php-v* and workflow_dispatch")
    if doc.get("permissions") != {"contents": "read"}:
        bad.append("the workflow permissions are not contents: read")
    if "continue-on-error" in text:
        bad.append("continue-on-error hides a failed step")
    if "|| true" in text:
        bad.append("'|| true' hides a failed command")
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    if re.search(r"--force|push -f\b|--mirror|\+\$split|\"\+|'\+refs", code):
        bad.append("a push can force")
    if list(jobs) != ["check", "publish"]:
        bad.append("the jobs are not check, publish")
        return bad
    check, publish = jobs["check"], jobs["publish"]
    for name, job in jobs.items():
        if job.get("runs-on") != "ubuntu-latest":
            bad.append("%s: not on a GitHub-hosted runner" % name)
        if "permissions" in job:
            bad.append("%s: has its own permissions" % name)
        for st in job["steps"]:
            if "uses" in st and not PINNED.fullmatch(st["uses"]):
                bad.append("%s: %s is not an actions/* action at a full commit SHA" % (name, st["uses"]))
    if len(re.findall(r"^\s*-?\s*uses:", text, re.M)) != sum(
            1 for job in jobs.values() for st in job["steps"] if "uses" in st):
        bad.append("a 'uses' is outside the job steps")

    # The check job: no secret, no environment.
    if "environment" in check or "if" in check:
        bad.append("check: has an environment or a condition")
    if "secrets." in json.dumps(check) or "vars." in json.dumps(check):
        bad.append("check: reads a secret or a variable")
    steps = check["steps"]
    if not (steps[0].get("uses", "").startswith("actions/checkout@")
            and steps[0].get("with") == {"persist-credentials": False, "fetch-depth": 0}):
        bad.append("check: the first step is not a full checkout without credentials")
    runs = [st for st in steps if "run" in st]
    anc = [st for st in runs if "merge-base --is-ancestor" in st["run"] and "origin/main" in st["run"]]
    if not (len(anc) == 1 and runs[0] is anc[0] and anc[0].get("if") == "github.event_name == 'push'"
            and '"$GITHUB_SHA" origin/main' in anc[0]["run"] and "exit 1" in anc[0]["run"]):
        bad.append("check: the first command does not refuse a tag off origin/main")
    tag = [st for st in runs if 'registry_packages.py tag php-v "$GITHUB_REF_NAME" "$version"' in st["run"]]
    if not (len(tag) == 1 and tag[0].get("if") == "github.event_name == 'push'" and len(runs) > 1
            and runs[1] is tag[0] and "public const VERSION" in tag[0]["run"]
            and "smartwire-php/src/SmartWire.php" in tag[0]["run"]):
        bad.append("check: the second command does not compare the tag with SmartWire::VERSION")
    for st in steps:
        if "if" in st and st not in anc + tag:
            bad.append("check: a step has a condition")
    have = [" ".join(st["run"].split()) for st in runs]
    for run in ci_runs:
        if " ".join(run.split()) not in have:
            bad.append("check: the ci.yml command %r is missing" % run.strip())
    if check.get("defaults") != {"run": {"working-directory": "smartwire-drivers"}}:
        bad.append("check: the working directory is not smartwire-drivers")
    split = [st for st in runs if "git subtree split" in st["run"]]
    if len(split) != 1:
        bad.append("check: not exactly one split step")
    else:
        body = split[0]["run"]
        if not body.startswith("set -euo pipefail\n"):
            bad.append("check: the split step does not start with set -euo pipefail")
        if SPLIT not in body:
            bad.append("check: the split is not of the PHP folder at the tagged commit")
        if not re.search(r'git rev-parse "\$split\^\{tree\}"\)" != "\$\(git rev-parse ' + re.escape(TREE), body):
            bad.append("check: the split tree is not compared with the PHP folder")
        if 'registry_packages.py composer "$RUNNER_TEMP/dist/dist.tar"' not in body or \
                'git archive --format=tar -o "$RUNNER_TEMP/dist/dist.tar" "$split"' not in body:
            bad.append("check: no check of the dist archive")
        if "bash smartwire-drivers/smartwire-php/test/composer_smoke.sh" not in body:
            bad.append("check: no Composer install of the split")
        if 'git bundle create "$RUNNER_TEMP/mirror/php-mirror.bundle" refs/heads/php-mirror' not in body:
            bad.append("check: no bundle of the split history")
    ff = [st for st in steps if st.get("name") == "The mirror can take the split commit"]
    if not (len(ff) == 1 and len(steps) > 1 and steps[-2] is ff[0] and ff[0].get("env") == FF_ENV
            and ff[0].get("working-directory") == "."):
        bad.append("check: no fast-forward check of the public mirror before the upload")
    else:
        body = ff[0]["run"]
        for need, sentence in (
                ("set -euo pipefail\n", "the fast-forward step does not start with set -euo pipefail"),
                ('git ls-remote "$MIRROR_HTTPS" > "$RUNNER_TEMP/mirror-refs"', "the mirror refs are not read"),
                ('git fetch -q --no-tags "$MIRROR_HTTPS" refs/heads/main', "main of the mirror is not fetched"),
                ('if git merge-base --is-ancestor FETCH_HEAD "$split"; then', "main is not compared with the split"),
                ('if [ "$GITHUB_EVENT_NAME" = push ] && [ "$have" = "$split" ] && '
                 'git merge-base --is-ancestor "$split" FETCH_HEAD; then', "the rerun rule is not exact"),
                (FF_FAIL, "a mirror that is not an ancestor does not fail")):
            if need not in body:
                bad.append("check: " + sentence)
    upload = [st for st in steps if st.get("uses", "").startswith("actions/upload-artifact@")]
    if not (len(upload) == 1 and steps[-1] is upload[0]
            and upload[0].get("with") == {"name": "php-mirror", "path": "${{ runner.temp }}/mirror/",
                                          "if-no-files-found": "error"}):
        bad.append("check: the last step does not upload the mirror bundle")

    # The publish job: after the check job, on a tag only, in the protected
    # environment. Each secret goes to one step only.
    if publish.get("needs") != "check":
        bad.append("publish: does not need the check job")
    if publish.get("if") != "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/php-v')":
        bad.append("publish: can run without a tag push")
    env = publish.get("environment")
    if not (isinstance(env, dict) and env.get("name") == "packagist"):
        bad.append("publish: the environment is not packagist")
    psteps = publish["steps"]
    if len(psteps) != 3 or not psteps[0].get("uses", "").startswith("actions/download-artifact@") \
            or psteps[0].get("with") != {"name": "php-mirror", "path": "mirror"}:
        bad.append("publish: the steps are not download, push, Packagist")
        return bad
    push, packagist = psteps[1], psteps[2]
    if any(st.get("uses", "").startswith("actions/checkout@") for st in psteps):
        bad.append("publish: checks out the repository")
    for st, want, what in ((push, PUSH_ENV, "push"), (packagist, PACKAGIST_ENV, "Packagist")):
        if st.get("env") != want or st.get("shell") != "bash" or "if" in st:
            bad.append("publish: the %s step does not have exactly its settings" % what)
        if st.get("run", "").splitlines()[:1] != ["set -euo pipefail"]:
            bad.append("publish: the %s step does not start with set -euo pipefail" % what)
    if text.count("secrets.") != 2 or text.count("${{ vars.") != 1:
        bad.append("a secret or a variable is used outside its step")
    body = push.get("run", "")
    if [line.strip() for line in body.splitlines() if " push " in line and line.strip().startswith("git ")] != [PUSH]:
        bad.append("publish: the push step does not have exactly the one atomic push")
    for need, sentence in (
            ('[ -n "$PHP_MIRROR_DEPLOY_KEY" ] || fail', "an empty deploy key does not fail"),
            ("umask 077 && printf '%s\\n' \"$PHP_MIRROR_DEPLOY_KEY\" > \"$work/key\"", "the key file is not 0600"),
            ("trap 'rm -rf \"$work\"' EXIT", "the key file stays after the step"),
            ("-o StrictHostKeyChecking=yes", "ssh does not check the host key"),
            ("-o UserKnownHostsFile=$work/known_hosts -o GlobalKnownHostsFile=/dev/null", "ssh trusts other host keys"),
            ("-o IdentitiesOnly=yes", "ssh can use another key"),
            ('fail "The mirror has the tag $tag on $have, not on the split commit $split"',
             "a tag on another commit does not fail"),
            ('[ "$main" = "$split" ] || fail', "the step does not read the branch back"),
            ('[ "$holds" = yes ] || fail', "the step does not read back that main holds the split"),
            ('[ "$have" = "$split" ] || fail', "the step does not read the tag back"),
            ('  if [ "$holds" = yes ]; then\n    refs=()\n', "a rerun of an older release does not skip the push"),
            ('> "$work/key")\n# No child process (git, ssh) gets the key in its environment.\nunset PHP_MIRROR_DEPLOY_KEY\n',
             "the deploy key stays in the environment")):
        if need not in body:
            bad.append("publish: " + sentence)
    if re.search(r"StrictHostKeyChecking=(no|accept-new|off)", code):
        bad.append("ssh accepts an unknown host key")
    body = packagist.get("run", "")
    for need, sentence in (
            ('[ -n "$PACKAGIST_USERNAME" ] || fail', "an empty user name does not fail"),
            ('[ -n "$PACKAGIST_API_TOKEN" ] || fail', "an empty token does not fail"),
            ('-H "@$work/auth"', "the token is not sent from a file"),
            ('2??) ;;', "a status other than 2xx does not fail"),
            ('[ "$status" = success ] || fail', "an answer without status success does not fail"),
            ('> "$work/auth")\n# No child process (jq, curl) gets the token in its environment.\nunset PACKAGIST_API_TOKEN\n',
             "the token stays in the environment")):
        if need not in body:
            bad.append("publish: " + sentence)
    if "Re-run failed jobs" not in text:
        bad.append("the header does not say how to recover a failed publish")
    return bad


def test_the_real_workflow_keeps_every_rule():
    assert problems(WORKFLOW.read_text(), _ci_php_runs()) == []


def test_the_workflow_runs_every_php_test_of_ci():
    runs = _ci_php_runs()
    assert len(runs) >= 20 and any("library_resolution_test.php" in r for r in runs)


SHA = "3d3c42e5aac5ba805825da76410c181273ba90b1"
# (old text, new text, the rule that must fire). An empty new text removes the guard.
MUTATIONS = [
    ("@" + SHA + " # v7.0.1", "@v7", "full commit SHA"),
    ("actions/checkout@" + SHA, "someone/checkout@" + SHA, "not an actions/* action"),
    ("permissions:\n  contents: read\n", "permissions:\n  contents: write\n", "workflow permissions"),
    ('    tags: ["php-v*"]', '    tags: ["v*"]', "triggers"),
    ("  workflow_dispatch:\n", "  workflow_dispatch:\n  pull_request_target:\n", "triggers"),
    ("    runs-on: ubuntu-latest\n    defaults:", "    runs-on: ubuntu-latest\n    continue-on-error: true\n    defaults:",
     "continue-on-error"),
    ('          if ! git merge-base --is-ancestor "$GITHUB_SHA" origin/main; then',
     '          if ! git merge-base --is-ancestor "$GITHUB_SHA" origin/main || true; then', "'|| true'"),
    ('"$GITHUB_SHA" origin/main', '"$GITHUB_SHA" HEAD', "refuse a tag off origin/main"),
    ("with: {persist-credentials: false, fetch-depth: 0}", "with: {persist-credentials: false}", "full checkout"),
    ('"$GITHUB_REF_NAME" "$version"', '"$GITHUB_REF_NAME" "$GITHUB_REF_NAME"', "compare the tag"),
    ("      - run: php -d ffi.enable=1 smartwire-php/test/cancel_test.php\n", "", "cancel_test.php' is missing"),
    ("      - run: php smartwire-php/test/library_resolution_test.php\n", "", "library_resolution_test.php' is missing"),
    ("--prefix=smartwire-drivers/smartwire-php", "--prefix=smartwire-drivers", "split is not of the PHP folder"),
    ('--prefix=smartwire-drivers/smartwire-php "$GITHUB_SHA")', '--prefix=smartwire-drivers/smartwire-php HEAD)',
     "split is not of the PHP folder"),
    ('"$(git rev-parse "$split^{tree}")" != ', '"$(git rev-parse "$split")" != ', "split tree is not compared"),
    ('registry_packages.py composer "$RUNNER_TEMP', 'registry_packages.py tag "$RUNNER_TEMP', "dist archive"),
    ("          bash smartwire-drivers/smartwire-php/test/composer_smoke.sh", "          true", "no Composer install"),
    ("          set -euo pipefail\n          version=$(sed", "          version=$(sed", "split step does not start"),
    ("if-no-files-found: error", "if-no-files-found: warn", "does not upload the mirror bundle"),
    ("    needs: check\n", "", "does not need the check job"),
    ("    if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/php-v')",
     "    if: startsWith(github.ref, 'refs/heads/", "can run without a tag push"),
    ("      name: packagist\n", "      name: release\n", "environment is not packagist"),
    ("    runs-on: ubuntu-latest\n    environment:", "    runs-on: [self-hosted, smartwire-lab]\n    environment:",
     "not on a GitHub-hosted runner"),
    ("    runs-on: ubuntu-latest\n    environment:", "    runs-on: ubuntu-latest\n    permissions:\n      contents: write\n"
     "    environment:", "has its own permissions"),
    ("    steps:\n      - uses: actions/download-artifact@",
     "    steps:\n      - uses: actions/checkout@" + SHA + "\n      - uses: actions/download-artifact@", "steps are not"),
    ('push --atomic "$MIRROR_URL"', 'push --atomic --force "$MIRROR_URL"', "a push can force"),
    ('refs=("$split:refs/heads/main")', 'refs=("+$split:refs/heads/main")', "a push can force"),
    ('push --atomic "$MIRROR_URL"', 'push "$MIRROR_URL"', "one atomic push"),
    ("-o StrictHostKeyChecking=yes", "-o StrictHostKeyChecking=no", "ssh accepts an unknown host key"),
    ("-o StrictHostKeyChecking=yes", "-o StrictHostKeyChecking=accept-new", "ssh accepts an unknown host key"),
    (" -o GlobalKnownHostsFile=/dev/null", "", "ssh trusts other host keys"),
    ("-o IdentitiesOnly=yes ", "", "ssh can use another key"),
    ("          trap 'rm -rf \"$work\"' EXIT\n          (umask", "          (umask", "key file stays"),
    ("(umask 077 && printf '%s\\n' \"$PHP_MIRROR_DEPLOY_KEY\"", "(printf '%s\\n' \"$PHP_MIRROR_DEPLOY_KEY\"",
     "key file is not 0600"),
    ("AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl",
     "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJx", "push step does not have exactly"),
    ("MIRROR_URL: git@github.com:smart-associates/smartwire-php.git",
     "MIRROR_URL: git@github.com:smart-associates/smartwire.git", "push step does not have exactly"),
    ('[ -n "$PHP_MIRROR_DEPLOY_KEY" ] || fail', '[ -n "$PHP_MIRROR_DEPLOY_KEY" ] || echo', "empty deploy key"),
    ('            fail "The mirror has the tag $tag on $have, not on the split commit $split"',
     '            echo "The mirror has the tag $tag on $have, not on the split commit $split"', "another commit"),
    ('[ "$main" = "$split" ] || fail', '[ "$main" = "$split" ] || echo', "read the branch back"),
    ('          [ "$have" = "$split" ] || fail', '          [ "$have" = "$split" ] || echo', "read the tag back"),
    ("PACKAGIST_UPDATE_URL: https://packagist.org/api/update-package",
     "PACKAGIST_UPDATE_URL: https://packagist.org/api/create-package", "Packagist step does not have exactly"),
    ("PACKAGIST_USERNAME: ${{ vars.PACKAGIST_USERNAME }}", "PACKAGIST_USERNAME: someone",
     "Packagist step does not have exactly"),
    ("PACKAGIST_API_TOKEN: ${{ secrets.PACKAGIST_API_TOKEN }}", "PACKAGIST_API_TOKEN: ${{ secrets.OTHER }}",
     "Packagist step does not have exactly"),
    ('[ -n "$PACKAGIST_USERNAME" ] || fail', '[ -n "$PACKAGIST_USERNAME" ] || echo', "empty user name"),
    ('[ -n "$PACKAGIST_API_TOKEN" ] || fail', '[ -n "$PACKAGIST_API_TOKEN" ] || echo', "empty token"),
    ('-H "@$work/auth"', '-H "Authorization: Bearer $PACKAGIST_USERNAME:$PACKAGIST_API_TOKEN"', "not sent from a file"),
    ("            2??) ;;", "            *) ;;", "other than 2xx"),
    ('[ "$status" = success ] || fail', '[ -n "$status" ] || fail', "without status success"),
    ("      - name: Ask Packagist to read the mirror\n",
     "      - name: Ask Packagist to read the mirror\n        env: {X: \"${{ secrets.PHP_MIRROR_DEPLOY_KEY }}\"}\n",
     "used outside its step"),
    ("      - run: php --version", "      - run: echo ${{ secrets.PACKAGIST_API_TOKEN }}\n      - run: php --version",
     "check: reads a secret"),
    ("Re-run failed jobs", "Run it again", "how to recover"),
    ("      - name: The mirror can take the split commit\n", "      - name: Fast-forward\n", "no fast-forward check"),
    ("          MIRROR_HTTPS: https://github.com/smart-associates/smartwire-php\n",
     "          MIRROR_HTTPS: https://github.com/smart-associates/smartwire\n", "no fast-forward check"),
    ('if git merge-base --is-ancestor FETCH_HEAD "$split"; then', 'if true; then', "main is not compared"),
    ('[ "$have" = "$split" ] && git merge-base', '[ -n "$have" ] && git merge-base', "rerun rule is not exact"),
    ('[ "$GITHUB_EVENT_NAME" = push ] && [ "$have"', '[ -n "$GITHUB_EVENT_NAME" ] && [ "$have"', "rerun rule"),
    ("          fail \"The branch main of the mirror ($main) is not an ancestor",
     "          echo \"The branch main of the mirror ($main) is not an ancestor", "not an ancestor does not fail"),
    ('[ "$holds" = yes ] || fail', '[ -n "$holds" ] || fail', "main holds the split"),
    ("            if [ \"$holds\" = yes ]; then\n              refs=()\n",
     "            if [ \"$holds\" = maybe ]; then\n              refs=()\n", "does not skip the push"),
    ("          unset PHP_MIRROR_DEPLOY_KEY\n", "", "deploy key stays in the environment"),
    ("          unset PACKAGIST_API_TOKEN\n", "", "token stays in the environment"),
]


@pytest.mark.parametrize("old, new, expect", MUTATIONS, ids=[m[2] + ":" + str(i) for i, m in enumerate(MUTATIONS)])
def test_a_broken_workflow_rule_is_named(old, new, expect):
    text = WORKFLOW.read_text()
    assert old in text, "the mutation does not apply any more"
    bad = problems(text.replace(old, new), _ci_php_runs())
    assert any(expect in line for line in bad), bad


# ---- part 2: the push step, against a local mirror behind a fake ssh -------------

DEPLOY_KEY = "-----BEGIN OPENSSH PRIVATE KEY-----\nfake-deploy-key-" + "d" * 24 + "\n-----END OPENSSH PRIVATE KEY-----"
# The fake ssh: it checks the options and the key file, records them, and
# runs the git command of the remote side in a local folder (FAKE_GITHUB).
FAKE_SSH = r'''#!/usr/bin/env python3
import json, os, stat, subprocess, sys
args = sys.argv[1:]
log = os.environ["FAKE_SSH_LOG"]
opts = [args[i + 1] for i, a in enumerate(args) if a == "-o"]
key = args[args.index("-i") + 1]
mode = stat.S_IMODE(os.stat(key).st_mode)
known = [o.split("=", 1)[1] for o in opts if o.startswith("UserKnownHostsFile=")][0]
with open(log, "a") as f:
    f.write(json.dumps({"opts": opts, "key_mode": mode, "key": open(key).read(), "key_path": key,
                        "known_hosts": open(known).read(), "host": args[-2],
                        "key_in_env": "PHP_MIRROR_DEPLOY_KEY" in os.environ}) + "\n")
os.chdir(os.environ["FAKE_GITHUB"])
sys.exit(subprocess.call(["sh", "-c", args[-1]]))
'''


def _git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd)] + list(args), check=True, stdout=subprocess.PIPE,
                          universal_newlines=True, env=_git_env()).stdout.strip()


def _git_env():
    env = dict(os.environ)
    env.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.org", "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@example.org", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"})
    return env


def _commit(repo, name):
    (repo / name).write_text(name)
    _git(repo, "add", name)
    _git(repo, "commit", "-q", "-m", name)
    return _git(repo, "rev-parse", "HEAD")


@pytest.fixture
def split(tmp_path):
    """A small split history: two commits on the branch php-mirror."""
    repo = tmp_path / "split"
    repo.mkdir()
    _git(repo, "init", "-q", "-b", "php-mirror")
    first = _commit(repo, "composer.json")
    second = _commit(repo, "README.md")
    return repo, first, second


def _mirror(tmp_path, hook=None):
    """The fake GitHub: an empty bare repository at the path of the mirror.
    hook: shell commands for its post-receive hook (they run after each push)."""
    root = tmp_path / "github"
    bare = root / "smart-associates/smartwire-php.git"
    bare.parent.mkdir(parents=True)
    _git(tmp_path, "init", "-q", "--bare", str(bare))
    if hook:
        path = bare / "hooks/post-receive"
        path.write_text("#!/bin/sh\n" + hook + "\n")
        path.chmod(0o755)
    return root, bare


def _push(tmp_path, split_repo, commit, ref="php-v0.2.12", key=DEPLOY_KEY, split_file=None):
    """Run the real push step of packagist-publish.yml. Returns the run and
    the records of the fake ssh."""
    doc = yaml.safe_load(WORKFLOW.read_text())
    step = doc["jobs"]["publish"]["steps"][1]
    work = tmp_path / "work"
    shutil.rmtree(work, ignore_errors=True)
    (work / "mirror").mkdir(parents=True)
    _git(split_repo, "update-ref", "refs/heads/php-mirror", commit)
    _git(split_repo, "bundle", "create", "-q", str(work / "mirror/php-mirror.bundle"), "refs/heads/php-mirror")
    (work / "mirror/split-commit").write_text((split_file or commit) + "\n")
    tools = tmp_path / "bin"
    tools.mkdir(exist_ok=True)
    (tools / "ssh").write_text(FAKE_SSH)
    (tools / "ssh").chmod(0o755)
    temp = tmp_path / "tmp"
    temp.mkdir(exist_ok=True)
    log = tmp_path / "ssh.log"
    env = _git_env()
    env.update({"PATH": "%s:%s" % (tools, os.environ["PATH"]), "HOME": str(tmp_path), "TMPDIR": str(temp),
                "GITHUB_REF_NAME": ref, "FAKE_SSH_LOG": str(log), "FAKE_GITHUB": str(tmp_path / "github")})
    env.update({k: v for k, v in step["env"].items() if k != "PHP_MIRROR_DEPLOY_KEY"})
    env["PHP_MIRROR_DEPLOY_KEY"] = key
    run = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]], cwd=str(work), env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=120)
    records = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
    left = list(temp.iterdir())
    return run, records, left


def _refs(bare):
    out = subprocess.run(["git", "-C", str(bare), "for-each-ref", "--format=%(refname) %(objectname)"],
                         check=True, stdout=subprocess.PIPE, universal_newlines=True).stdout
    return dict(line.split() for line in out.splitlines())


def test_the_push_fills_an_empty_mirror_and_a_second_run_changes_nothing(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    run, records, left = _push(tmp_path, repo, second)
    assert run.returncode == 0, run.stdout + run.stderr
    assert _refs(bare) == {"refs/heads/main": second, "refs/tags/v0.2.12": second}
    assert "The mirror has v0.2.12 on %s, and main (%s) holds it" % (second, second) in run.stdout
    # ssh got the deploy key in a 0600 file, and only the published host keys.
    assert records and all(r["host"] == "git@github.com" for r in records)
    for r in records:
        assert r["key"] == DEPLOY_KEY + "\n" and r["key_mode"] == 0o600
        assert r["known_hosts"] == GITHUB_HOST_KEYS
        assert {"StrictHostKeyChecking=yes", "IdentitiesOnly=yes", "GlobalKnownHostsFile=/dev/null",
                "BatchMode=yes"} <= set(r["opts"])
        assert not os.path.exists(r["key_path"]), "the key file stays on the runner"
        assert r["key_in_env"] is False, "ssh got the deploy key in its environment"
    assert left == [], "the step leaves files in TMPDIR"
    assert DEPLOY_KEY not in run.stdout + run.stderr
    # The second run of the same tag: success, and nothing changes.
    run, records, left = _push(tmp_path, repo, second)
    assert run.returncode == 0, run.stdout + run.stderr
    assert "The mirror has the tag v0.2.12 on %s already" % second in run.stdout
    assert _refs(bare) == {"refs/heads/main": second, "refs/tags/v0.2.12": second}


def test_the_next_release_is_a_fast_forward(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    assert _push(tmp_path, repo, first, ref="php-v0.2.11")[0].returncode == 0
    run, _, _ = _push(tmp_path, repo, second, ref="php-v0.2.12")
    assert run.returncode == 0, run.stdout + run.stderr
    assert _refs(bare) == {"refs/heads/main": second, "refs/tags/v0.2.11": first, "refs/tags/v0.2.12": second}


def test_a_push_that_is_not_a_fast_forward_fails_and_changes_nothing(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    # The mirror main has a commit that the split history does not have.
    other = tmp_path / "other"
    other.mkdir()
    _git(other, "init", "-q", "-b", "main")
    foreign = _commit(other, "foreign.txt")
    _git(other, "push", "-q", str(bare), "main")
    run, _, _ = _push(tmp_path, repo, second)
    assert run.returncode != 0
    # --atomic: the tag did not land either.
    assert _refs(bare) == {"refs/heads/main": foreign}


def test_an_older_tag_after_a_newer_one_fails(tmp_path, split):
    """A rerun of an old tag would move main back: never."""
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    assert _push(tmp_path, repo, second, ref="php-v0.2.12")[0].returncode == 0
    run, _, _ = _push(tmp_path, repo, first, ref="php-v0.2.11")
    assert run.returncode != 0
    assert _refs(bare) == {"refs/heads/main": second, "refs/tags/v0.2.12": second}


def test_a_tag_on_another_commit_fails_before_any_push(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    _git(repo, "push", "-q", str(bare), "%s:refs/tags/v0.2.12" % first)
    run, _, _ = _push(tmp_path, repo, second)
    assert run.returncode != 0
    assert "::error::The mirror has the tag v0.2.12 on %s, not on the split commit %s" % (first, second) in run.stdout
    assert _refs(bare) == {"refs/tags/v0.2.12": first}, "the step pushed main before it failed"


def test_a_rerun_of_an_older_release_pushes_nothing(tmp_path, split):
    """The tag is on the split commit and main holds it: success, no push."""
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    assert _push(tmp_path, repo, first, ref="php-v0.2.11")[0].returncode == 0
    assert _push(tmp_path, repo, second, ref="php-v0.2.12")[0].returncode == 0
    run, _, _ = _push(tmp_path, repo, first, ref="php-v0.2.11")
    assert run.returncode == 0, run.stdout + run.stderr
    assert "The branch main of the mirror (%s) holds %s: nothing to push" % (second, first) in run.stdout
    assert "The mirror has v0.2.11 on %s, and main (%s) holds it" % (first, second) in run.stdout
    assert _refs(bare) == {"refs/heads/main": second, "refs/tags/v0.2.11": first, "refs/tags/v0.2.12": second}


def test_a_tag_on_the_split_with_main_behind_pushes_main_only(tmp_path, split):
    """The tag is on the split commit, but main does not hold it: push main."""
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    _git(repo, "push", "-q", str(bare), "%s:refs/heads/main" % first, "%s:refs/tags/v0.2.12" % second)
    run, _, _ = _push(tmp_path, repo, second)
    assert run.returncode == 0, run.stdout + run.stderr
    assert "The mirror has the tag v0.2.12 on %s already" % second in run.stdout
    assert _refs(bare) == {"refs/heads/main": second, "refs/tags/v0.2.12": second}


@pytest.mark.parametrize("hook, expect", [
    # The mirror moves main back after the push.
    ("git update-ref refs/heads/main $(git rev-parse refs/heads/main~1)", "The branch main of the mirror is "),
    # The mirror drops the tag after the push.
    ("git update-ref -d refs/tags/v0.2.12", "The tag v0.2.12 of the mirror is on nothing"),
])
def test_the_read_back_finds_a_push_that_did_not_land(tmp_path, split, hook, expect):
    repo, first, second = split
    root, bare = _mirror(tmp_path, hook=hook)
    run, _, left = _push(tmp_path, repo, second)
    assert run.returncode != 0
    assert "::error::" + expect in run.stdout, run.stdout + run.stderr
    assert left == []


def test_the_read_back_finds_a_main_that_lost_the_split_after_a_rerun(tmp_path, split):
    """A rerun pushes nothing, then main must still hold the split commit.
    No push means no hook, so the fake ssh moves main: on its third call
    (the ls-remote of the read-back) main goes to a foreign commit."""
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    assert _push(tmp_path, repo, first, ref="php-v0.2.11")[0].returncode == 0
    assert _push(tmp_path, repo, second, ref="php-v0.2.12")[0].returncode == 0
    other = tmp_path / "other"
    other.mkdir()
    _git(other, "init", "-q", "-b", "main")
    foreign = _commit(other, "foreign.txt")
    # The first read sees main = second. Before the read-back, main moves to
    # a commit that does not hold the split commit.
    counter = tmp_path / "reads"
    (tmp_path / "github" / "move.sh").write_text(
        "n=$(cat %s 2>/dev/null || echo 0); n=$((n+1)); echo $n > %s\n"
        "if [ $n -eq 3 ]; then git -C %s fetch -q %s main && git -C %s update-ref refs/heads/main %s; fi\n"
        % (counter, counter, bare, other, bare, foreign))
    run, _, _ = _push_with_move(tmp_path, repo, first, ref="php-v0.2.11")
    assert run.returncode != 0
    assert "::error::The branch main of the mirror (%s) does not hold %s" % (foreign, first) in run.stdout, \
        run.stdout + run.stderr


def _push_with_move(tmp_path, repo, commit, ref):
    """_push, with a fake ssh that runs github/move.sh before each command."""
    global FAKE_SSH
    saved = FAKE_SSH
    FAKE_SSH = saved.replace('os.chdir(os.environ["FAKE_GITHUB"])',
                             'subprocess.call(["sh", os.path.join(os.environ["FAKE_GITHUB"], "move.sh")])\n'
                             'os.chdir(os.environ["FAKE_GITHUB"])')
    try:
        return _push(tmp_path, repo, commit, ref=ref)
    finally:
        FAKE_SSH = saved


@pytest.mark.parametrize("change, expect", [
    ({"key": ""}, "The secret PHP_MIRROR_DEPLOY_KEY of the environment packagist is empty"),
    ({"ref": "php-v0.2"}, "The tag php-v0.2 is not php-vX.Y.Z"),
    ({"ref": "php-v0.2.12-rc1"}, "is not php-vX.Y.Z"),
    ({"ref": "ruby-v0.2.12"}, "is not php-vX.Y.Z"),
    ({"split_file": "nonsense"}, "mirror/split-commit holds no commit ID"),
    ({"split_file": "0" * 40}, "The bundle does not hold the split commit"),
])
def test_the_push_fails_closed(tmp_path, split, change, expect):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    run, records, left = _push(tmp_path, repo, second, **change)
    assert run.returncode != 0
    assert "::error::" in run.stdout and expect in run.stdout, run.stdout + run.stderr
    assert records == [], "ssh ran after a failed input check"
    assert _refs(bare) == {}
    assert left == []


def test_a_failed_ssh_fails_the_step(tmp_path, split):
    """The mirror is not reachable: the tag read fails, so the step fails."""
    repo, first, second = split
    run, records, left = _push(tmp_path, repo, second)  # no fake GitHub folder
    assert run.returncode != 0
    assert "holds it" not in run.stdout
    assert left == []


def _check_ff(tmp_path, repo, commit, mirror, event="push", ref="php-v0.2.12"):
    """Run the real fast-forward step of the check job. repo holds the split
    commit (as the checkout does); mirror is the path of the public mirror."""
    doc = yaml.safe_load(WORKFLOW.read_text())
    [step] = [st for st in doc["jobs"]["check"]["steps"] if st.get("name") == "The mirror can take the split commit"]
    runner = tmp_path / "runner"
    shutil.rmtree(runner, ignore_errors=True)
    (runner / "mirror").mkdir(parents=True)
    (runner / "mirror/split-commit").write_text(commit + "\n")
    env = _git_env()
    env.update({"HOME": str(tmp_path), "RUNNER_TEMP": str(runner), "GITHUB_REF_NAME": ref,
                "GITHUB_EVENT_NAME": event, "MIRROR_HTTPS": str(mirror)})
    return subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]], cwd=str(repo),
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
                          timeout=120)


def test_the_check_job_passes_an_empty_mirror(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    run = _check_ff(tmp_path, repo, second, bare)
    assert run.returncode == 0, run.stdout + run.stderr
    assert "The mirror has no branch main" in run.stdout


def test_the_check_job_passes_a_fast_forward(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    _git(repo, "push", "-q", str(bare), "%s:refs/heads/main" % first)
    run = _check_ff(tmp_path, repo, second, bare, event="workflow_dispatch")
    assert run.returncode == 0, run.stdout + run.stderr
    assert "is an ancestor of the split commit" in run.stdout


def test_the_check_job_refuses_a_diverged_mirror(tmp_path, split):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    other = tmp_path / "other"
    other.mkdir()
    _git(other, "init", "-q", "-b", "main")
    foreign = _commit(other, "foreign.txt")
    _git(other, "push", "-q", str(bare), "main")
    run = _check_ff(tmp_path, repo, second, bare)
    assert run.returncode != 0
    assert "::error::The branch main of the mirror (%s) is not an ancestor of the split commit %s" % (foreign, second) \
        in run.stdout, run.stdout + run.stderr


@pytest.mark.parametrize("event, tag_on, ok", [
    ("push", "first", True),               # a rerun of the older release
    ("push", None, False),                 # an older release that was never published
    ("push", "second", False),             # the tag is on another commit
    ("workflow_dispatch", "first", False),  # a manual run on an older commit
])
def test_the_check_job_and_an_older_release(tmp_path, split, event, tag_on, ok):
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    _git(repo, "push", "-q", str(bare), "%s:refs/heads/main" % second)
    if tag_on:
        _git(repo, "push", "-q", str(bare), "%s:refs/tags/v0.2.11" % {"first": first, "second": second}[tag_on])
    run = _check_ff(tmp_path, repo, first, bare, event=event, ref="php-v0.2.11")
    assert (run.returncode == 0) is ok, run.stdout + run.stderr
    if ok:
        assert "the publish job pushes nothing" in run.stdout
    else:
        assert "::error::The branch main of the mirror (%s) is not an ancestor" % second in run.stdout


def test_the_check_job_refuses_a_tag_on_the_split_with_a_diverged_main(tmp_path, split):
    """The tag is on the split commit, but main does not hold it: the
    rerun rule does not apply, and the push of main cannot work."""
    repo, first, second = split
    root, bare = _mirror(tmp_path)
    other = tmp_path / "other"
    other.mkdir()
    _git(other, "init", "-q", "-b", "main")
    foreign = _commit(other, "foreign.txt")
    _git(other, "push", "-q", str(bare), "main")
    _git(repo, "push", "-q", str(bare), "%s:refs/tags/v0.2.12" % second)
    run = _check_ff(tmp_path, repo, second, bare)
    assert run.returncode != 0
    assert "::error::The branch main of the mirror (%s) is not an ancestor" % foreign in run.stdout, \
        run.stdout + run.stderr


def test_the_check_job_fails_when_the_mirror_cannot_be_read(tmp_path, split):
    repo, first, second = split
    run = _check_ff(tmp_path, repo, second, tmp_path / "no-such-mirror.git")
    assert run.returncode != 0
    assert "The mirror has no branch main" not in run.stdout


# ---- part 3: the Packagist step, against a local server ----------------------------

TOKEN = "packagist-safe-token-" + "t" * 20


class _Server(http.server.ThreadingHTTPServer):
    def __init__(self, answer):
        self.answer, self.seen = answer, []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                size = int(self.headers.get("Content-Length") or 0)
                self.server.seen.append((self.path, dict(self.headers), self.rfile.read(size).decode()))
                code, body = self.server.answer
                self.send_response(code)
                self.send_header("Content-Length", str(len(body.encode())))
                self.end_headers()
                self.wfile.write(body.encode())

            def log_message(self, *args):
                pass

        super().__init__(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.serve_forever, daemon=True).start()


GOOD = (202, json.dumps({"status": "success", "jobs": ["job-1"]}))


def _packagist(tmp_path, answer=GOOD, user="smartuser", token=TOKEN, down=False):
    doc = yaml.safe_load(WORKFLOW.read_text())
    step = doc["jobs"]["publish"]["steps"][2]
    server = _Server(answer)
    base = "http://127.0.0.1:%d" % server.server_address[1]
    if down:
        server.shutdown()
        server.server_close()
    temp = tmp_path / "tmp"
    temp.mkdir()
    # A curl in front of the real one: it records whether it got the token
    # in its environment.
    tools = tmp_path / "bin"
    tools.mkdir()
    (tools / "curl").write_text("#!/bin/sh\n[ -z \"${PACKAGIST_API_TOKEN+x}\" ] || echo token > %s\nexec %s \"$@\"\n"
                                % (tmp_path / "curl-env", shutil.which("curl")))
    (tools / "curl").chmod(0o755)
    env = {"PATH": "%s:%s" % (tools, os.environ["PATH"]), "HOME": str(tmp_path), "TMPDIR": str(temp),
           "NO_PROXY": "127.0.0.1",
           "PACKAGIST_USERNAME": user, "PACKAGIST_API_TOKEN": token,
           "PACKAGIST_UPDATE_URL": base + "/api/update-package",
           "MIRROR_REPOSITORY": step["env"]["MIRROR_REPOSITORY"]}
    try:
        run = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]], cwd=str(tmp_path),
                             env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
                             timeout=90)
    finally:
        if not down:
            server.shutdown()
            server.server_close()
    return run, server.seen, list(temp.iterdir())


@pytest.mark.parametrize("answer", [GOOD, (200, json.dumps({"status": "success"}))])
def test_packagist_gets_the_documented_request(tmp_path, answer):
    run, seen, left = _packagist(tmp_path, answer=answer)
    assert run.returncode == 0, run.stdout + run.stderr
    [(path, head, body)] = seen
    assert path == "/api/update-package"
    assert head["Authorization"] == "Bearer smartuser:" + TOKEN
    assert head["Content-Type"] == "application/json"
    assert json.loads(body) == {"repository": "https://github.com/smart-associates/smartwire-php"}
    assert "packagist.org answered HTTP %d" % answer[0] in run.stdout
    assert TOKEN not in run.stdout + run.stderr
    assert left == [], "the header file with the token stays on the runner"
    assert not (tmp_path / "curl-env").exists(), "curl got the token in its environment"


@pytest.mark.parametrize("change, expect", [
    ({"answer": (403, '{"status":"error","message":"Invalid credentials"}')},
     'answered HTTP 403: {"status":"error","message":"Invalid credentials"}'),
    ({"answer": (404, '{"status":"error","message":"Could not find a package that matches this request"}')},
     "answered HTTP 404"),
    ({"answer": (500, "")}, "answered HTTP 500"),
    ({"answer": (301, "")}, "answered HTTP 301"),
    ({"answer": (200, '{"status":"error"}')}, "answered HTTP 200 without status success"),
    ({"answer": (202, "<html>")}, "answered HTTP 202 without status success"),
    ({"answer": (200, "")}, "without status success"),
    ({"answer": (200, '"success"')}, "without status success"),
    ({"answer": (200, '[{"status": "success"}]')}, "without status success"),
    ({"user": ""}, "The variable PACKAGIST_USERNAME of the environment packagist is empty"),
    ({"token": ""}, "The secret PACKAGIST_API_TOKEN of the environment packagist is empty"),
    ({"down": True}, "No answer from packagist.org"),
])
def test_the_packagist_step_fails_closed(tmp_path, change, expect):
    run, seen, left = _packagist(tmp_path, **change)
    assert run.returncode != 0
    assert "::error::" in run.stdout and expect in run.stdout, run.stdout + run.stderr
    assert TOKEN not in run.stdout + run.stderr
    if "user" in change or "token" in change:
        assert seen == [], "a request went out before the input checks"
    assert left == []


# ---- part 4: the dist archive ------------------------------------------------------

COMPOSER = json.loads((PHP / "composer.json").read_text(encoding="utf-8"))
README = (PHP / "README.md").read_text(encoding="utf-8")


def _archive(path, files=None, manifest=None, readme=None):
    files = dict(files if files is not None else {
        "composer.json": json.dumps(manifest if manifest is not None else COMPOSER),
        "README.md": readme if readme is not None else README,
        "LICENSE": "MIT", "src/SmartWire.php": "<?php"})
    with tarfile.open(str(path), "w") as tar:
        for name, text in files.items():
            data = text.encode("utf-8")
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return path


def test_the_good_archive_passes(tmp_path):
    assert rp.check_composer(_archive(tmp_path / "a.tar"), ["src/SmartWire.php"]) == []


def _without(key):
    doc = dict(COMPOSER)
    del doc[key]
    return doc


@pytest.mark.parametrize("change, expect", [
    ({"files": {"composer.json": json.dumps(COMPOSER), "README.md": README, "LICENSE": "MIT",
                "src/SmartWire.php": "<?php", "test/live_e2e.php": "<?php"}}, "test/live_e2e.php must not be in"),
    ({"files": {"composer.json": json.dumps(COMPOSER), "README.md": README, "src/SmartWire.php": "<?php"}},
     "LICENSE is not in the package"),
    ({"files": {"composer.json": "{", "README.md": README, "LICENSE": "MIT", "src/SmartWire.php": "<?php"}},
     "not valid JSON"),
    ({"manifest": dict(COMPOSER, version="0.2.12")}, "has a version field"),
    ({"manifest": dict(COMPOSER, name="smart-associates/smartwire-php")}, "the name is not"),
    ({"manifest": dict(COMPOSER, autoload={"psr-4": {"SmartAssociates\\SmartWire\\": "src/"}})}, "autoload is not"),
    ({"manifest": dict(COMPOSER, require=dict(COMPOSER["require"], **{"monolog/monolog": "^3"}))}, "require is not"),
    ({"manifest": dict(COMPOSER, keywords=["netezza"])}, "the keywords lack"),
    ({"manifest": dict(COMPOSER, license="Apache-2.0")}, "the licence is not MIT"),
    ({"manifest": _without("support")}, "support.issues"),
    ({"manifest": _without("homepage")}, "the homepage is not"),
    ({"manifest": dict(COMPOSER, description="A driver.")}, "Tested on NPS 7.2 and NPS 11.2"),
    ({"manifest": dict(COMPOSER, scripts={"post-install-cmd": "x"})}, "has scripts"),
    ({"readme": README.replace(rp.NOTICE, "")}, "lacks the trademark notice"),
    ({"readme": README + "\nSee [the C library](../smartwire-c/INSTALL.md).\n"}, "has a relative link"),
])
def test_a_bad_archive_is_refused(tmp_path, change, expect):
    bad = rp.check_composer(_archive(tmp_path / "a.tar", **change), ["src/SmartWire.php"])
    assert any(expect in line for line in bad), bad


def test_an_archive_without_smartwire_php_is_refused(tmp_path):
    bad = rp.check_composer(_archive(tmp_path / "a.tar"), ["src/Other.php"])
    assert "composer: src/SmartWire.php is not a tracked file" in bad


def test_the_real_archive_of_the_php_folder_passes(tmp_path, monkeypatch):
    """git archive of the committed PHP folder: the same tree as the split
    commit, with the export-ignore rules of its .gitattributes."""
    tar = tmp_path / "dist.tar"
    subprocess.run(["git", "-C", str(ROOT), "archive", "--format=tar", "-o", str(tar),
                    "HEAD:smartwire-drivers/smartwire-php"], check=True)
    monkeypatch.chdir(PHP)
    assert rp.main(["composer", str(tar)]) == 0
    with tarfile.open(str(tar)) as t:
        names = sorted(m.name for m in t.getmembers() if not m.isdir())
    assert names == ["LICENSE", "README.md", "composer.json", "src/SmartWire.php"]


def test_the_php_package_files():
    assert (PHP / "LICENSE").read_text() == (ROOT / "smartwire-drivers/smartwire-ruby/LICENSE").read_text()
    assert "version" not in COMPOSER
    assert "composer require smart-associates/smartwire" in README
    assert "The package is not on Packagist" not in README
    # The README names the library paths that SmartWire::libraryPath() reads.
    src = (PHP / "src/SmartWire.php").read_text(encoding="utf-8")
    for path in ("/usr/local/lib/libsmartwire.so", "/usr/local/lib/libsmartwire.dylib"):
        assert "'%s'" % path in src and path in README
    assert "SMARTWIRE_LIB" in README and "ATTR_LIB_PATH" in README
    smoke = PHP / "test/composer_smoke.sh"
    assert smoke.read_text().startswith("#!/usr/bin/env bash\n")
