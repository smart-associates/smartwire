"""Offline: the upgrade from an old smartwire-python wheel (#941 review).

Before 0.2.12 the driver distribution was smartwire-python 1.17.6+smart.N.
From 0.2.12 the driver is the distribution smartwire, and smartwire-python
0.2.12 is an alias that depends on it. Both hold the files smartwire/*.

`pip install smartwire-python==0.2.12` over the old wheel installs smartwire
0.2.12 first and then uninstalls the old smartwire-python, whose RECORD
lists the same files: pip reports success, and `import smartwire` fails.
The PyPI pages and the READMEs document the safe order (uninstall the old
distributions first) and the recovery
(`pip install --force-reinstall --no-deps smartwire`). This test runs all
four cases in new virtual environments with no package index:

1. the hazard: pip succeeds, the import fails (if pip ever changes this,
   the test fails and the warning text must be checked again);
2. the documented recovery restores `import smartwire`;
3. the second hazard of the warning (install smartwire, then remove the old
   smartwire-python), and the recovery after it;
4. the documented safe order never breaks the import.

The old wheel is made from the new smartwire wheel: the same smartwire/*
files under the old dist-info name, with a RECORD that lists them, as the
real 1.17.6+smart.69 wheel has. --old-wheel uses a real old wheel instead.

Run: python3 test/alias_upgrade_941_test.py BUILD_DIR WHEELHOUSE [--old-wheel W]
BUILD_DIR holds the built smartwire and smartwire-python wheels;
WHEELHOUSE holds the wheels of scramp and looseversion (their dependencies).
"""
import argparse
import base64
import glob
import hashlib
import os
import subprocess
import sys
import tempfile
import zipfile

OLD = "1.17.6+smart.69"


def make_old_wheel(new_wheel, out_dir):
    """A smartwire_python-1.17.6+smart.69 wheel with the smartwire/* files."""
    di = "smartwire_python-%s.dist-info" % OLD
    path = os.path.join(out_dir, "smartwire_python-%s-py3-none-any.whl" % OLD)
    files = {}
    with zipfile.ZipFile(new_wheel) as z:
        for n in z.namelist():
            if n.startswith("smartwire/"):
                files[n] = z.read(n)
    files[di + "/METADATA"] = ("Metadata-Version: 2.1\nName: smartwire-python\n"
                               "Version: %s\nRequires-Dist: scramp>=1.4.5\n"
                               "Requires-Dist: looseversion==1.3.0\n\n" % OLD).encode()
    files[di + "/WHEEL"] = (b"Wheel-Version: 1.0\nGenerator: test\n"
                            b"Root-Is-Purelib: true\nTag: py3-none-any\n")
    files[di + "/top_level.txt"] = b"smartwire\n"
    record = []
    for n, data in files.items():
        digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
        record.append("%s,sha256=%s,%d" % (n, digest.decode(), len(data)))
    record.append(di + "/RECORD,,")
    files[di + "/RECORD"] = ("\n".join(record) + "\n").encode()
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for n, data in files.items():
            z.writestr(n, data)
    return path


