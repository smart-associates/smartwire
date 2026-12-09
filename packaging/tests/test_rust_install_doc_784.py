"""Issue #784: libsmartwire_rs is a cdylib with no exported C symbols, so the
Rust INSTALL.md must not tell users to link it."""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
DOC = os.path.join(HERE, "..", "..", "smartwire-drivers", "smartwire-rust", "INSTALL.md")


def _doc():
    with open(DOC, encoding="utf-8") as fh:
        return fh.read()


def test_doc_does_not_tell_users_to_link_the_library():
    assert "RUSTFLAGS" not in _doc()


def test_doc_states_the_library_exports_no_symbols():
    assert "exports no C symbols" in _doc()


def test_first_query_uses_a_source_dependency():
    assert 'smartwire = { path =' in _doc()
