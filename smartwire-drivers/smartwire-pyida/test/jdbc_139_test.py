# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#139): the JDBC path of IdaDataBase.
"""Offline: the JDBC DSN of IdaDataBase, with jaydebeapi and jpype stubbed.

Run: python3 -m pytest test/jdbc_139_test.py

The live proof against NPS 7.2 and 11.2 with both jars is
test/jdbc_live_139.py.
"""
import os
import sys
import types

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

from smartwire_pyida import base
from smartwire_pyida.exceptions import IdaDataBaseError


class _StubCon(object):
    _closed = False

    def close(self):
        self._closed = True


@pytest.fixture
def jdbc(monkeypatch):
    """Stub jaydebeapi and jpype; record every jaydebeapi.connect call."""
    calls = []
    jaydebeapi = types.ModuleType("jaydebeapi")
    jaydebeapi.__version__ = "1.2.3"

    def connect(jclassname, url, driver_args=None, jars=None, libs=None):
        calls.append({"class": jclassname, "url": url, "args": driver_args})
        return _StubCon()
    jaydebeapi.connect = connect

    jpype = types.ModuleType("jpype")
    jpype.__version__ = "1.8.1"
    jpype.isJVMStarted = lambda: True
    monkeypatch.setitem(sys.modules, "jaydebeapi", jaydebeapi)
    monkeypatch.setitem(sys.modules, "jpype", jpype)

    answers = {"select CURRENT_CATALOG;": "SYSTEM",
               "select cast(identifier_case as varchar(32));": "UPPERCASE"}
    monkeypatch.setattr(base.IdaDataBase, "ida_scalar_query",
                        lambda self, q: answers[q])
    return types.SimpleNamespace(calls=calls, jpype=jpype)


def test_jpype_1x_is_accepted(jdbc):
    # The guard upstream had refused everything but 0.6.3 (#139).
    base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    assert len(jdbc.calls) == 1


def test_jpype_0x_is_refused_before_any_connect(jdbc):
    jdbc.jpype.__version__ = "0.6.3"
    with pytest.raises(IdaDataBaseError, match="too old"):
        base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    assert jdbc.calls == []


def test_netezza_url_uses_ibm_class_and_properties(jdbc):
    base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    c = jdbc.calls[0]
    assert c["class"] == "org.netezza.Driver"
    assert c["args"] == {"user": "u", "password": "p"}
    assert "password" not in c["url"].lower()


def test_smartwire_url_uses_smartwire_class(jdbc):
    base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM", uid="u", pwd="p")
    c = jdbc.calls[0]
    assert c["class"] == "biz.smartassociates.smartwire.jdbc.SmartWireDriver"
    assert c["url"] == "jdbc:smartwire://h:5480/SYSTEM"
    assert c["args"] == {"user": "u", "password": "p"}


def test_semicolon_in_password_cannot_add_url_options(jdbc):
    pwd = "x;ssl=false;user=admin"
    base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd=pwd)
    c = jdbc.calls[0]
    assert c["url"] == "jdbc:netezza://h:5480/SYSTEM"
    assert c["args"]["password"] == pwd


def test_smartwire_refuses_manual_transactions(jdbc):
    # The smartwire JDBC channel ignores commit/rollback; a rollback must not
    # be lost in silence.
    with pytest.raises(IdaDataBaseError, match="autocommit=False"):
        base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM", uid="u", pwd="p",
                         autocommit=False)
    assert jdbc.calls == []


def test_credentials_in_url_and_arguments_are_ambiguous(jdbc):
    with pytest.raises(IdaDataBaseError, match="Ambiguous"):
        base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM?user=a&password=b",
                         uid="u", pwd="p")
    assert jdbc.calls == []


def test_only_one_of_uid_and_pwd_is_refused(jdbc):
    with pytest.raises(IdaDataBaseError, match="Missing credentials"):
        base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM", uid="u", pwd="")
    assert jdbc.calls == []


def test_credentials_in_url_only(jdbc):
    url = "jdbc:smartwire://h:5480/SYSTEM?user=a&password=b"
    base.IdaDataBase(dsn=url, uid="", pwd="")
    assert jdbc.calls[0]["url"] == url
    assert jdbc.calls[0]["args"] is None


def test_unknown_jdbc_prefix_is_refused(jdbc):
    with pytest.raises(IdaDataBaseError, match="jdbc:smartwire:"):
        base.IdaDataBase(dsn="jdbc:postgresql://h/db", uid="u", pwd="p")
    assert jdbc.calls == []


def test_reconnect_uses_same_class_and_properties(jdbc):
    idadb = base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM", uid="u", pwd="p")
    idadb._con.close()
    idadb.reconnect()
    assert len(jdbc.calls) == 2
    assert jdbc.calls[1] == jdbc.calls[0]


def test_db2_url_keeps_upstream_form(jdbc, monkeypatch):
    # No Db2 system to test a change on: the Db2 branch is unchanged.
    monkeypatch.setattr(base.IdaDataBase, "ida_scalar_query", lambda self, q: "DB")
    base.IdaDataBase(dsn="jdbc:db2://h:50000/DB", uid="u", pwd="p")
    c = jdbc.calls[0]
    assert c["class"] == "com.ibm.db2.jcc.DB2Driver"
    assert c["url"] == "jdbc:db2://h:50000/DB:user=u;password=p;"
    assert c["args"] is None


def _touch(path):
    with open(str(path), "w") as f:
        f.write("")
    return str(path)


