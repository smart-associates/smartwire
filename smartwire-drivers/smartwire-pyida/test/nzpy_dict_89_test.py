# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#89): the smartwire connection dict must
# reach smartwire.connect complete, on connect and on reconnect.
"""Offline: the nzpy (smartwire) dict DSN of IdaDataBase. No appliance.

Run: python3 -m pytest test/nzpy_dict_89_test.py
"""
import inspect
import os
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

import smartwire
from smartwire_pyida import base
from smartwire_pyida.exceptions import IdaDataBaseError


class _StubCon(object):
    autocommit = True

    def cursor(self):
        raise RuntimeError("stub: no cursor")

    def close(self):
        pass


@pytest.fixture
def captured(monkeypatch):
    calls = []
    real_sig = smartwire.connect

    def fake_connect(**kwargs):
        calls.append(kwargs)
        return _StubCon()
    # keep the real signature so the key check reads the real option set
    fake_connect.__signature__ = inspect.signature(real_sig)
    monkeypatch.setattr(smartwire, 'connect', fake_connect)
    return calls


def _make(dsn, **kw):
    try:
        return base.IdaDataBase(dsn, **kw)
    except IdaDataBaseError as e:
        # The stub has no cursor: an error after connect is expected; the
        # assertions read the captured kwargs.
        if 'stub' not in str(e):
            raise
    except RuntimeError as e:
        if 'stub' not in str(e):
            raise


def test_ssl_local_data_dir_kerberos_reach_connect(captured, tmp_path):
    ssl = {'ssl_verify': 'full', 'ca_certs': '/etc/ca.pem'}
    _make({'host': 'h', 'database': 'd', 'user': 'u', 'password': 'p',
           'ssl': ssl, 'local_data_dir': str(tmp_path), 'kerberos': False,
           'timeout': 7})
    kw = captured[0]
    assert kw['ssl'] == ssl
    assert kw['local_data_dir'] == str(tmp_path)
    assert kw['kerberos'] is False
    assert kw['timeout'] == 7
    assert kw['port'] == 5480


def test_top_level_ssl_verify_and_root_cert(captured):
    _make({'host': 'h', 'database': 'd', 'user': 'u', 'password': 'p',
           'ssl_verify': 'ca', 'ssl_root_cert': '/ca.pem'})
    assert captured[0]['ssl'] == {'ssl_verify': 'ca', 'ca_certs': '/ca.pem'}


def test_conflicting_tls_option_raises(captured):
    with pytest.raises(IdaDataBaseError, match='Ambiguous TLS'):
        base.IdaDataBase({'host': 'h', 'user': 'u', 'password': 'p',
                          'ssl': {'ssl_verify': 'none'},
                          'ssl_verify': 'full'})
    assert captured == []


def test_kerberos_without_password(captured):
    _make({'host': 'h', 'database': 'd', 'user': 'u', 'kerberos': True})
    assert captured[0]['kerberos'] is True


def test_unknown_key_raises_and_does_not_connect(captured):
    with pytest.raises(IdaDataBaseError, match='bogus_key'):
        base.IdaDataBase({'host': 'h', 'user': 'u', 'password': 'p',
                          'bogus_key': 1})
    assert captured == []


def test_reconnect_dict_keeps_security_options(captured, tmp_path):
    db = base.IdaDataBase.__new__(base.IdaDataBase)
    _make({'host': 'h', 'user': 'u', 'password': 'p',
           'ssl_verify': 'full', 'local_data_dir': str(tmp_path)})
    # the stored reconnect dict is what __init__ passed to connect
    try:
        base.IdaDataBase.__init__(db, {'host': 'h', 'user': 'u',
                                       'password': 'p', 'ssl_verify': 'full',
                                       'local_data_dir': str(tmp_path)})
    except (IdaDataBaseError, RuntimeError):
        pass
    assert db._connection_string == captured[-1]
    assert db._connection_string['ssl'] == {'ssl_verify': 'full'}
    assert db._connection_string['local_data_dir'] == str(tmp_path)
