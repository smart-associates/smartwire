# Static version stub for the Smart Associates internal build.
# Modified by Smart Associates (2026) — see README-SMART.md for the change log.
#
# Upstream generates this file with versioneer from git tags; the stub
# versions the build explicitly here. The fork point: this build is IBM
# master commit 76434bb (10 Jul 2026), which is v1.17.6 plus IBM's later
# housekeeping commits. (An earlier stub said 1.17.2 while the base was
# already 1.17.6 — the mislabel read as "four releases behind" and set off
# a needless CVE scare. Reconcile the IBM base named in PYPI.md against
# `git merge-base` whenever the fork is rebased.)

# Since 0.2.12 (#941) the version is the SmartWire release number, the same
# for every SmartWire Python package on PyPI. PyPI refuses a local version
# such as "+smart.69", and the owner chose our own numbers over ".postN". The
# IBM base (nzpy 1.17.6) is named in the package description instead.
# setup.py reads this line, so this file is the one place to change it.
version = "0.2.12"


def get_versions():
    """Match the versioneer API that smartwire/__init__.py consumes."""
    return {"version": version, "full-revisionid": None,
            "dirty": False, "error": None}