def test_find_jars_returns_every_known_jar_on_classpath(tmp_path):
    # Upstream started the JVM with the first match only, so the second
    # jar could never load in the same process.
    sw = _touch(tmp_path / "smartwirejdbc.jar")
    nz = _touch(tmp_path / "nzjdbc3.jar")
    _touch(tmp_path / "other.jar")
    cp = os.pathsep.join([sw, nz, str(tmp_path / "missing" / "nzjdbc3.jar")])
    assert base._find_jdbc_jars(cp, str(tmp_path / "pkg")) == [sw, nz]


def test_find_jars_searches_classpath_folders_and_wildcards(tmp_path):
    (tmp_path / "a").mkdir()
    (tmp_path / "b").mkdir()
    sw = _touch(tmp_path / "a" / "smartwirejdbc.jar")
    nz = _touch(tmp_path / "b" / "nzjdbc3.jar")
    cp = os.pathsep.join([str(tmp_path / "a"), str(tmp_path / "b") + os.sep + "*"])
    assert base._find_jdbc_jars(cp, str(tmp_path / "pkg")) == [sw, nz]


def test_find_jars_uses_package_folder_with_empty_classpath(tmp_path):
    # Upstream searched the package folder only when CLASSPATH was set.
    sw = _touch(tmp_path / "smartwirejdbc.jar")
    assert base._find_jdbc_jars("", str(tmp_path)) == [sw]


def test_login_error_does_not_print_jar_help(jdbc, capsys, monkeypatch):
    import jaydebeapi

    def refuse(*a, **k):
        raise RuntimeError("java.sql.SQLException: authentication failed")
    monkeypatch.setattr(jaydebeapi, "connect", refuse)
    with pytest.raises(IdaDataBaseError, match="authentication failed"):
        base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM", uid="u", pwd="p")
    assert "HELP" not in capsys.readouterr().out


def test_missing_class_prints_jar_help(jdbc, capsys, monkeypatch):
    import jaydebeapi

    def missing(*a, **k):
        raise RuntimeError("Class org.netezza.Driver is not found")
    monkeypatch.setattr(jaydebeapi, "connect", missing)
    with pytest.raises(IdaDataBaseError):
        base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    assert "nzjdbc3.jar" in capsys.readouterr().out


def test_jvm_starts_with_string_conversion(jdbc, monkeypatch):
    # JPype 1.x defaults to convertStrings=False, so every text value came
    # back as java.lang.String and the upload failed in numpy (live, #139).
    started = []
    jdbc.jpype.isJVMStarted = lambda: False
    jdbc.jpype.getDefaultJVMPath = lambda: "/jvm"
    jdbc.jpype.startJVM = lambda *a, **k: started.append((a, k))
    base.IdaDataBase(dsn="jdbc:smartwire://h:5480/SYSTEM", uid="u", pwd="p")
    assert len(started) == 1
    assert started[0][1].get("convertStrings") is True


def test_kerberos_not_found_message_does_not_print_jar_help(jdbc, capsys, monkeypatch):
    # Live (#139): the IBM jar's Kerberos error says "Server not found in
    # Kerberos database"; that is not a missing jar.
    import jaydebeapi

    def krb(*a, **k):
        raise RuntimeError("GSSException: Server not found in Kerberos database (7)")
    monkeypatch.setattr(jaydebeapi, "connect", krb)
    with pytest.raises(IdaDataBaseError):
        base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    assert "HELP" not in capsys.readouterr().out


def test_class_not_found_exception_prints_jar_help(jdbc, capsys, monkeypatch):
    import jaydebeapi

    def missing(*a, **k):
        raise RuntimeError("java.lang.ClassNotFoundException: org.netezza.Driver")
    monkeypatch.setattr(jaydebeapi, "connect", missing)
    with pytest.raises(IdaDataBaseError):
        base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    assert "nzjdbc3.jar" in capsys.readouterr().out


class _JConn(object):
    def __init__(self, auto):
        self.auto = auto

    def getAutoCommit(self):
        return self.auto


class _TxCon(_StubCon):
    def __init__(self, auto):
        self.jconn = _JConn(auto)
        self.calls = []

    def commit(self):
        self.calls.append("commit")

    def rollback(self):
        self.calls.append("rollback")


@pytest.mark.parametrize("auto,expected", [(True, []), (False, ["commit", "rollback"])])
def test_commit_and_rollback_skip_only_in_jdbc_autocommit(jdbc, monkeypatch, auto, expected):
    # IBM nzjdbc3.jar raises on commit() in auto-commit mode, so close()
    # failed (live, #139). With auto-commit off, both calls must still reach
    # the driver: a skipped rollback would lose nothing only in auto-commit.
    idadb = base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    con = _TxCon(auto)
    idadb._con = con
    monkeypatch.setattr(base.IdaDataBase, "_check_connection", lambda self: None)
    idadb.commit()
    idadb.rollback()
    assert con.calls == expected


def test_internal_autocommit_skips_commit_in_jdbc_autocommit(jdbc, monkeypatch):
    # _autocommit() after each write called the driver's commit() directly
    # (live, #139: IBM jar "The connection object is in auto-commit mode").
    # #232: _autocommit() follows the mode of the connection, not the
    # environment variable AUTOCOMMIT. In auto-commit mode it skips the
    # commit (#139); in manual-commit mode it must not commit at all.
    idadb = base.IdaDataBase(dsn="jdbc:netezza://h:5480/SYSTEM", uid="u", pwd="p")
    monkeypatch.setenv("AUTOCOMMIT", "True")
    for auto, expected in ((True, []), (False, [])):
        idadb._con = _TxCon(auto)
        idadb._autocommit()
        assert idadb._con.calls == expected
