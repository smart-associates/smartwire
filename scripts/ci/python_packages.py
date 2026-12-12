#!/usr/bin/env python3
"""Check the SmartWire Python packages before CI passes and before PyPI (#941).

One table (PACKAGES) names the four PyPI packages, their source folder and
their GitHub environment. ci.yml and pypi-publish.yml both use this script,
so the two workflows apply the same rules.

Usage:

    python_packages.py sources
        Print the source folder of each package, one per line.
    python_packages.py build OUT_DIR
        Build the sdist and the wheel (from the sdist) of each package into
        OUT_DIR, byte-reproducibly: SOURCE_DATE_EPOCH is the commit time of
        HEAD (or the value already set), the sdist is written again with
        no time, owner or umask in it, and the wheel is built from it. Two
        builds of one commit give the same bytes, so a re-run of the
        publish workflow uploads the same files (#941).
    python_packages.py same DIR_A DIR_B
        Check that two builds hold the same files with the same bytes.
    python_packages.py check DIST_DIR [--tag TAG] [--sdist]
        Check the built wheels (and with --sdist the sdists) in DIST_DIR:
        one version for all packages, a plain release number, the PyPI
        metadata rules, and with --tag that TAG is "py-v<version>".
    python_packages.py match DIST_DIR
        Check that every committed wheel under smartwire-drivers/*/wheels/
        has the same code and Requires-Dist as its rebuild in DIST_DIR.
    python_packages.py urls DIST_DIR
        Fetch every URL of the built wheels' metadata and print its HTTP
        status. This needs the network: run it by hand, not in CI.

Each command prints what it checked and exits 1 on any failure.
"""
import argparse
import glob
import gzip
import hashlib
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# The search terms of every SmartWire package (owner list, 2026-12-11).
KEYWORDS = ("netezza", "ibm-netezza", "nps", "netezza-performance-server",
            "puredata", "puredata-system-for-analytics", "ibm",
            "data-warehouse", "database", "driver", "dbapi", "pep-249", "sql",
            "kerberos", "tls")

# The four PyPI packages. "committed": the repository ships its wheel under
# <src>/../wheels/. "requires": a dependency rule (see _check_requires).
# "keywords": the package terms in addition to KEYWORDS. "environment": the
# GitHub environment that publishes it. PyPI accepts one trusted publisher
# (owner, repository, workflow, environment) for one project only, so each
# package has its own environment.
PACKAGES = [
    {"name": "smartwire",
     "src": "smartwire-drivers/smartwire-python/driver-src",
     "committed": True, "requires": None, "keywords": (),
     "environment": "pypi"},
    {"name": "smartwire-python",
     "src": "smartwire-drivers/smartwire-python/alias-src",
     "committed": False, "requires": "exact", "keywords": (),
     "environment": "pypi-python"},
    {"name": "smartwire-sqlalchemy",
     "src": "smartwire-drivers/smartwire-sqlalchemy/driver-src",
     "committed": True, "requires": "driver",
     "keywords": ("sqlalchemy", "sqlalchemy-dialect", "orm"),
     "environment": "pypi-sqlalchemy"},
    {"name": "smartwire-pyida",
     "src": "smartwire-drivers/smartwire-pyida/driver-src",
     "committed": True, "requires": "driver",
     "keywords": ("in-database-analytics", "ida", "pandas", "machine-learning"),
     "environment": "pypi-pyida"},
]
DRIVER = "smartwire"
# PyPI refuses a local version ("+smart.69"); the owner chose plain release
# numbers over ".postN" (2026-12-11). Pre-releases are not in use.
RELEASE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
EMAIL = "smartwire-support@smart.associates"
SOURCE_URL = "https://github.com/smart-associates/smartwire"
HOMEPAGE = "https://smart-associates.biz"
ISSUES_URL = SOURCE_URL + "/issues"
DOCS_PREFIX = SOURCE_URL + "/blob/main/"
PRODUCT_NAMES = ("IBM Netezza Performance Server (NPS)",
                 "IBM PureData System for Analytics")
