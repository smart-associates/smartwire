"""Unit tests for packaging/check_jdbc_jar.py (#58). No Maven needed.

The CI jvm job runs the script itself against a real rebuild; these tests make
sure the comparison catches a changed class and ignores only the build-host
lines.
"""
import io
import os
import sys
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import check_jdbc_jar as cj  # noqa: E402


def _jar(entries):
    b = io.BytesIO()
    with zipfile.ZipFile(b, "w") as z:
        for name, data in entries.items():
            z.writestr(name, data)
    return b.getvalue()


_MF = ("Manifest-Version: 1.0\nCreated-By: Apache Maven 3.6.3\nBuilt-By: %s\n"
       "Build-Jdk: 17.0.%s\nMain-Class: biz.smartassociates.smartwire.jdbc.Cli\n")
_PP = "#Created by Apache Maven\n#%s\nversion=0.2.1\n"


def _base(user="root", jdk="20", date="Thu Nov 05", cls=b"\xca\xfe\xba\xbe1"):
    return {"META-INF/MANIFEST.MF": _MF % (user, jdk),
            "META-INF/maven/x/y/pom.properties": _PP % date,
            "a/B.class": cls}


def test_build_host_lines_are_ignored():
    assert cj.compare(_jar(_base()), _jar(_base(user="ci", jdk="9", date="Fri"))) == []


def test_changed_class_is_reported():
    d = cj.compare(_jar(_base()), _jar(_base(cls=b"\xca\xfe\xba\xbe2")))
    assert d == ["content differs:       a/B.class"]


def test_added_and_removed_entries_are_reported():
    extra = _base()
    extra["a/Evil.class"] = b"x"
    assert cj.compare(_jar(extra), _jar(_base())) == ["only in committed jar: a/Evil.class"]
    assert cj.compare(_jar(_base()), _jar(extra)) == ["only in rebuilt jar:   a/Evil.class"]


def test_changed_main_class_is_reported():
    other = _base()
    other["META-INF/MANIFEST.MF"] = other["META-INF/MANIFEST.MF"].replace("jdbc.Cli", "jdbc.Evil")
    d = cj.compare(_jar(_base()), _jar(other))
    assert d[0] == "content differs:       META-INF/MANIFEST.MF"
    assert "    rebuilt only:   Main-Class: biz.smartassociates.smartwire.jdbc.Evil" in d


def test_newer_maven_manifest_shape_is_ignored():
    # CI (newer Maven and jar plugin) writes Build-Jdk-Spec and no
    # Archiver-Version; only build-environment lines differ.
    old = _base()
    old["META-INF/MANIFEST.MF"] = ("Manifest-Version: 1.0\nArchiver-Version: Plexus Archiver\n"
                                   "Created-By: Apache Maven 3.6.3\nBuilt-By: root\nBuild-Jdk: 17.0.20\n"
                                   "Main-Class: biz.smartassociates.smartwire.jdbc.Cli\n")
    new = _base()
    new["META-INF/MANIFEST.MF"] = ("Manifest-Version: 1.0\nCreated-By: Maven JAR Plugin 3.4.1\n"
                                   "Build-Jdk-Spec: 17\nJava-Version: 11\nMain-Class: biz.smartassociates.smartwire.jdbc.Cli\n")
    assert cj.compare(_jar(old), _jar(new)) == []
