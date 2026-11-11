"""#108: two clean builds of the JDBC driver give the same jar bytes.

Each JDBC package step (rpm, deb, msi) may build the jar again; the bytes
must not depend on the build time, or the packages carry different jars and
verify_artifact.py fails with HASH MISMATCH. The pom must also pin the jar
plugin, so that CI and the build host agree.

The build test needs Maven and runs offline first (the build host), then
online (CI). It is skipped where mvn is missing.
"""
import hashlib
import os
import shutil
import subprocess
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


def _build(dst):
    files = subprocess.run(["git", "ls-files", "-z"], cwd=_JDBC, check=True,
                           capture_output=True).stdout.split(b"\0")
    for rel in filter(None, files):
        rel = rel.decode()
        os.makedirs(os.path.join(dst, os.path.dirname(rel)), exist_ok=True)
        shutil.copy2(os.path.join(_JDBC, rel), os.path.join(dst, rel))
    for args in (["-o"], []):
        r = subprocess.run(["mvn", "-B", "-q", "-DskipTests"] + args + ["package"],
                           cwd=dst, capture_output=True, text=True)
        if r.returncode == 0:
            break
    assert r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]
    with open(os.path.join(dst, "dist", "smartwirejdbc.jar"), "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


@pytest.mark.skipif(shutil.which("mvn") is None, reason="mvn not installed")
def test_two_clean_builds_give_the_same_jar(tmp_path):
    a = _build(str(tmp_path / "a"))
    b = _build(str(tmp_path / "b"))
    assert a == b, "two clean builds gave different jars: %s %s" % (a, b)
