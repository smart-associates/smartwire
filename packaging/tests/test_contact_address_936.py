"""Issue #936: the only SmartWire contact address is smartwire-support@smart.associates.

The deb Maintainer and the rpm changelog name a contact address. They must
not name the old company address, or users write to a mailbox that nobody
owns for SmartWire.
"""
import os

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir, os.pardir))
OLD = "info@smart-associates" + ".biz"  # built from parts: the gate must not see a literal
NEW = "smartwire-support@smart.associates"
FILES = [
    "packaging/templates/deb-control.j2",
    "packaging/templates/rpm.spec.j2",
    "smartwire-drivers/README.md",
    "smartwire-drivers/ibm-community-post.md",
]


def _read(rel):
    with open(os.path.join(ROOT, rel), encoding="utf-8") as fh:
        return fh.read()


def test_no_old_contact_address_in_shared_files():
    for rel in FILES:
        assert OLD not in _read(rel), rel


def test_deb_and_rpm_templates_use_support_address():
    assert "Maintainer: Smart Associates Limited <%s>" % NEW in _read(FILES[0])
    assert "<%s>" % NEW in _read(FILES[1])


def test_no_old_contact_address_in_four_driver_directories():
    """Part 2: arrow, singer, airbyte and python-async (blog, mailto, pyproject)."""
    for name in ("arrow", "singer", "airbyte", "python-async"):
        top = os.path.join(ROOT, "smartwire-drivers", "smartwire-" + name)
        for dirpath, dirs, files in os.walk(top):
            dirs[:] = [d for d in dirs if d not in (".git", "node_modules", "__pycache__")]
            for f in files:
                if f.endswith((".md", ".html", ".toml", ".py", ".json", ".txt")):
                    path = os.path.join(dirpath, f)
                    with open(path, encoding="utf-8", errors="replace") as fh:
                        assert OLD not in fh.read(), path
