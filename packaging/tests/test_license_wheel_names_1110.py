"""LICENSE and NOTICE name the Python wheels that the repository ships
(review of PR #1110, N7).

A version raise renamed the committed wheels, but LICENSE and NOTICE still
named the old files. The licence texts must name the files a customer gets.
Run: python3 -m pytest -q packaging/tests/test_license_wheel_names_1110.py
"""
import glob
import os
import re
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
WHEELS = {
    # distribution file prefix -> the folder that ships it
    "smartwire": "smartwire-drivers/smartwire-python/wheels",
    "smartwire_sqlalchemy": "smartwire-drivers/smartwire-sqlalchemy/wheels",
    "smartwire_pyida": "smartwire-drivers/smartwire-pyida/wheels",
}


def _read(name):
    with open(os.path.join(ROOT, name), encoding="utf-8") as handle:
        return handle.read()


def _shipped(prefix, folder):
    found = glob.glob(os.path.join(ROOT, folder, "%s-*-py3-none-any.whl" % prefix))
    assert len(found) == 1, (prefix, found)
    return found[0]


def test_notice_names_the_shipped_wheels_and_licence_paths():
    notice = _read("NOTICE")
    for prefix, folder in WHEELS.items():
        path = _shipped(prefix, folder)
        name = os.path.basename(path)
        version = name.split("-")[1]
        assert "wheel `%s`" % name in notice, name
        licences = [n for n in zipfile.ZipFile(path).namelist()
                    if re.match(r"%s-%s\.dist-info/licenses/LICENSE" % (prefix, re.escape(version)), n)]
        assert licences, (name, "no licence file in the wheel")
        assert licences[0] in notice, (licences[0], "not named in NOTICE")
        # No other version of the same wheel is named.
        others = set(re.findall(r"\b%s-(\d+\.\d+\.\d+)" % prefix, notice)) - {version}
        assert not others, (prefix, others)


def test_license_names_the_shipped_wheels():
    text = _read("LICENSE")
    for prefix in ("smartwire", "smartwire_sqlalchemy"):
        name = os.path.basename(_shipped(prefix, WHEELS[prefix]))
        version = name.split("-")[1]
        assert "the wheel `%s-%s`" % (prefix, version) in text, (prefix, version)
        others = set(re.findall(r"`%s-(\d+\.\d+\.\d+)`" % prefix, text)) - {version}
        assert not others, (prefix, others)
