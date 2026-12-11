#!/usr/bin/env python3
"""Build the SmartWire DBeaver update-site archive (Issue #1042).

The script makes three things, with the Python standard library only:

1. the OSGi bundle  plugins/biz.smartassociates.smartwire.dbeaver_<V>.jar
   (MANIFEST.MF, plugin.xml, icons, licence);
2. the Eclipse feature  features/biz.smartassociates.smartwire.dbeaver_<V>.jar;
3. a p2 repository archive  smartwire-dbeaver-<V>.zip  with content.xml,
   artifacts.xml and p2.index at the root. DBeaver installs it through
   Help > Install New Software > Add > Archive.

The script writes the p2 metadata itself, so the build needs no Eclipse,
no Maven and no network. Two builds from the same commit and qualifier
with the same Python version give the same bytes (fixed zip times, fixed
entry order, fixed zip attributes). Other zlib versions can compress to
other bytes.

<V> is the driver version from smartwire-drivers/smartwire-jdbc/pom.xml plus
a qualifier. The default qualifier is "v" + the UTC commit time of HEAD,
to the second (vYYYYMMDDHHMMSS).

Usage:
    python3 packaging/dbeaver-plugin/build_dbeaver_plugin.py [--out DIR] [--qualifier Q]
"""
import argparse
import datetime
import hashlib
import io
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile
from xml.sax.saxutils import escape, quoteattr

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
POM = os.path.join(REPO, "smartwire-drivers", "smartwire-jdbc", "pom.xml")
ICON_DIR = os.path.join(REPO, "docs", "dbeaver", "icons")
LICENSE = os.path.join(REPO, "LICENSE")
PLUGIN_XML = os.path.join(HERE, "bundle", "plugin.xml")

BUNDLE_ID = "biz.smartassociates.smartwire.dbeaver"
FEATURE_ID = BUNDLE_ID
CATEGORY_ID = "biz.smartassociates.smartwire.category"
VENDOR = "Smart Associates"
LABEL = "SmartWire (Netezza)"
DESCRIPTION = "SmartWire JDBC driver for IBM Netezza"
WEB_URL = "https://github.com/smart-associates/smartwire"
LICENSE_URL = "https://github.com/smart-associates/smartwire/blob/main/LICENSE"
ICONS = ("smartwire_icon.png", "smartwire_icon@2x.png", "smartwire_icon_big.png")

# DBeaver bundles that this bundle needs at run time. The generic bundle
# holds the provider class. The netezza bundle registers the "netezza" SQL
# dialect and meta model that plugin.xml names: without it, DBeaver falls
# back to the basic dialect with no error, so the install must fail instead.
REQUIRED_BUNDLES = (
    "org.jkiss.dbeaver.model",
    "org.jkiss.dbeaver.ext.generic",
    "org.jkiss.dbeaver.ext.netezza",
)


def driver_version():
    """Return the driver version from the JDBC pom (the single source)."""
    ns = {"m": "http://maven.apache.org/POM/4.0.0"}
    root = ET.parse(POM).getroot()
    version = root.find("m:version", ns)
    if version is None or not version.text:
        raise SystemExit("no <version> in %s" % POM)
    text = version.text.strip()
    # An OSGi version is major.minor.micro.qualifier with numeric parts.
    # A Maven -SNAPSHOT or any other suffix would give a bad bundle version
    # and an archive that points at a driver that is not on Maven Central.
    if not re.fullmatch(r"\d+\.\d+\.\d+", text):
        raise SystemExit("pom version %r is not a release version (major.minor.micro)" % text)
    return text


def commit_epoch():
    """Return the commit time of HEAD, or SOURCE_DATE_EPOCH if it is set."""
    if os.environ.get("SOURCE_DATE_EPOCH"):
        return int(os.environ["SOURCE_DATE_EPOCH"])
    out = subprocess.run(["git", "log", "-1", "--format=%ct"], cwd=REPO,
                         capture_output=True, text=True, check=True).stdout
    return int(out.strip())


