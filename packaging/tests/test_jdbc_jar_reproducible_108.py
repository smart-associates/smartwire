"""#108: two clean builds of the JDBC driver give the same jar bytes.

Each JDBC package step (rpm, deb, msi) may build the jar again; the bytes
must not depend on the build time, or the packages carry different jars and
verify_artifact.py fails with HASH MISMATCH. The pom must also pin the jar
plugin, so that CI and the build host agree.

The build test needs Maven and runs offline first (the build host), then
online (CI). It is skipped where mvn is missing. The gates job runs on a
GitHub-hosted runner with an empty ~/.m2, so the offline attempt always fails
there and the online attempt can meet a Maven Central rate limit (#1021).
"""
import hashlib
import os
import shutil
import subprocess
import time
import xml.etree.ElementTree as ET

import pytest

_JDBC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..",
                     "smartwire-drivers", "smartwire-jdbc")
_NS = {"m": "http://maven.apache.org/POM/4.0.0"}


def _pom():
    return ET.parse(os.path.join(_JDBC, "pom.xml")).getroot()


def test_pom_sets_output_timestamp_and_pins_jar_plugin():
    root = _pom()
    ts = root.find("m:properties/m:project.build.outputTimestamp", _NS)
    assert ts is not None and ts.text and ts.text.strip(), "no outputTimestamp"
    for p in root.findall("m:build/m:plugins/m:plugin", _NS):
        if p.findtext("m:artifactId", namespaces=_NS) == "maven-jar-plugin":
            v = p.findtext("m:version", namespaces=_NS)
            assert v, "maven-jar-plugin is not pinned"
            major, minor = (int(x) for x in v.split(".")[:2])
            assert (major, minor) >= (3, 2), "maven-jar-plugin %s ignores outputTimestamp" % v
            return
    pytest.fail("pom declares no maven-jar-plugin")


_RATE_LIMIT = "429"
_BACKOFF_SECONDS = (5, 15, 45)


def _is_rate_limit(text):
    return ("status code: 429" in text or "429 Too Many Requests" in text
            or "Too Many Requests" in text or "HTTP 429" in text)


def _mvn(dst, offline, repo_local):
    cmd = ["mvn", "-B", "-q", "-DskipTests"]
    if offline:
        cmd.append("-o")
    if repo_local:
        cmd.append("-Dmaven.repo.local=" + repo_local)
    r = subprocess.run(cmd + ["package"], cwd=dst, capture_output=True, text=True)
    label = "offline (mvn -o package)" if offline else "online (mvn package)"
    return r.returncode, "--- %s, exit %d ---\n%s%s" % (
        label, r.returncode, r.stdout[-2000:], r.stderr[-2000:])


def _run_maven(dst, repo_local=None, online_fallback=True, run=_mvn,
               sleep=time.sleep):
    """Run the offline build, then the online build; return (ok, report).

    The report holds the output of EVERY attempt. The offline attempt fails on
    a runner that has no local Maven cache (a GitHub-hosted runner), and its
    output says which artifact is missing; the old code threw that text away
    (#1021). A rate limit (HTTP 429) from Maven Central is a capacity failure,
    not a jar difference: the online attempt retries with back-off and the
    report names the rate limit.
    """
    code, out = run(dst, True, repo_local)
    report = [out]
    if code == 0:
        return True, "\n".join(report)
    if not online_fallback:
        return False, "\n".join(report)
    for delay in (0,) + _BACKOFF_SECONDS:
        if delay:
            sleep(delay)
        code, out = run(dst, False, repo_local)
        report.append(out)
        if code == 0:
            return True, "\n".join(report)
        if not _is_rate_limit(out):
            return False, "\n".join(report)
    report.append("CAPACITY FAILURE, not a jar difference: Maven Central answered "
                  "HTTP 429 (rate limit) on every online attempt after %d tries."
                  % (len(_BACKOFF_SECONDS) + 1))
    return False, "\n".join(report)


