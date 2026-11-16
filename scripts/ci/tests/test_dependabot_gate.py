"""smart-associates-infra#148: the Dependabot merge gate merges only what CI tested.

The classifier tests match Ringerrr/nz_controller tests/test_dependabot_gate.py.
The workflow tests run the gate's real shell step against a fake `gh`, so each
refusal test also proves that `gh pr merge` never ran.
"""
import importlib.util
import json
import os
import pathlib
import stat
import subprocess
import sys

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / ".github/workflows/dependabot-auto-merge.yml"
POLICY = ROOT / ".github/dependabot-gate-paths.txt"
CI_NAME = "ci"
CI_FILE = ROOT / ".github/workflows/ci.yml"
COVERED = "smartwire-drivers/smartwire-jdbc/pom.xml"        # a path on the list
UNCOVERED = "smartwire-drivers/smartwire-php/composer.json"    # a path CI does not test
DOCKERFILE = "smartwire-drivers/smartwire-airbyte/Dockerfile"  # tested by the CVE sweep (#130)

_spec = importlib.util.spec_from_file_location("dependabot_gate", ROOT / "scripts/ci/dependabot_gate.py")
gate = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gate)

SIGNED = "\n\nSigned-off-by: dependabot[bot] <support@github.com>\n"
PATCH_MSG = "build(deps): bump x\n\nBumps [x](https://x) from 5.9.5 to 5.9.8.\n" + SIGNED
MAJOR_MSG = "build(deps): bump x\n\nBumps [x](https://x) from 2.3.3 to 3.1.3.\n" + SIGNED


# -- classifier ---------------------------------------------------------------

def test_classify():
    assert gate.classify("5.9.5", "5.9.8") == "patch"
    assert gate.classify("1.13.2", "1.20.0") == "minor"
    assert gate.classify("2.3.3", "3.1.3") == "major"
    assert gate.classify("0.109.0", "0.157.0") == "major"   # 0.x minor breaks
    assert gate.classify("0.1.9", "0.1.10") == "minor"
    assert gate.classify("0.0.6", "0.0.32") == "major"      # 0.0.x
    assert gate.classify("2.0", "1.9") == "major"           # downgrade
    assert gate.classify("abc123", "def456") is None


def test_patch_merges_and_major_is_manual():
    assert gate.decide(PATCH_MSG) == "merge"
    assert gate.decide(MAJOR_MSG).startswith("manual: major")


def test_group_with_one_breaking_zero_x_is_manual():
    msg = ("build(deps): bump the pip-minor-patch group\n\n| Package | From | To |\n| --- | --- | --- |\n"
           "| [fastapi](https://x) | `0.109.0` | `0.157.0` |\n| [slowapi](https://x) | `0.1.9` | `0.1.10` |\n"
           + SIGNED)
    assert gate.decide(msg).startswith("manual: major bump 0.109.0")


def test_digest_only_and_non_dependabot_are_manual():
    assert gate.decide("bump x\n\nBumps x from `8e56ca1` to `1a2b3c4`.\n" + SIGNED).startswith("manual")
    assert gate.decide("bump x from 1.0.0 to 1.0.1").startswith("manual: not a Dependabot")


def test_group_count_must_match_the_updates_listed():
    head = "build(deps): bump the npm-minor-patch group across 1 directory with %d updates\n\n"
    body = ("Updates `a` from 1.2.0 to 1.3.0\n- [Commits](x)\n\n"
            "Updates `b` from 2.0.1 to 2.0.2\n- [Commits](x)\n" + SIGNED)
    assert gate.decide(head % 2 + body) == "merge"
    assert gate.decide(head % 3 + body) == "manual: the group names 3 updates but the message lists 2"


# -- scope: the list of files CI tests ---------------------------------------

def _patterns():
    return gate.load_patterns(POLICY.read_text())


def test_policy_file_lists_paths_that_exist():
    """A pattern that matches no file in the repo is a typo, and the gate
    would hold every PR for that manifest without saying why."""
    pats = _patterns()
    assert pats, "the policy file lists no path"
    tracked = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True,
                             check=True).stdout.split()
    for p in pats:
        assert any(gate.fnmatch.fnmatchcase(f, p) for f in tracked), "%s matches no tracked file" % p


