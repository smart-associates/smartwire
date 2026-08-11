"""Guard: the committed dist/ jar must not be older than the JDBC sources.

Every package format (msi/rpm/deb/pkg) takes its payload from
smartwire-jdbc/dist/smartwirejdbc.jar, which is COMMITTED to git so customer
hosts with restricted egress can build without a Maven repo. Nothing forces a
rebuild when a .java file changes, so a source fix can be committed while every
installer keeps shipping the old class files. That happened for real: the
decoded-ErrorResponse fix (60fd9e3) landed a day after the last dist rebuild
(4df0719), so the shipped driver reported "expected 'R' continuation, got 'E'"
instead of the server's actual "user not found" -- turning a one-line diagnosis
into a debugging session on a live workstation.
"""
import os
import subprocess

_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.abspath(os.path.join(_HERE, "..", ".."))
_JAR = "smartwire-drivers/smartwire-jdbc/dist/smartwirejdbc.jar"
_SRC = "smartwire-drivers/smartwire-jdbc/src/main/java"


def _last_commit_epoch(path):
    out = subprocess.run(["git", "log", "-1", "--format=%ct", "--", path],
                         cwd=_REPO, capture_output=True, text=True).stdout.strip()
    return int(out) if out else 0


def test_committed_dist_jar_is_not_older_than_java_sources():
    jar_at = _last_commit_epoch(_JAR)
    src_at = _last_commit_epoch(_SRC)
    assert jar_at, "no commit found for %s" % _JAR
    assert jar_at >= src_at, (
        "dist/smartwirejdbc.jar was last committed BEFORE the newest Java source "
        "change (jar=%d src=%d). Every installer ships this jar, so the fix in "
        "src/ is not in any package. Run 'mvn -f smartwire-drivers/smartwire-jdbc/"
        "pom.xml package' and commit the refreshed dist/ jar in the SAME commit "
        "as the source change." % (jar_at, src_at))
