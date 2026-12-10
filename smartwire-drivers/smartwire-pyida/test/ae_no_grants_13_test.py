"""Issue #13: the ae client code must never grant EXECUTE, least of all to PUBLIC.

The Analytic Executable functions give code execution as root on the SPUs.
The only allowed grant target is the role PYIDA_AE_USERS, set by a DBA.
The client code runs no GRANT at all; this test keeps it that way.
"""
import pathlib
import re

AE = pathlib.Path(__file__).resolve().parent.parent / "driver-src" / "smartwire_pyida" / "ae"


def test_ae_code_runs_no_grant():
    for f in AE.glob("*.py"):
        text = f.read_text(encoding="utf-8")
        assert not re.search(r"\bGRANT\b", text, re.I), f.name
        assert not re.search(r"\bTO\s+PUBLIC\b", text, re.I), f.name


def test_readme_names_the_role_and_never_grants_public():
    readme = (AE.parents[2] / "README.md").read_text(encoding="utf-8")
    assert "TO PYIDA_AE_USERS" in readme
    assert not re.search(r"GRANT[^;\n]*TO\s+PUBLIC", readme, re.I)