def test_each_listed_path_keeps_its_ci_command():
    """An entry is true only while CI runs the command that tests the path.
    If someone removes or renames that command, this test fails."""
    files = _workflow_files()
    for glob, commands, workflow in gate.load_policy3(POLICY.read_text()):
        assert workflow in files, "%s: no workflow is named %r" % (glob, workflow)
        text = files[workflow].read_text()
        cmds = [c.strip() for c in commands.split(";") if c.strip()]
        assert cmds, "%s names no CI command" % glob
        for c in cmds:
            assert c in text, "%s: %s is no longer in %s" % (glob, c, files[workflow].name)


def _workflow_files():
    """{workflow name: file} for every workflow in the repo."""
    out = {}
    for f in sorted((ROOT / ".github/workflows").glob("*.yml")):
        out[yaml.safe_load(f.read_text())["name"]] = f
    return out


def _policy_workflows():
    return sorted({w for _, _, w in gate.load_policy3(POLICY.read_text())})


def test_another_workflow_that_tests_a_path_runs_on_pull_requests_for_it():
    """#130: a workflow named on the list must run on the Dependabot PR, or
    the gate waits for a run that never comes."""
    files = _workflow_files()
    for glob, _, workflow in gate.load_policy3(POLICY.read_text()):
        if workflow == CI_NAME:
            continue
        doc = yaml.safe_load(files[workflow].read_text())
        pr = (doc.get("on") or doc.get(True))["pull_request"]
        paths = (pr or {}).get("paths")
        assert paths is None or any(gate.fnmatch.fnmatchcase(glob, p.replace("**", "*")) for p in paths), \
            "%s does not run on a pull request that changes %s" % (workflow, glob)


def test_the_dockerfile_needs_the_cve_sweep():
    pol = gate.load_policy3(POLICY.read_text())
    assert gate.extra_workflows(pol, [DOCKERFILE]) == ["CVE sweep"]
    assert gate.extra_workflows(pol, [COVERED]) == []
    assert gate.extra_workflows(pol, [COVERED, DOCKERFILE, DOCKERFILE]) == ["CVE sweep"]
    assert gate.scope(_patterns(), [DOCKERFILE], ["dependabot[bot]"]) == "merge"


def test_load_policy3_defaults_the_workflow_to_ci():
    assert gate.load_policy3("a | x\nb | y | W\nc | z |\n") == [("a", "x", "ci"), ("b", "y", "W"), ("c", "z", "ci")]
    assert gate.load_policy("b | y | W") == [("b", "y")]


def test_cli_workflows(tmp_path):
    f = tmp_path / "files.json"
    f.write_text(json.dumps([DOCKERFILE]))
    r = subprocess.run([sys.executable, str(ROOT / "scripts/ci/dependabot_gate.py"), "workflows", str(POLICY), str(f)],
                       capture_output=True, text=True, check=True)
    assert r.stdout == "CVE sweep\n"
    f.write_text(json.dumps([COVERED]))
    r = subprocess.run([sys.executable, str(ROOT / "scripts/ci/dependabot_gate.py"), "workflows", str(POLICY), str(f)],
                       capture_output=True, text=True, check=True)
    assert r.stdout == "\n"


def test_the_gate_listens_to_the_ci_workflow_by_its_real_name():
    """A renamed CI workflow would leave the gate waiting for a name that
    never completes, and no PR would ever merge."""
    assert yaml.safe_load(CI_FILE.read_text())["name"] == CI_NAME


def test_uncheckable_message_lines_are_manual():
    msg = ("bump the g group across 1 directory with 2 updates\n\n| Package | From | To |\n| --- | --- | --- |\n"
           "| [a](u) | `1.0.0` | `1.0.1` |\n| [b](u) |  | `2.0.0` |\n\n"
           "Updates `a` from 1.0.0 to 1.0.1\nUpdates `b` to 2.0.0\n" + SIGNED)
    assert gate.decide(msg).startswith("manual: a line the gate cannot check")
    assert gate.decide("bump x\n\nBumps [x](u) from 1.2.0 to 1.2.1.\nRemoves `z`\n" + SIGNED).startswith("manual")
    row_only = ("bump x\n\n| Package | From | To |\n| --- | --- | --- |\n| [a](u) | `1.0.0` | `1.0.1` |\n"
                "| [b](u) |  | `2.0.0` |\n" + SIGNED)
    assert gate.decide(row_only) == "manual: a table row without two versions"