DISCLAIMER = "Not affiliated with or endorsed by IBM."
# The upgrade from a wheel smartwire_python-1.17.6+smart.N in the wrong order
# removes the smartwire module while pip reports success
# (smartwire-drivers/smartwire-python/test/alias_upgrade_941_test.py). Every
# PyPI page must show the safe order and the recovery, and pin its own
# version: pip sorts X.Y.Z below 1.17.6+smart.N.
UPGRADE_COMMANDS = ("pip uninstall -y smartwire-python smartwire-sqlalchemy smartwire-pyida",
                    "pip install --force-reinstall --no-deps smartwire")
# A link in Markdown, or a bare URL. PyPI renders a relative link badly.
MD_LINK = re.compile(r"\]\(([^)\s]+)\)")
BARE_URL = re.compile(r"\b(?:https?|ftp)://[^\s)>\]`\"']+")


def wheel_prefix(name):
    """The file name prefix of a wheel or sdist of this distribution."""
    return re.sub(r"[-_.]+", "_", name).lower() + "-"


def _parse_metadata(text):
    """(headers as a list of (key, value), body) of a METADATA/PKG-INFO."""
    head, _, body = text.replace("\r\n", "\n").partition("\n\n")
    fields = []
    for line in head.split("\n"):
        if line[:1] in (" ", "\t") and fields:
            key, value = fields[-1]
            fields[-1] = (key, value + "\n" + line.strip())
        elif ":" in line:
            key, value = line.split(":", 1)
            fields.append((key.strip(), value.strip()))
    values = {}
    for key, value in fields:
        values.setdefault(key.lower(), []).append(value)
    description = values.get("description", [""])[0] + "\n" + body
    return values, description


def wheel_metadata(path):
    with zipfile.ZipFile(path) as z:
        meta = [n for n in z.namelist() if n.endswith(".dist-info/METADATA")]
        if len(meta) != 1:
            raise ValueError("%s: %d METADATA files" % (path, len(meta)))
        return _parse_metadata(z.read(meta[0]).decode("utf-8"))


def sdist_metadata(path):
    with tarfile.open(path) as t:
        info = [m for m in t.getmembers()
                if m.name.count("/") == 1 and m.name.endswith("/PKG-INFO")]
        if len(info) != 1:
            raise ValueError("%s: %d top-level PKG-INFO files" % (path, len(info)))
        return _parse_metadata(t.extractfile(info[0]).read().decode("utf-8"))


def _one(dist_dir, name, suffix):
    found = sorted(glob.glob(os.path.join(dist_dir, wheel_prefix(name) + "*" + suffix)))
    # "smartwire-" must not also match "smartwire_python-0.2.12...": the
    # part after the prefix must start with the version digit.
    found = [f for f in found
             if os.path.basename(f)[len(wheel_prefix(name)):][:1].isdigit()]
    return found


def _check_requires(pkg, version, requires, bad):
    names = {}
    for line in requires:
        req = line.split(";", 1)[0].strip()
        m = re.match(r"^([A-Za-z0-9][A-Za-z0-9._-]*)\s*(.*)$", req)
        if m:
            names.setdefault(m.group(1).lower().replace("_", "-"), []).append(
                m.group(2).replace(" ", "").strip("()"))
    if "smartwire-python" in names:
        bad.append("%s: depends on smartwire-python; depend on %s, the driver"
                   % (pkg["name"], DRIVER))
    if pkg["requires"] == "exact":
        want = ["==" + version]
        if sorted(names) != [DRIVER] or names[DRIVER] != want:
            bad.append("%s: Requires-Dist must be exactly %s==%s, got %s"
                       % (pkg["name"], DRIVER, version, requires))
    elif pkg["requires"] == "driver" and DRIVER not in names:
        bad.append("%s: no Requires-Dist on %s" % (pkg["name"], DRIVER))


def _first_paragraph(description):
    """The first paragraph of the long description that is not a heading."""
    for para in re.split(r"\n\s*\n", description.strip()):
        if para.strip() and not para.lstrip().startswith("#"):
            return " ".join(para.split())
    return ""


def _check_upgrade(name, version, description, bad):
    for cmd in UPGRADE_COMMANDS + ('pip install "%s==%s"' % (name, version),):
        if cmd not in description:
            bad.append("%s: the long description lacks the upgrade command %r"
                       % (name, cmd))


