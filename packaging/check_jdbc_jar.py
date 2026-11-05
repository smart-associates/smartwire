#!/usr/bin/env python3
"""Check that the committed JDBC jar holds the classes that src/ builds (#58).

Every installer format ships smartwire-drivers/smartwire-jdbc/dist/smartwirejdbc.jar,
a binary committed to git. A reviewer cannot diff that binary. Before #58 the only
control compared commit times, so a jar with other classes passed when its commit
was newer than the sources.

This script:
1. copies pom.xml and src/ to a temporary directory (the build never touches
   the working tree or dist/);
2. runs `mvn -o -B -q -DskipTests package` there (offline: the Maven cache must
   already hold the plugins, for example after `mvn verify`);
3. compares every jar entry byte for byte with the committed jar.

The committed jar is read from git (`git show HEAD:<path>`) by default, because
`mvn verify` in the same checkout overwrites dist/. Use --jar to check a file.

Normalisation: entry order and zip timestamps are ignored. In
META-INF/MANIFEST.MF the build-environment lines Archiver-Version, Built-By,
Build-Jdk, Build-Jdk-Spec, Java-Version and Created-By are ignored (they differ between
Maven and jar-plugin versions; CI runs a newer Maven than the build host).
In META-INF/maven/**/pom.properties comment lines (the build date) are ignored.
Every other byte must be equal, so the build JDK major version must match the
one that built the committed jar (the script prints both). The committed jar
must come from a clean build (`mvn clean package`): an incremental build reuses
old class files from target/, and their bytes differ from a fresh compile.

Exit status: 0 equal, 1 a difference, 2 the rebuild could not run.
"""
import argparse
import io
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.abspath(os.path.join(_HERE, ".."))
_JDBC = os.path.join(_REPO, "smartwire-drivers", "smartwire-jdbc")
_JAR_REL = "smartwire-drivers/smartwire-jdbc/dist/smartwirejdbc.jar"
_MANIFEST_IGNORED = ("Archiver-Version:", "Built-By:", "Build-Jdk:", "Build-Jdk-Spec:", "Java-Version:",
                     "Created-By:")


def _normalise(name, data):
    if name == "META-INF/MANIFEST.MF":
        # Manifest lines wrap at 72 bytes with a leading-space continuation;
        # join them before the prefix test.
        text = data.decode("utf-8").replace("\r\n", "\n").replace("\n ", "")
        keep = [l for l in text.split("\n") if l and not l.startswith(_MANIFEST_IGNORED)]
        return "\n".join(sorted(keep)).encode("utf-8")
    if name.startswith("META-INF/maven/") and name.endswith("pom.properties"):
        lines = data.decode("utf-8").replace("\r\n", "\n").split("\n")
        return "\n".join(sorted(l for l in lines if l and not l.startswith("#"))).encode("utf-8")
    return data


def _entries(blob):
    with zipfile.ZipFile(io.BytesIO(blob)) as z:
        return {i.filename: _normalise(i.filename, z.read(i))
                for i in z.infolist() if not i.is_dir()}


def _raw_build_jdk(blob):
    with zipfile.ZipFile(io.BytesIO(blob)) as z:
        try:
            text = z.read("META-INF/MANIFEST.MF").decode("utf-8", "replace")
        except KeyError:
            return "?"
    for line in text.splitlines():
        if line.startswith("Build-Jdk:"):
            return line.split(":", 1)[1].strip()
    return "?"


def _committed_jar(path):
    if path:
        with open(path, "rb") as f:
            return f.read()
    r = subprocess.run(["git", "show", "HEAD:" + _JAR_REL], cwd=_REPO, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError("git show HEAD:%s failed: %s" % (_JAR_REL, r.stderr.decode().strip()))
    return r.stdout


def _rebuild(mvn):
    work = tempfile.mkdtemp(prefix="sw-jarcheck-")
    try:
        shutil.copy2(os.path.join(_JDBC, "pom.xml"), work)
        shutil.copytree(os.path.join(_JDBC, "src"), os.path.join(work, "src"))
        cmd = [mvn, "-o", "-B", "-q", "-DskipTests", "package"]
        r = subprocess.run(cmd, cwd=work, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError("%s exited %d in %s:\n%s%s" % (
                " ".join(cmd), r.returncode, work, r.stdout[-4000:], r.stderr[-4000:]))
        with open(os.path.join(work, "dist", "smartwirejdbc.jar"), "rb") as f:
            return f.read()
    finally:
        shutil.rmtree(work, ignore_errors=True)


def compare(committed, rebuilt):
    """Return a list of difference lines; empty means equal."""
    a, b = _entries(committed), _entries(rebuilt)
    diffs = []
    for name in sorted(set(a) | set(b)):
        if name not in b:
            diffs.append("only in committed jar: " + name)
        elif name not in a:
            diffs.append("only in rebuilt jar:   " + name)
        elif a[name] != b[name]:
            diffs.append("content differs:       " + name)
            if name == "META-INF/MANIFEST.MF":   # small text: show the lines
                ca = set(a[name].decode().split("\n")); cb = set(b[name].decode().split("\n"))
                diffs += ["    committed only: " + l for l in sorted(ca - cb)]
                diffs += ["    rebuilt only:   " + l for l in sorted(cb - ca)]
    return diffs


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--jar", help="committed jar file to check (default: git HEAD copy)")
    ap.add_argument("--mvn", default=os.environ.get("MVN", "mvn"))
    args = ap.parse_args(argv)
    try:
        committed = _committed_jar(args.jar)
        rebuilt = _rebuild(args.mvn)
    except (RuntimeError, OSError) as e:
        print("check_jdbc_jar: rebuild could not run: %s" % e, file=sys.stderr)
        return 2
    print("committed jar Build-Jdk %s; rebuilt jar Build-Jdk %s"
          % (_raw_build_jdk(committed), _raw_build_jdk(rebuilt)))
    diffs = compare(committed, rebuilt)
    if diffs:
        print("FAIL: %s does not match a rebuild of src/ (%d entries):" % (_JAR_REL, len(diffs)))
        for d in diffs:
            print("  " + d)
        print("Rebuild with 'mvn -f smartwire-drivers/smartwire-jdbc/pom.xml clean package' "
              "and commit dist/smartwirejdbc.jar with the source change. Use 'clean': "
              "an incremental build keeps stale class files in target/ and the jar "
              "then differs from a fresh build.")
        return 1
    print("OK: %s matches a rebuild of src/ (%d entries)" % (_JAR_REL, len(_entries(committed))))
    return 0


if __name__ == "__main__":
    sys.exit(main())