def test_scope_merges_a_covered_dependabot_change():
    assert gate.scope(_patterns(), [COVERED], ["dependabot[bot]"]) == "merge"


def test_scope_holds_a_file_ci_does_not_test():
    v = gate.scope(_patterns(), [COVERED, UNCOVERED], ["dependabot[bot]"])
    assert v.startswith("manual: CI does not test %s" % UNCOVERED)


def test_scope_holds_workflow_files():
    """GITHUB_TOKEN cannot merge a change to .github/workflows, and CI does
    not run most of the workflows a github-actions bump touches."""
    pats = _patterns()
    assert gate.scope(pats, [".github/workflows/ci.yml"], ["dependabot[bot]"]).startswith("manual")


def test_scope_holds_a_human_commit():
    v = gate.scope(_patterns(), [COVERED], ["dependabot[bot]", "someone"])
    assert v == "manual: a commit on the PR is by someone, not Dependabot"
    assert gate.scope(_patterns(), [COVERED], [None]).startswith("manual: a commit on the PR is by an unknown")


def test_scope_holds_empty_inputs():
    assert gate.scope([], [COVERED], ["dependabot[bot]"]).startswith("manual: the policy file")
    assert gate.scope(_patterns(), [], ["dependabot[bot]"]).startswith("manual: the PR changes no file")
    assert gate.scope(_patterns(), [COVERED], []).startswith("manual: the PR has no commit")


# -- the workflow's own guards -------------------------------------------------

def _doc():
    return yaml.safe_load(WORKFLOW.read_text())


def test_workflow_keeps_its_guards():
    doc = _doc()
    on = doc.get("on") or doc.get(True)
    assert sorted(on["workflow_run"]["workflows"]) == _policy_workflows(), \
        "the gate must listen to ci and to every workflow the path list names (#130)"
    cond = doc["jobs"]["gate"]["if"]
    for needle in ("workflow_run.event == 'pull_request'", "workflow_run.conclusion == 'success'",
                   "actor.login == 'dependabot[bot]'", "head_repository.full_name == github.repository",
                   "actor.login == vars.GATE_BOT_LOGIN"):
        assert needle in cond
    for step in doc["jobs"]["gate"]["steps"]:
        if "actions/checkout" in step.get("uses", ""):
            assert step["with"]["ref"] == "${{ github.event.repository.default_branch }}", \
                "the gate must not check out PR code"
    text = WORKFLOW.read_text()
    assert "--match-head-commit" in text
    # The fake gh ignores --jq, so the run tests cannot see this filter.
    assert 'select(.headRefOid == \\"$SHA\\")' in text, "the PR lookup must match the tested SHA"


FAKE_GH = r"""#!__PY__
# A fake gh: it returns JSON shaped like the GitHub API and applies --jq with
# the real jq, as gh does (raw strings, one result per page with --paginate).
import json, os, subprocess, sys
state = json.load(open(os.environ["FAKE_GH_STATE"]))
with open(os.environ["FAKE_GH_LOG"], "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")
a = sys.argv[1:]
jq = a[a.index("--jq") + 1] if "--jq" in a else None
paginate = "--paginate" in a

def emit(*pages):
    for doc in (pages if paginate else pages[:1]):
        if jq is None:
            print(json.dumps(doc))
            continue
        r = subprocess.run(["jq", "-r", jq], input=json.dumps(doc), capture_output=True, text=True)
        if r.returncode:
            sys.exit("fake gh: jq failed: " + r.stderr)
        sys.stdout.write(r.stdout)

if a[:2] == ["pr", "list"]:
    emit(state["prs"])
elif a[:2] == ["pr", "view"]:
    emit({"comments": [{"body": b} for b in state["comments"]]})
elif a[:3] == ["api", "-X", "PUT"] and "/update-branch" in a[3]:
    if state.get("fail_update"):
        sys.exit("fake gh: HTTP 422 Update branch failed")
elif a[:2] in (["pr", "comment"], ["pr", "merge"], ["workflow", "run"], ["api", "-X"]):
    pass
elif a[0] == "api":
    url = a[1]
    if state.get("fail") and state["fail"] in url:
        sys.exit("fake gh: HTTP 502 for " + url)
    if "/actions/runs?" in url:
        runs = state["runs"]
        if "event=pull_request" in url:      # the server filters by event
            runs = [r for r in runs if r["event"] == "pull_request"]
        emit({"total_count": len(runs), "workflow_runs": runs})
    elif "/compare/" in url:
        emit({"behind_by": state["behind"]})
    elif url.endswith("/files?per_page=100"):
        emit(*[[{"filename": f} for f in page] for page in state["file_pages"]])
    elif url.endswith("/commits?per_page=100"):
        # Dependabot's commits carry the bump message; any other commit is the
        # gate App's merge of main (#181).
        emit(*[[{"author": ({"login": x} if x else None),
                 "commit": {"message": state["message"] if x == "dependabot[bot]" else "Merge branch 'main'"}}
                for x in page] for page in state["author_pages"]])
    elif url.endswith("/commits/main"):
        emit({"sha": "f00d"})
    elif "/commits/" in url:
        emit({"sha": "abc123", "commit": {"message": state["message"]}})
    else:
        sys.exit("fake gh: unexpected api call %r" % a)
else:
    sys.exit("fake gh: unexpected call %r" % a)
"""