def _check_texts(name, meta, description, bad):
    summary = " ".join(meta.get("summary", [""])[0].split())
    first = _first_paragraph(description)
    for term in PRODUCT_NAMES:
        if term not in summary:
            bad.append("%s: the summary does not name %r" % (name, term))
        if term not in first:
            bad.append("%s: the first paragraph of the long description does "
                       "not name %r" % (name, term))
    if not " ".join(description.split()).endswith(DISCLAIMER):
        bad.append("%s: the long description must end with %r" % (name, DISCLAIMER))
    if meta.get("description-content-type", [""])[0].split(";")[0] != "text/markdown":
        bad.append("%s: Description-Content-Type must be text/markdown" % name)


def project_urls(meta):
    """{label: url} of the Project-URL fields."""
    out = {}
    for value in meta.get("project-url", []):
        label, _, url = value.partition(",")
        out[label.strip()] = url.strip()
    return out


def description_urls(description):
    """Every link target and bare URL in a long description."""
    found = MD_LINK.findall(description) + BARE_URL.findall(description)
    return sorted(set(u.rstrip(".,;:") for u in found))


def _check_urls(name, meta, description, bad):
    urls = project_urls(meta)
    want = {"Homepage": HOMEPAGE, "Source": SOURCE_URL, "Issues": ISSUES_URL}
    for label, url in sorted(want.items()):
        if urls.get(label) != url:
            bad.append("%s: Project-URL %s must be %s, got %r"
                       % (name, label, url, urls.get(label)))
    if not urls.get("Documentation", "").startswith(DOCS_PREFIX):
        bad.append("%s: Project-URL Documentation must be a README on GitHub "
                   "main (%s...), got %r" % (name, DOCS_PREFIX, urls.get("Documentation")))
    every = list(urls.values()) + meta.get("home-page", []) + description_urls(description)
    for url in every:
        if not url.startswith("https://"):
            bad.append("%s: URL %r is not an absolute https:// URL; PyPI "
                       "renders a relative link badly" % (name, url))


def _check_keywords(pkg, meta, bad):
    raw = ",".join(meta.get("keywords", []))
    got = {k.strip() for k in raw.split(",") if k.strip()}
    missing = [k for k in KEYWORDS + tuple(pkg["keywords"]) if k not in got]
    if missing:
        bad.append("%s: the keywords lack %s" % (pkg["name"], missing))


def _check_classifiers(name, meta, bad):
    # Imported here: only the check command needs it, and CI installs it.
    from trove_classifiers import classifiers as valid
    got = meta.get("classifier", [])
    for c in got:
        if c not in valid:
            bad.append("%s: %r is not a valid trove classifier" % (name, c))
    if meta.get("license-expression") and any(c.startswith("License ::") for c in got):
        bad.append("%s: a License classifier next to License-Expression "
                   "(PEP 639 forbids both)" % name)
    if not meta.get("license-expression"):
        bad.append("%s: no License-Expression (PEP 639)" % name)


def check(dist_dir, tag=None, sdist=False):
    bad = []
    versions = {}
    for pkg in PACKAGES:
        name = pkg["name"]
        wheels = _one(dist_dir, name, ".whl")
        if len(wheels) != 1:
            bad.append("%s: %d wheels in %s, want exactly 1" % (name, len(wheels), dist_dir))
            continue
        if "+" in os.path.basename(wheels[0]):
            bad.append("%s: local version in the file name" % wheels[0])
        meta, description = wheel_metadata(wheels[0])
        got_name = meta.get("name", [""])[0]
        if got_name.lower().replace("_", "-") != name:
            bad.append("%s: Name is %r, want %r" % (wheels[0], got_name, name))
        version = meta.get("version", [""])[0]
        versions[name] = version
        if not RELEASE.match(version):
            bad.append("%s: version %r is not a plain release number X.Y.Z "
                       "(PyPI refuses +local; no .postN by owner decision)"
                       % (name, version))
        if sdist:
            sdists = _one(dist_dir, name, ".tar.gz")
            if len(sdists) != 1:
                bad.append("%s: %d sdists in %s, want exactly 1" % (name, len(sdists), dist_dir))
            else:
                smeta, _ = sdist_metadata(sdists[0])
                if smeta.get("version", [""])[0] != version:
                    bad.append("%s: sdist version %s differs from wheel version %s"
                               % (name, smeta.get("version"), version))
        for field in ("author-email", "maintainer-email"):
            got = " ".join(meta.get(field, []))
            if EMAIL not in got:
                bad.append("%s: %s must be %s, got %r" % (name, field, EMAIL, got))
        _check_texts(name, meta, description, bad)
        _check_upgrade(name, version, description, bad)
        _check_urls(name, meta, description, bad)
        _check_keywords(pkg, meta, bad)
        _check_classifiers(name, meta, bad)
        _check_requires(pkg, version, meta.get("requires-dist", []), bad)
    if len(set(versions.values())) > 1:
        bad.append("the packages have different versions: %s" % versions)
    if tag is not None and versions:
        want = "py-v" + versions.get(DRIVER, "?")
        if tag != want:
            bad.append("tag %s does not match the package version: want %s" % (tag, want))
    return bad, versions


