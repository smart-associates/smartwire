# Static version stub for the Smart Associates internal build.
# Modified by Smart Associates (2026) — see README-SMART.md for the change log.
#
# Upstream generates this file with versioneer from git tags; the stub
# versions the internal build explicitly here and in setup.py — keep both
# in sync. The base segment MUST track the fork point: this build is IBM
# master commit 76434bb (10 Jul 2026), which is v1.17.6 plus IBM's later
# housekeeping commits. (An earlier stub said 1.17.2 while the base was
# already 1.17.6 — the mislabel read as "four releases behind" and set off
# a needless CVE scare. Reconcile this string against `git merge-base`
# whenever the fork is rebased.)

version = "1.17.6+smart.66"


def get_versions():
    """Match the versioneer API that smartwire/__init__.py consumes."""
    return {"version": version, "full-revisionid": None,
            "dirty": False, "error": None}