def manifest_lines(headers):
    """Write MANIFEST.MF text. A line holds at most 72 bytes (JAR spec)."""
    out = []
    for key, value in headers:
        line = ("%s: %s" % (key, value)).encode("utf-8")
        first = True
        while line:
            limit = 72 if first else 71
            chunk, line = line[:limit], line[limit:]
            out.append((b"" if first else b" ") + chunk)
            first = False
    return b"\r\n".join(out) + b"\r\n\r\n"


def bundle_manifest(version):
    return manifest_lines([
        ("Manifest-Version", "1.0"),
        ("Bundle-ManifestVersion", "2"),
        ("Bundle-Name", "SmartWire (Netezza) driver entry for DBeaver"),
        # singleton:=true is necessary: the extension registry ignores
        # plugin.xml contributions from a bundle that is not a singleton.
        ("Bundle-SymbolicName", BUNDLE_ID + ";singleton:=true"),
        ("Bundle-Version", version),
        ("Bundle-Vendor", VENDOR),
        ("Require-Bundle", ",".join(REQUIRED_BUNDLES)),
        ("Bundle-ActivationPolicy", "lazy"),
        ("Automatic-Module-Name", BUNDLE_ID),
    ])


def feature_xml(version):
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<feature id=%s label=%s version=%s provider-name=%s>\n'
        '   <description url=%s>%s.</description>\n'
        '   <copyright>Copyright 2026 Smart Associates Limited.</copyright>\n'
        '   <license url=%s>%s</license>\n'
        '   <requires>\n%s'
        '   </requires>\n'
        '   <plugin id=%s version=%s download-size="0" install-size="0" unpack="false"/>\n'
        '</feature>\n'
    ) % (quoteattr(FEATURE_ID), quoteattr(LABEL), quoteattr(version), quoteattr(VENDOR),
         quoteattr(WEB_URL), escape(DESCRIPTION),
         quoteattr(LICENSE_URL), escape(read_text(LICENSE)),
         "".join('      <import plugin=%s/>\n' % quoteattr(b) for b in REQUIRED_BUNDLES),
         quoteattr(BUNDLE_ID), quoteattr(version))