def match(dist_dir, root=REPO):
    """The committed wheels must have the code of their driver-src rebuild.

    The wheel under wheels/ is the artifact customers install; this is the
    gate against the stale-wheel failure mode (a fix present in the source
    but absent from what shipped). dist-info metadata is excluded (setuptools
    stamps its own version there); every code member must be byte-identical.
    """
    bad = []
    checked = 0
    # Each wheel can have copies in the wheels/ of other drivers that depend
    # on it (#12): every copy must be the rebuild too.
    shipped_all = sorted(glob.glob(os.path.join(root, "smartwire-drivers", "*",
                                                "wheels", "*.whl")))
    known = set()
    for pkg in PACKAGES:
        if not pkg["committed"]:
            continue
        prefix = wheel_prefix(pkg["name"])
        known.add(prefix)
        built_list = _one(dist_dir, pkg["name"], ".whl")
        if len(built_list) != 1:
            bad.append("%s: %d wheels built, want exactly 1" % (pkg["name"], len(built_list)))
            continue
        built = built_list[0]
        name = os.path.basename(built)
        copies = [w for w in shipped_all if os.path.basename(w).startswith(prefix)
                  and os.path.basename(w)[len(prefix):][:1].isdigit()]
        own = os.path.join(root, os.path.dirname(pkg["src"]), "wheels", name)
        if not os.path.exists(own):
            bad.append("%s: missing, the rebuild is %s" % (own, name))
        for shipped in copies:
            if os.path.basename(shipped) != name:
                bad.append("%s: stale copy, the rebuild is %s" % (shipped, name))
                continue
            checked += 1
            a, b = zipfile.ZipFile(built), zipfile.ZipFile(shipped)
            code = lambda z: {n for n in z.namelist() if ".dist-info/" not in n}
            if code(a) != code(b):
                bad.append("%s: member list differs from rebuild" % shipped)
                continue
            for n in sorted(code(a)):
                if (hashlib.sha256(a.read(n)).digest()
                        != hashlib.sha256(b.read(n)).digest()):
                    bad.append("%s: %s differs from driver-src rebuild" % (shipped, n))
            # #139: a pin change in pyproject.toml/setup.py changes only
            # dist-info, so compare the declared dependencies too.
            ra = sorted(wheel_metadata(built)[0].get("requires-dist", []))
            rb = sorted(wheel_metadata(shipped)[0].get("requires-dist", []))
            if ra != rb:
                bad.append("%s: Requires-Dist differs from rebuild: shipped %s, rebuilt %s"
                           % (shipped, sorted(set(rb) - set(ra)), sorted(set(ra) - set(rb))))
    # #941: a wheel of no committed package (for example a copy under the
    # old name smartwire_python-1.17.6+smart.N) is never compared above, so
    # it would stay behind in silence. Refuse it.
    for shipped in shipped_all:
        base = os.path.basename(shipped)
        if not any(base.startswith(p) and base[len(p):][:1].isdigit() for p in known):
            bad.append("%s: not the wheel of a committed package %s"
                       % (shipped, sorted(p["name"] for p in PACKAGES if p["committed"])))
    return bad, checked