class Env:
    def __init__(self, root, name, links):
        self.dir = os.path.join(root, name)
        subprocess.check_call([sys.executable, "-m", "venv", self.dir])
        self.py = os.path.join(self.dir, "bin", "python")
        self.links = links

    def pip(self, *args):
        cmd = [self.py, "-m", "pip", "--disable-pip-version-check", "--no-input"]
        cmd += list(args)
        if args[0] == "install":
            cmd += ["--no-index"] + ["--find-links=%s" % l for l in self.links]
        r = subprocess.run(cmd, capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr

    def imports(self):
        r = subprocess.run([self.py, "-I", "-c",
                            "import smartwire; print('smartwire', smartwire.__version__)"],
                           capture_output=True, text=True, cwd=self.dir)
        return r.returncode == 0, (r.stdout + r.stderr).strip().splitlines()[-1:]


def run(build_dir, wheelhouse, old_wheel=None):
    new = glob.glob(os.path.join(build_dir, "smartwire-[0-9]*.whl"))
    assert len(new) == 1, "want one smartwire wheel in %s, got %s" % (build_dir, new)
    assert glob.glob(os.path.join(build_dir, "smartwire_python-0*.whl")), \
        "no smartwire-python alias wheel in %s" % build_dir
    failures = []
    with tempfile.TemporaryDirectory() as tmp:
        old = old_wheel or make_old_wheel(new[0], tmp)
        links = [build_dir, wheelhouse]
        version = os.path.basename(new[0]).split("-")[1]

        # 1 and 2: the hazard, then the documented recovery.
        e = Env(tmp, "hazard", links)
        rc, out = e.pip("install", "--no-deps", old)
        assert rc == 0, out
        rc, out = e.pip("install", "scramp", "looseversion")
        assert rc == 0, out
        ok, text = e.imports()
        assert ok, "the old wheel does not import: %s" % text
        rc, out = e.pip("install", "smartwire-python==%s" % version)
        ok, text = e.imports()
        if rc != 0:
            failures.append("pip install smartwire-python==%s over the old wheel "
                            "failed (rc %d): %s" % (version, rc, out[-400:]))
        elif ok:
            failures.append("the hazard did not happen: import smartwire works "
                            "after the alias install over %s (%s). pip changed; "
                            "check the upgrade warning in PYPI.md" % (OLD, text))
        else:
            print("ok   hazard: pip succeeded (rc 0), then import smartwire failed: %s" % text)
        rc, out = e.pip("install", "--force-reinstall", "--no-deps", "smartwire")
        ok, text = e.imports()
        if rc != 0 or not ok or version not in " ".join(text):
            failures.append("the documented recovery did not restore import smartwire "
                            "(rc %d): %s %s" % (rc, text, out[-400:]))
        else:
            print("ok   recovery: pip install --force-reinstall --no-deps smartwire -> %s" % text)

        # 3: the second hazard of the warning: install smartwire, then
        # remove the old smartwire-python. The recovery repairs it too.
        e = Env(tmp, "hazard2", links)
        rc, out = e.pip("install", "--no-deps", old)
        assert rc == 0, out
        rc, out = e.pip("install", "smartwire==%s" % version)
        assert rc == 0, out
        rc, out = e.pip("uninstall", "-y", "smartwire-python")
        ok, text = e.imports()
        if rc != 0 or ok:
            failures.append("the second hazard did not happen (rc %d, import %s): pip "
                            "changed; check the upgrade warning in PYPI.md" % (rc, text))
        else:
            print("ok   hazard 2: install smartwire, uninstall the old "
                  "smartwire-python, then import smartwire failed: %s" % text)
        rc, out = e.pip("install", "--force-reinstall", "--no-deps", "smartwire")
        ok, text = e.imports()
        if rc != 0 or not ok or version not in " ".join(text):
            failures.append("the recovery did not repair hazard 2 (rc %d): %s" % (rc, text))
        else:
            print("ok   recovery after hazard 2 -> %s" % text)

        # 4: the documented safe order.
        e = Env(tmp, "safe", links)
        rc, out = e.pip("install", "--no-deps", old)
        assert rc == 0, out
        rc, out = e.pip("uninstall", "-y", "smartwire-python", "smartwire-sqlalchemy",
                        "smartwire-pyida")
        if rc != 0:
            failures.append("the documented uninstall failed (rc %d): %s" % (rc, out[-400:]))
        rc, out = e.pip("install", "smartwire-python==%s" % version)
        ok, text = e.imports()
        if rc != 0 or not ok or version not in " ".join(text):
            failures.append("the documented safe order broke import smartwire "
                            "(rc %d): %s %s" % (rc, text, out[-400:]))
        else:
            print("ok   safe order: uninstall the old distributions, then install -> %s" % text)
    return failures


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("build_dir")
    ap.add_argument("wheelhouse")
    ap.add_argument("--old-wheel")
    a = ap.parse_args()
    bad = run(os.path.abspath(a.build_dir), os.path.abspath(a.wheelhouse),
              a.old_wheel and os.path.abspath(a.old_wheel))
    if bad:
        print("FAIL\n  " + "\n  ".join(bad))
        sys.exit(1)
    print("all 4 alias upgrade cases passed")