def _ci_run(conclusion="success", name=CI_NAME, event="pull_request", status="completed"):
    return {"name": name, "event": event, "status": status, "conclusion": conclusion}


def _run_gate(tmp_path, expect_rc=0, app_token="", gate_login="", **state):
    base = {"prs": [{"number": 42, "author": {"login": "app/dependabot"}, "headRefOid": "abc123"}],
            "runs": [_ci_run()], "behind": 0, "file_pages": [[COVERED]],
            "author_pages": [["dependabot[bot]"]], "message": PATCH_MSG, "comments": []}
    base.update(state)
    tmp_path.mkdir(parents=True, exist_ok=True)
    bindir = tmp_path / "bin"
    bindir.mkdir()
    gh = bindir / "gh"
    gh.write_text(FAKE_GH.replace("__PY__", sys.executable))
    gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
    (tmp_path / "state.json").write_text(json.dumps(base))
    log = tmp_path / "gh.log"
    log.write_text("")
    step = [s for s in _doc()["jobs"]["gate"]["steps"] if s.get("name") == "Decide and merge"][0]
    env = dict(os.environ, PATH="%s:%s" % (bindir, os.environ["PATH"]), FAKE_GH_STATE=str(tmp_path / "state.json"),
               FAKE_GH_LOG=str(log), RUNNER_TEMP=str(tmp_path), GH_TOKEN="x", REPO="o/r",
               SHA="abc123", BRANCH="dependabot/x", APP_TOKEN=app_token, GATE_BOT_LOGIN=gate_login)
    r = subprocess.run(["bash", "-c", step["run"]], cwd=ROOT, env=env, capture_output=True, text=True)
    assert (r.returncode == 0) == (expect_rc == 0), r.stdout + r.stderr
    assert "fake gh: unexpected" not in r.stderr and "jq failed" not in r.stderr, r.stderr
    calls = [json.loads(line) for line in log.read_text().splitlines()]
    return r.stdout + r.stderr, calls


def _merged(calls):
    return [c for c in calls if c[:2] == ["pr", "merge"]]


def test_gate_merges_a_covered_patch(tmp_path):
    out, calls = _run_gate(tmp_path)
    m = _merged(calls)
    assert len(m) == 1 and "--match-head-commit" in m[0] and "abc123" in m[0], out