def read_text(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def read_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def make_zip(entries, date_time):
    """Return zip bytes. entries is a list of (name, bytes), kept in order."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for name, data in entries:
            info = zipfile.ZipInfo(name, date_time=date_time)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            # Unix as the "made by" system on every platform, so the header
            # bytes do not change with the build host.
            info.create_system = 3
            zf.writestr(info, data)
    return buf.getvalue()


def bundle_jar(version, date_time):
    # MANIFEST.MF must be the first entry for JarInputStream readers.
    entries = [("META-INF/MANIFEST.MF", bundle_manifest(version)),
               ("plugin.xml", read_bytes(PLUGIN_XML)),
               ("LICENSE.txt", read_bytes(LICENSE))]
    for icon in ICONS:
        entries.append(("icons/" + icon, read_bytes(os.path.join(ICON_DIR, icon))))
    return make_zip(entries, date_time)


def feature_jar(version, date_time):
    return make_zip([("feature.xml", feature_xml(version).encode("utf-8"))], date_time)


def _props(pairs, indent):
    pad = " " * indent
    body = "".join("%s  <property name=%s value=%s/>\n" % (pad, quoteattr(k), quoteattr(v))
                   for k, v in pairs)
    return "%s<properties size='%d'>\n%s%s</properties>\n" % (pad, len(pairs), body, pad)


def content_xml(version, timestamp_ms):
    """Write the p2 metadata repository.

    The units follow the output of the Eclipse p2 publisher application
    (FeaturesAndBundlesPublisher, p2.publisher.eclipse 1.6.1000 in DBeaver
    26.3) for the same feature and bundle, plus one category unit.
    """
    exact = "[%s,%s]" % (version, version)
    licence = escape(read_text(LICENSE))
    # The feature group repeats the <import> lines of feature.xml, as the
    # p2 publisher (FeaturesAndBundlesPublisher) writes them.
    group_imports = "".join(
        "        <required namespace='org.eclipse.equinox.p2.iu' name='%s' range='0.0.0'>\n"
        "          <filter>(!(org.eclipse.equinox.p2.exclude.import=true))</filter>\n"
        "        </required>\n" % b for b in REQUIRED_BUNDLES)
    # The p2 publisher writes this manifest instruction for every bundle
    # unit. DBeaver 26.3.0 has the same form in its own profile, for example
    # for org.jkiss.dbeaver.ext.netezza: Bundle-SymbolicName and Bundle-Version.
    manifest_instruction = "Bundle-SymbolicName: %s;singleton:=true&#xA;Bundle-Version: %s" % (
        BUNDLE_ID, version)
    bundle_reqs = "".join(
        "        <required namespace='osgi.bundle' name='%s' range='0.0.0'/>\n" % b
        for b in REQUIRED_BUNDLES)
    units = []
    units.append(
        "    <unit id='%(b)s' version='%(v)s' singleton='true'>\n"
        "      <update id='%(b)s' range='[0.0.0,%(v)s)' severity='0'/>\n"
        "%(props)s"
        "      <provides size='4'>\n"
        "        <provided namespace='org.eclipse.equinox.p2.iu' name='%(b)s' version='%(v)s'/>\n"
        "        <provided namespace='osgi.bundle' name='%(b)s' version='%(v)s'/>\n"
        "        <provided namespace='osgi.identity' name='%(b)s' version='%(v)s'>\n"
        "          <properties size='1'>\n"
        "            <property name='type' value='osgi.bundle'/>\n"
        "          </properties>\n"
        "        </provided>\n"
        "        <provided namespace='org.eclipse.equinox.p2.eclipse.type' name='bundle' version='1.0.0'/>\n"
        "      </provides>\n"
        "      <requires size='%(nreq)d'>\n%(reqs)s      </requires>\n"
        "      <artifacts size='1'>\n"
        "        <artifact classifier='osgi.bundle' id='%(b)s' version='%(v)s'/>\n"
        "      </artifacts>\n"
        "      <touchpoint id='org.eclipse.equinox.p2.osgi' version='1.0.0'/>\n"
        "      <touchpointData size='1'>\n"
        "        <instructions size='1'>\n"
        "          <instruction key='manifest'>%(manifest)s</instruction>\n"
        "        </instructions>\n"
        "      </touchpointData>\n"
        "    </unit>\n" % {
            "b": BUNDLE_ID, "v": version, "reqs": bundle_reqs, "nreq": len(REQUIRED_BUNDLES),
            "manifest": manifest_instruction,
            "props": _props([("org.eclipse.equinox.p2.name",
                              "SmartWire (Netezza) driver entry for DBeaver"),
                             ("org.eclipse.equinox.p2.provider", VENDOR)], 6)})
    units.append(
        "    <unit id='%(f)s.feature.jar' version='%(v)s'>\n"
        "%(props)s"
        "      <provides size='3'>\n"
        "        <provided namespace='org.eclipse.equinox.p2.iu' name='%(f)s.feature.jar' version='%(v)s'/>\n"
        "        <provided namespace='org.eclipse.equinox.p2.eclipse.type' name='feature' version='1.0.0'/>\n"
        "        <provided namespace='org.eclipse.update.feature' name='%(f)s' version='%(v)s'/>\n"
        "      </provides>\n"
        "      <filter>(org.eclipse.update.install.features=true)</filter>\n"
        "      <artifacts size='1'>\n"
        "        <artifact classifier='org.eclipse.update.feature' id='%(f)s' version='%(v)s'/>\n"
        "      </artifacts>\n"
        "      <touchpoint id='org.eclipse.equinox.p2.osgi' version='1.0.0'/>\n"
        "      <touchpointData size='1'>\n"
        "        <instructions size='1'>\n"
        "          <instruction key='zipped'>true</instruction>\n"
        "        </instructions>\n"
        "      </touchpointData>\n"
        "    </unit>\n" % {
            "f": FEATURE_ID, "v": version,
            "props": _props([("org.eclipse.equinox.p2.name", LABEL),
                             ("org.eclipse.equinox.p2.provider", VENDOR)], 6)})
    units.append(
        "    <unit id='%(f)s.feature.group' version='%(v)s' singleton='false'>\n"
        "      <update id='%(f)s.feature.group' range='[0.0.0,%(v)s)' severity='0'/>\n"
        "%(props)s"
        "      <provides size='1'>\n"
        "        <provided namespace='org.eclipse.equinox.p2.iu' name='%(f)s.feature.group' version='%(v)s'/>\n"
        "      </provides>\n"
        "      <requires size='%(ngreq)d'>\n%(imports)s"
        "        <required namespace='org.eclipse.equinox.p2.iu' name='%(b)s' range='%(x)s'/>\n"
        "        <required namespace='org.eclipse.equinox.p2.iu' name='%(f)s.feature.jar' range='%(x)s'>\n"
        "          <filter>(org.eclipse.update.install.features=true)</filter>\n"
        "        </required>\n"
        "      </requires>\n"
        "      <touchpoint id='null' version='0.0.0'/>\n"
        "      <licenses size='1'>\n"
        "        <license uri=%(lu)s url=%(lu)s>%(lic)s</license>\n"
        "      </licenses>\n"
        "      <copyright>Copyright 2026 Smart Associates Limited.</copyright>\n"
        "    </unit>\n" % {
            "f": FEATURE_ID, "b": BUNDLE_ID, "v": version, "x": exact,
            "imports": group_imports, "ngreq": len(REQUIRED_BUNDLES) + 2,
            "lu": quoteattr(LICENSE_URL), "lic": licence,
            "props": _props([("org.eclipse.equinox.p2.name", LABEL),
                             ("org.eclipse.equinox.p2.description", DESCRIPTION + "."),
                             ("org.eclipse.equinox.p2.description.url", WEB_URL),
                             ("org.eclipse.equinox.p2.provider", VENDOR),
                             ("org.eclipse.equinox.p2.type.group", "true")], 6)})
    # The Install New Software dialog groups items by category by default.
    # Without a category unit, the dialog shows an empty list.
    units.append(
        "    <unit id='%(c)s' version='%(v)s'>\n"
        "%(props)s"
        "      <provides size='1'>\n"
        "        <provided namespace='org.eclipse.equinox.p2.iu' name='%(c)s' version='%(v)s'/>\n"
        "      </provides>\n"
        "      <requires size='1'>\n"
        "        <required namespace='org.eclipse.equinox.p2.iu' name='%(f)s.feature.group' range='%(x)s'/>\n"
        "      </requires>\n"
        "      <touchpoint id='null' version='0.0.0'/>\n"
        "    </unit>\n" % {
            "c": CATEGORY_ID, "f": FEATURE_ID, "v": version, "x": exact,
            "props": _props([("org.eclipse.equinox.p2.name", "SmartWire"),
                             ("org.eclipse.equinox.p2.description", DESCRIPTION + "."),
                             ("org.eclipse.equinox.p2.type.category", "true")], 6)})
    return (
        "<?xml version='1.0' encoding='UTF-8'?>\n"
        "<?metadataRepository version='1.2.0'?>\n"
        "<repository name='SmartWire for DBeaver' "
        "type='org.eclipse.equinox.internal.p2.metadata.repository.LocalMetadataRepository' version='1'>\n"
        "%s"
        "  <units size='%d'>\n%s  </units>\n"
        "</repository>\n"
    ) % (_props([("p2.timestamp", str(timestamp_ms)), ("p2.compressed", "false")], 2),
         len(units), "".join(units))


def artifacts_xml(version, timestamp_ms, artifacts):
    """Write the p2 artifact repository. artifacts: (classifier, id, bytes)."""
    rows = []
    for classifier, art_id, data in artifacts:
        rows.append(
            "    <artifact classifier='%s' id='%s' version='%s'>\n%s    </artifact>\n" % (
                classifier, art_id, version,
                _props([("artifact.size", str(len(data))),
                        ("download.size", str(len(data))),
                        ("download.checksum.sha-256", hashlib.sha256(data).hexdigest()),
                        ("artifact.checksum.sha-256", hashlib.sha256(data).hexdigest())], 6)))
    return (
        "<?xml version='1.0' encoding='UTF-8'?>\n"
        "<?artifactRepository version='1.1.0'?>\n"
        "<repository name='SmartWire for DBeaver' "
        "type='org.eclipse.equinox.p2.artifact.repository.simpleRepository' version='1'>\n"
        "%s"
        "  <mappings size='3'>\n"
        "    <rule filter='(&amp; (classifier=osgi.bundle))' output='${repoUrl}/plugins/${id}_${version}.jar'/>\n"
        "    <rule filter='(&amp; (classifier=binary))' output='${repoUrl}/binary/${id}_${version}'/>\n"
        "    <rule filter='(&amp; (classifier=org.eclipse.update.feature))' output='${repoUrl}/features/${id}_${version}.jar'/>\n"
        "  </mappings>\n"
        "  <artifacts size='%d'>\n%s  </artifacts>\n"
        "</repository>\n"
    ) % (_props([("p2.timestamp", str(timestamp_ms)), ("p2.compressed", "false")], 2),
         len(rows), "".join(rows))


P2_INDEX = (b"version=1\n"
            b"metadata.repository.factory.order=content.xml,\\!\n"
            b"artifact.repository.factory.order=artifacts.xml,\\!\n")


def build(out_dir, qualifier=None):
    """Build the archive into out_dir and return its path."""
    epoch = commit_epoch()
    stamp = datetime.datetime.fromtimestamp(epoch, tz=datetime.timezone.utc)
    if qualifier is None:
        qualifier = stamp.strftime("v%Y%m%d%H%M%S")
    version = "%s.%s" % (driver_version(), qualifier)
    # Zip times cannot be earlier than 1980; the commit time always is later.
    date_time = stamp.timetuple()[:6]
    timestamp_ms = epoch * 1000

    bundle = bundle_jar(version, date_time)
    feature = feature_jar(version, date_time)
    entries = [
        ("artifacts.xml", artifacts_xml(version, timestamp_ms, [
            ("osgi.bundle", BUNDLE_ID, bundle),
            ("org.eclipse.update.feature", FEATURE_ID, feature)]).encode("utf-8")),
        ("content.xml", content_xml(version, timestamp_ms).encode("utf-8")),
        ("features/%s_%s.jar" % (FEATURE_ID, version), feature),
        ("p2.index", P2_INDEX),
        ("plugins/%s_%s.jar" % (BUNDLE_ID, version), bundle),
    ]
    os.makedirs(out_dir, exist_ok=True)
    path = os.path.join(out_dir, "smartwire-dbeaver-%s.zip" % version)
    with open(path, "wb") as handle:
        handle.write(make_zip(entries, date_time))
    return path


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", default=os.path.join(HERE, "build"),
                        help="output folder (default: packaging/dbeaver-plugin/build)")
    parser.add_argument("--qualifier", help="version qualifier (default: v<UTC commit time to the second>)")
    args = parser.parse_args(argv)
    path = build(args.out, args.qualifier)
    data = read_bytes(path)
    print("%s  %d bytes  sha256 %s" % (path, len(data), hashlib.sha256(data).hexdigest()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