def source_date_epoch(root=REPO):
    """SOURCE_DATE_EPOCH if set, else the commit time of HEAD."""
    value = os.environ.get("SOURCE_DATE_EPOCH")
    if not value:
        value = subprocess.check_output(
            ["git", "-C", root, "log", "-1", "--format=%ct", "HEAD"], text=True).strip()
    if not value.isdigit():
        raise ValueError("SOURCE_DATE_EPOCH %r is not a whole number of seconds" % value)
    return int(value)


def _scratch(src):
    """The build scratch of setuptools in a source folder."""
    return (glob.glob(os.path.join(src, "*.egg-info"))
            + [os.path.join(src, "build")])


def normalise_sdist(src_path, dst_path, epoch):
    """Write src_path again as dst_path with no time, owner or umask in it.

    setuptools stamps the build time on the files that it writes (PKG-INFO,
    setup.cfg, *.egg-info) and on the gzip header, and copies the owner and
    the mode of the checkout. Each member here gets mtime = epoch, owner
    root:root (0:0), mode 644 (755 for a folder or an executable file), and
    the members keep their order. The gzip header gets mtime = epoch and no
    file name.
    """
    out = io.BytesIO()
    with tarfile.open(src_path, "r:gz") as src, \
            tarfile.open(fileobj=out, mode="w", format=tarfile.PAX_FORMAT) as dst:
        for m in src.getmembers():
            data = src.extractfile(m) if m.isfile() else None
            m.mtime = epoch
            m.uid = m.gid = 0
            m.uname = m.gname = "root"
            m.mode = 0o755 if (m.isdir() or m.mode & 0o111) else 0o644
            m.pax_headers = {}
            dst.addfile(m, data)
    with open(dst_path, "wb") as f:
        with gzip.GzipFile(filename="", mode="wb", fileobj=f, mtime=epoch) as gz:
            gz.write(out.getvalue())


def build(out_dir, root=REPO, epoch=None):
    """Build every package into out_dir; one commit gives the same bytes.

    PyPI refuses a file name that it already has with other bytes, and a
    re-run of the publish workflow builds again. So the build must not depend
    on the time or on the checkout. The sdist is built, then normalised
    (normalise_sdist); the wheel is built from that sdist, and setuptools
    takes the wheel timestamps from SOURCE_DATE_EPOCH.
    """
    epoch = source_date_epoch(root) if epoch is None else epoch
    env = dict(os.environ, SOURCE_DATE_EPOCH=str(epoch))
    os.makedirs(out_dir, exist_ok=True)
    # The wheel records the mode of the files that the build writes
    # (dist-info), and the umask of the host sets that mode.
    old_umask = os.umask(0o022)
    try:
        _build_all(out_dir, root, epoch, env)
    finally:
        os.umask(old_umask)
    return epoch


def _build_all(out_dir, root, epoch, env):
    for pkg in PACKAGES:
        src = os.path.join(root, pkg["src"])
        for path in _scratch(src):  # a stale SOURCES.txt changes the sdist
            shutil.rmtree(path, ignore_errors=True)
        with tempfile.TemporaryDirectory() as tmp:
            try:
                subprocess.check_call([sys.executable, "-m", "build", "-q", "--sdist",
                                       "--outdir", os.path.join(tmp, "raw"), src], env=env)
            finally:
                for path in _scratch(src):
                    shutil.rmtree(path, ignore_errors=True)
            raw = glob.glob(os.path.join(tmp, "raw", "*.tar.gz"))
            if len(raw) != 1:
                raise RuntimeError("%s: %d sdists built, want 1" % (pkg["name"], len(raw)))
            sdist = os.path.join(out_dir, os.path.basename(raw[0]))
            normalise_sdist(raw[0], sdist, epoch)
            with tarfile.open(sdist) as t:
                top = t.getmembers()[0].name.split("/")[0]
                if hasattr(tarfile, "data_filter"):
                    t.extractall(os.path.join(tmp, "x"), filter="data")
                else:
                    t.extractall(os.path.join(tmp, "x"))
            # The umask of the build host must not reach the wheel: the
            # wheel records the file mode of each member.
            for dirpath, dirnames, filenames in os.walk(os.path.join(tmp, "x")):
                for name in dirnames:
                    os.chmod(os.path.join(dirpath, name), 0o755)
                for name in filenames:
                    path = os.path.join(dirpath, name)
                    os.chmod(path, 0o755 if os.stat(path).st_mode & 0o111 else 0o644)
            subprocess.check_call([sys.executable, "-m", "build", "-q", "--wheel",
                                   "--outdir", out_dir, os.path.join(tmp, "x", top)], env=env)