@pytest.mark.parametrize("state,reason", [
    ({"prs": []}, "No open Dependabot PR"),
    ({"prs": [{"number": 42, "author": {"login": "someone"}, "headRefOid": "abc123"}]}, "No open Dependabot PR"),
    ({"prs": [{"number": 42, "author": {"login": "app/dependabot"}, "headRefOid": "0ther"}]}, "No open Dependabot PR"),
    ({"runs": [_ci_run("failure")]}, "not merging"),
    ({"runs": [_ci_run(None, status="in_progress")]}, "not merging"),
    ({"runs": []}, "not run"),
    # the newest run counts: a re-run that failed after an older success
    ({"runs": [_ci_run("failure"), _ci_run("success")]}, "not merging"),
    # a run of another workflow, or for another event, is not CI on this PR
    ({"runs": [_ci_run("success", name="Other"), _ci_run("failure")]}, "not merging"),
    ({"runs": [_ci_run("success", event="push"), _ci_run("failure")]}, "not merging"),
    ({"behind": 2}, "behind main"),
    ({"behind": None}, "behind main"),
    ({"file_pages": [[COVERED, UNCOVERED]]}, "CI does not test"),
    ({"file_pages": [[COVERED], [UNCOVERED]]}, "CI does not test"),     # page 2
    ({"file_pages": [[".github/workflows/ci.yml"]]}, "CI does not test"),
    ({"file_pages": [[]]}, "changes no file"),
    ({"author_pages": [["dependabot[bot]", "someone"]]}, "not Dependabot"),
    ({"author_pages": [["dependabot[bot]"], ["someone"]]}, "not Dependabot"),  # page 2
    ({"author_pages": [[None]]}, "unknown author"),
    ({"message": MAJOR_MSG}, "major bump"),
    ({"message": "bump x\n\nBumps x from `8e56ca1` to `1a2b3c4`.\n" + SIGNED}, "unparsed version"),
])
def test_gate_refuses_and_never_merges(tmp_path, state, reason):
    out, calls = _run_gate(tmp_path, **state)
    assert "PR #42: merge" not in out
    assert reason in out, out
    assert not _merged(calls), "the gate merged although %s" % reason
    assert not [c for c in calls if c[:2] == ["workflow", "run"]]


SWEEP = "CVE sweep"


def test_gate_merges_the_dockerfile_when_ci_and_the_sweep_passed(tmp_path):
    out, calls = _run_gate(tmp_path, file_pages=[[DOCKERFILE]], runs=[_ci_run(), _ci_run(name=SWEEP)])
    assert len(_merged(calls)) == 1, out


@pytest.mark.parametrize("runs", [
    [_ci_run()],                                                   # the sweep did not run
    [_ci_run(), _ci_run("failure", name=SWEEP)],
    [_ci_run(), _ci_run(None, name=SWEEP, status="in_progress")],
    [_ci_run(), _ci_run("failure", name=SWEEP), _ci_run(name=SWEEP)],   # newest counts
    [_ci_run(), _ci_run(name=SWEEP, event="push")],                # not a run on this PR
])
def test_gate_holds_the_dockerfile_until_the_sweep_passed(tmp_path, runs):
    out, calls = _run_gate(tmp_path, file_pages=[[DOCKERFILE]], runs=runs)
    assert "CVE sweep is" in out and "not merging" in out, out
    assert not _merged(calls) and not [c for c in calls if c[:2] == ["pr", "comment"]], out


def test_a_ci_only_file_does_not_wait_for_the_sweep(tmp_path):
    out, calls = _run_gate(tmp_path, runs=[_ci_run(), _ci_run("failure", name=SWEEP)])
    assert len(_merged(calls)) == 1, out


GATE_LOGIN = "sa-dependabot-gate[bot]"


def _updates(calls):
    return [c for c in calls if c[:3] == ["api", "-X", "PUT"] and "/update-branch" in c[3]]


def test_behind_main_with_the_app_updates_the_pr_once_and_never_merges(tmp_path):
    """#181: the App merges main into the PR; PR Checks then runs again."""
    out, calls = _run_gate(tmp_path, behind=1, app_token="t")
    u = _updates(calls)
    assert len(u) == 1 and "repos/o/r/pulls/42/update-branch" in u[0] and "expected_head_sha=abc123" in u[0], calls
    assert not _merged(calls) and not [c for c in calls if c[:2] == ["pr", "comment"]], out


def test_behind_main_without_the_app_asks_a_person_once(tmp_path):
    out, calls = _run_gate(tmp_path, behind=1)
    assert not _updates(calls) and not _merged(calls)
    comments = [c for c in calls if c[:2] == ["pr", "comment"]]
    assert len(comments) == 1 and "gave no token" in comments[0][-1], comments
    assert "::warning::" in out
    again = tmp_path / "again"
    out, calls = _run_gate(again, behind=1, comments=[comments[0][-1]])
    assert not [c for c in calls if c[:2] == ["pr", "comment"]], out