def _copy_driver(dst):
    files = subprocess.run(["git", "ls-files", "-z"], cwd=_JDBC, check=True,
                           capture_output=True).stdout.split(b"\0")
    for rel in filter(None, files):
        rel = rel.decode()
        os.makedirs(os.path.join(dst, os.path.dirname(rel)), exist_ok=True)
        shutil.copy2(os.path.join(_JDBC, rel), os.path.join(dst, rel))


def _build(dst):
    _copy_driver(dst)
    ok, report = _run_maven(dst)
    assert ok, report
    with open(os.path.join(dst, "dist", "smartwirejdbc.jar"), "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


def _scripted(results):
    calls = []

    def run(dst, offline, repo_local):
        calls.append(offline)
        return results[len(calls) - 1]
    return run, calls


def test_failure_report_keeps_both_attempts():
    run, calls = _scripted([(1, "OFFLINE-OUT missing plugin"),
                            (1, "ONLINE-OUT compile error")])
    ok, report = _run_maven("x", run=run, sleep=lambda s: None)
    assert not ok and calls == [True, False]
    assert "OFFLINE-OUT missing plugin" in report and "ONLINE-OUT compile error" in report


def test_rate_limit_retries_then_succeeds():
    limited = "Status code: 429, ReasonPhrase: Too Many Requests"
    run, calls = _scripted([(1, "off"), (1, limited), (1, limited), (0, "ok")])
    sleeps = []
    ok, report = _run_maven("x", run=run, sleep=sleeps.append)
    assert ok and calls == [True, False, False, False]
    assert sleeps == [5, 15]


def test_persistent_rate_limit_is_named_a_capacity_failure():
    limited = "status code: 429"
    run, calls = _scripted([(1, "off")] + [(1, limited)] * 4)
    ok, report = _run_maven("x", run=run, sleep=lambda s: None)
    assert not ok and len(calls) == 5
    assert "CAPACITY FAILURE" in report and "not a jar difference" in report


def test_other_online_failure_does_not_retry():
    run, calls = _scripted([(1, "off"), (1, "BUILD FAILURE compile")])
    ok, _ = _run_maven("x", run=run, sleep=lambda s: pytest.fail("slept"))
    assert not ok and calls == [True, False]


def _cache_with_plugins(tmp_path):
    """Copy the runner Maven cache, or skip when it cannot build the jar."""
    src = os.path.expanduser("~/.m2/repository")
    if not os.path.isdir(os.path.join(
            src, "org", "apache", "maven", "plugins", "maven-resources-plugin")):
        pytest.skip("no local Maven cache with the build plugins")
    dst = str(tmp_path / "repo")
    shutil.copytree(src, dst)
    return dst


@pytest.mark.skipif(shutil.which("mvn") is None, reason="mvn not installed")
def test_offline_build_passes_from_the_cache_only(tmp_path):
    repo = _cache_with_plugins(tmp_path)
    work = str(tmp_path / "w")
    _copy_driver(work)
    # No online fallback: this passes only when the cache alone is enough.
    ok, report = _run_maven(work, repo_local=repo, online_fallback=False)
    if not ok and "has not been downloaded" in report:
        pytest.skip("the local cache lacks an artifact the build needs")
    assert ok, report


@pytest.mark.skipif(shutil.which("mvn") is None, reason="mvn not installed")
def test_empty_cache_fails_offline_and_names_the_artifact(tmp_path):
    work = str(tmp_path / "w")
    _copy_driver(work)
    ok, report = _run_maven(work, repo_local=str(tmp_path / "empty"),
                            online_fallback=False)
    assert not ok
    assert "offline" in report and "has not been downloaded" in report


@pytest.mark.skipif(shutil.which("mvn") is None, reason="mvn not installed")
def test_two_clean_builds_give_the_same_jar(tmp_path):
    a = _build(str(tmp_path / "a"))
    b = _build(str(tmp_path / "b"))
    assert a == b, "two clean builds gave different jars: %s %s" % (a, b)