def same(dir_a, dir_b):
    """Differences between two build folders: file names and SHA-256."""
    def digests(d):
        out = {}
        for name in sorted(os.listdir(d)):
            with open(os.path.join(d, name), "rb") as f:
                out[name] = hashlib.sha256(f.read()).hexdigest()
        return out
    a, b = digests(dir_a), digests(dir_b)
    bad = ["%s: only in %s" % (n, dir_a) for n in sorted(set(a) - set(b))]
    bad += ["%s: only in %s" % (n, dir_b) for n in sorted(set(b) - set(a))]
    bad += ["%s: the bytes differ (%s, %s)" % (n, a[n][:12], b[n][:12])
            for n in sorted(set(a) & set(b)) if a[n] != b[n]]
    if not a:
        bad.append("%s: no files" % dir_a)
    return bad, len(a)


def url_status(dist_dir):
    """[(url, status or error text)] for every URL of the built wheels."""
    import urllib.error
    import urllib.request
    urls = set()
    for pkg in PACKAGES:
        for wheel in _one(dist_dir, pkg["name"], ".whl"):
            meta, description = wheel_metadata(wheel)
            urls.update(project_urls(meta).values())
            urls.update(description_urls(description))
    out = []
    for url in sorted(urls):
        probe = url
        # pypi.org answers a script with a "Client Challenge" page and status
        # 200, also for a project that does not exist. That 200 would read
        # as success, so a project page is checked through the JSON API.
        m = re.match(r"^https://pypi\.org/project/([^/]+)/?$", url)
        if m:
            probe = "https://pypi.org/pypi/%s/json" % m.group(1)
        req = urllib.request.Request(probe, headers={"User-Agent": "smartwire-ci-url-check"})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                out.append((url, r.status))
        except urllib.error.HTTPError as e:
            out.append((url, e.code))
        except Exception as e:  # report every failure, never skip a URL
            out.append((url, "%s: %s" % (type(e).__name__, e)))
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("sources")
    b = sub.add_parser("build")
    b.add_argument("out_dir")
    c = sub.add_parser("check")
    c.add_argument("dist_dir")
    c.add_argument("--tag")
    c.add_argument("--sdist", action="store_true")
    m = sub.add_parser("match")
    m.add_argument("dist_dir")
    sm = sub.add_parser("same")
    sm.add_argument("dir_a")
    sm.add_argument("dir_b")
    u = sub.add_parser("urls")
    u.add_argument("dist_dir")
    args = ap.parse_args(argv)
    if args.cmd == "sources":
        for pkg in PACKAGES:
            print(pkg["src"])
        return 0
    if args.cmd == "build":
        epoch = build(args.out_dir)
        print("built %d packages into %s with SOURCE_DATE_EPOCH=%d"
              % (len(PACKAGES), args.out_dir, epoch))
        return 0
    if args.cmd == "check":
        bad, versions = check(args.dist_dir, args.tag, args.sdist)
        if bad:
            print("PYTHON PACKAGE CHECK FAILED:\n  " + "\n  ".join(bad))
            return 1
        print("python packages: %s, metadata rules pass%s"
              % (", ".join("%s %s" % kv for kv in sorted(versions.items())),
                 ", tag %s matches" % args.tag if args.tag else ""))
        return 0
    if args.cmd == "same":
        bad, count = same(args.dir_a, args.dir_b)
        if bad:
            print("THE TWO BUILDS DIFFER:\n  " + "\n  ".join(bad))
            return 1
        print("the two builds are byte-identical (%d files)" % count)
        return 0
    if args.cmd == "urls":
        rows = url_status(args.dist_dir)
        for url, status in rows:
            print("%s %s" % (status, url))
        return 0 if rows and all(st == 200 for _, st in rows) else 1
    bad, checked = match(args.dist_dir)
    if bad:
        print("STALE WHEELS:\n  " + "\n  ".join(bad))
        return 1
    print("shipped wheels match their driver-src rebuild (%d copies)" % checked)
    return 0


if __name__ == "__main__":
    sys.exit(main())