def test_a_failed_update_asks_a_person_once(tmp_path):
    out, calls = _run_gate(tmp_path, behind=1, app_token="t", fail_update=True)
    assert len(_updates(calls)) == 1 and not _merged(calls)
    comments = [c for c in calls if c[:2] == ["pr", "comment"]]
    assert len(comments) == 1 and "could not be updated" in comments[0][-1], comments
    again = tmp_path / "again"
    out, calls = _run_gate(again, behind=1, app_token="t", fail_update=True, comments=[comments[0][-1]])
    assert not [c for c in calls if c[:2] == ["pr", "comment"]], out


def test_after_an_update_the_gate_merges_and_classifies_dependabots_message(tmp_path):
    """The head commit is the App's merge; the bump class comes from Dependabot's commit."""
    out, calls = _run_gate(tmp_path, author_pages=[["dependabot[bot]", GATE_LOGIN]], gate_login=GATE_LOGIN)
    assert len(_merged(calls)) == 1, out


def test_an_app_commit_is_refused_when_the_repo_names_no_gate_app(tmp_path):
    out, calls = _run_gate(tmp_path, author_pages=[["dependabot[bot]", GATE_LOGIN]])
    assert not _merged(calls) and "not Dependabot" in out, out


def test_a_major_bump_after_an_update_is_still_held(tmp_path):
    out, calls = _run_gate(tmp_path, author_pages=[["dependabot[bot]", GATE_LOGIN]], gate_login=GATE_LOGIN,
                           message=MAJOR_MSG)
    assert not _merged(calls) and "major bump" in out, out


def test_a_failed_api_call_fails_the_job_and_never_merges(tmp_path):
    """set -euo pipefail: a gh call that fails must stop the job (red), not
    feed empty data to the next step."""
    for i, part in enumerate(("/files?", "/commits?", "/compare/")):
        out, calls = _run_gate(tmp_path / str(i), expect_rc=1, fail=part)
        assert not _merged(calls), part


def test_concurrency_queues_and_never_cancels():
    conc = _doc()["concurrency"]
    assert "head_sha" in conc["group"] and conc["cancel-in-progress"] is False


def test_gate_comments_once_per_reason(tmp_path):
    body = "Merge gate: left for a human (%s)." % gate.decide(MAJOR_MSG)
    out, calls = _run_gate(tmp_path, message=MAJOR_MSG, comments=[body])
    assert not [c for c in calls if c[:2] == ["pr", "comment"]], out
    again = tmp_path / "again"
    out, calls = _run_gate(again, message=MAJOR_MSG)
    assert len([c for c in calls if c[:2] == ["pr", "comment"]]) == 1


# -- scope: commits from the gate App (#181) -----------------------------------

GATE = "sa-dependabot-gate[bot]"


def test_scope_accepts_a_merge_commit_from_the_gate_app():
    assert gate.scope(_patterns(), [COVERED], ["dependabot[bot]", GATE], GATE) == "merge"


def test_scope_holds_a_pr_with_no_dependabot_commit():
    v = gate.scope(_patterns(), [COVERED], [GATE], GATE)
    assert v.startswith("manual: no commit on the PR is by Dependabot")


def test_scope_still_holds_a_human_commit_when_the_gate_app_is_named():
    v = gate.scope(_patterns(), [COVERED], ["dependabot[bot]", GATE, "someone"], GATE)
    assert v.startswith("manual: a commit on the PR is by someone")


def test_scope_without_a_gate_login_holds_the_gate_apps_commit():
    v = gate.scope(_patterns(), [COVERED], ["dependabot[bot]", GATE])
    assert v.startswith("manual: a commit on the PR is by %s" % GATE)


def test_cli_scope_takes_the_gate_login_as_an_optional_argument(tmp_path):
    import json
    policy = tmp_path / "p.txt"; policy.write_text(COVERED + "\n")
    files = tmp_path / "f.json"; files.write_text(json.dumps([COVERED]))
    authors = tmp_path / "a.json"; authors.write_text(json.dumps(["dependabot[bot]", GATE]))
    base = ["x", "scope", str(policy), str(files), str(authors)]
    assert gate.main(base + [GATE]) == "merge"
    assert gate.main(base).startswith("manual")
    assert gate.main(base + [""]).startswith("manual")
