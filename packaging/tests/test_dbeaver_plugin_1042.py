"""Offline checks of the SmartWire DBeaver update-site archive (Issue #1042).

The test builds the archive from the repository files and checks what
DBeaver and the Eclipse p2 installer read:

- the p2 repository layout (content.xml, artifacts.xml, p2.index,
  features/, plugins/) that "Install New Software > Add > Archive" opens;
- the bundle manifest (singleton, version, required DBeaver bundles);
- the driver entry in plugin.xml (class, URL template, Maven Central
  library, Netezza dialect and meta model), and that it has no <replace>,
  so the built-in Netezza driver stays as it is;
- the icons (present, same bytes as docs/dbeaver/icons, correct sizes);
- the checksums in artifacts.xml, and a reproducible build.

The live proof (install into DBeaver CE, connect to both appliances) is in
the PR of Issue #1042. It needs DBeaver and the lab, so it is not part of CI.
"""
import hashlib
import importlib.util
import io
import os
import re
import struct
import zipfile

import pytest
from defusedxml import ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
BUILD_SCRIPT = os.path.join(REPO, "packaging", "dbeaver-plugin", "build_dbeaver_plugin.py")
ICON_DIR = os.path.join(REPO, "docs", "dbeaver", "icons")
BUNDLE_ID = "biz.smartassociates.smartwire.dbeaver"
QUALIFIER = "vTEST"
POM_NS = {"m": "http://maven.apache.org/POM/4.0.0"}


def _load_builder():
    spec = importlib.util.spec_from_file_location("build_dbeaver_plugin", BUILD_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _pom_version():
    root = ET.parse(os.path.join(REPO, "smartwire-drivers", "smartwire-jdbc", "pom.xml")).getroot()
    return root.find("m:version", POM_NS).text.strip()


@pytest.fixture(scope="module")
def built(tmp_path_factory):
    # A fixed epoch makes the build independent of the git history of the checkout.
    old = os.environ.get("SOURCE_DATE_EPOCH")
    os.environ["SOURCE_DATE_EPOCH"] = "1797000000"
    try:
        builder = _load_builder()
        out1 = tmp_path_factory.mktemp("build1")
        out2 = tmp_path_factory.mktemp("build2")
        path1 = builder.build(str(out1), QUALIFIER)
        path2 = builder.build(str(out2), QUALIFIER)
    finally:
        if old is None:
            os.environ.pop("SOURCE_DATE_EPOCH", None)
        else:
            os.environ["SOURCE_DATE_EPOCH"] = old
    with open(path1, "rb") as h1, open(path2, "rb") as h2:
        data1, data2 = h1.read(), h2.read()
    version = "%s.%s" % (_pom_version(), QUALIFIER)
    archive = zipfile.ZipFile(io.BytesIO(data1))
    bundle = zipfile.ZipFile(io.BytesIO(archive.read("plugins/%s_%s.jar" % (BUNDLE_ID, version))))
    feature = zipfile.ZipFile(io.BytesIO(archive.read("features/%s_%s.jar" % (BUNDLE_ID, version))))
    return {"path": path1, "data": data1, "data2": data2, "version": version,
            "archive": archive, "bundle": bundle, "feature": feature}


def _manifest(bundle):
    text = bundle.read("META-INF/MANIFEST.MF").decode("utf-8")
    # A continuation line starts with one space (JAR specification).
    text = text.replace("\r\n ", "").replace("\n ", "")
    headers = {}
    for line in text.splitlines():
        if ": " in line:
            key, value = line.split(": ", 1)
            headers[key] = value
    return headers


def _png_size(data):
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG file"
    return struct.unpack(">II", data[16:24])


def test_archive_has_the_p2_repository_layout(built):
    names = sorted(built["archive"].namelist())
    v = built["version"]
    assert names == sorted([
        "artifacts.xml", "content.xml", "p2.index",
        "features/%s_%s.jar" % (BUNDLE_ID, v),
        "plugins/%s_%s.jar" % (BUNDLE_ID, v),
    ])
    assert os.path.basename(built["path"]) == "smartwire-dbeaver-%s.zip" % v


def test_build_is_reproducible(built):
    assert built["data"] == built["data2"]


def test_version_follows_the_jdbc_driver_version(built):
    assert built["version"] == _pom_version() + "." + QUALIFIER
    assert re.match(r"^\d+\.\d+\.\d+\.", built["version"])


def test_bundle_manifest(built):
    headers = _manifest(built["bundle"])
    assert built["bundle"].namelist()[0] == "META-INF/MANIFEST.MF"
    assert headers["Bundle-ManifestVersion"] == "2"
    # Without singleton:=true, the extension registry ignores plugin.xml.
    assert headers["Bundle-SymbolicName"] == BUNDLE_ID + ";singleton:=true"
    assert headers["Bundle-Version"] == built["version"]
    required = [r.strip() for r in headers["Require-Bundle"].split(",")]
    assert required == ["org.jkiss.dbeaver.model", "org.jkiss.dbeaver.ext.generic",
                        "org.jkiss.dbeaver.ext.netezza"]
    for line in built["bundle"].read("META-INF/MANIFEST.MF").split(b"\r\n"):
        assert len(line) <= 72


def _plugin_xml(built):
    return built["bundle"].read("plugin.xml")


def test_plugin_xml_has_no_replace_of_the_builtin_driver(built):
    raw = _plugin_xml(built).decode("utf-8")
    root = ET.fromstring(raw.encode("utf-8"))
    assert root.findall(".//replace") == []
    assert "<replace" not in re.sub(r"<!--.*?-->", "", raw, flags=re.S)


def test_plugin_xml_driver_entry(built):
    root = ET.fromstring(_plugin_xml(built))
    ext = root.find("extension[@point='org.jkiss.dbeaver.dataSourceProvider']")
    assert ext is not None
    source = ext.find("datasource")
    # The provider id must not be "generic": the SmartWire installer writes a
    # custom driver "generic:smartwire" into drivers.xml, and the two must not clash.
    assert source.get("id") == "smartwire"
    assert source.get("parent") == "generic"
    assert source.get("class") == "org.jkiss.dbeaver.ext.generic.GenericDataSourceProviderBasic"
    assert source.get("dialect") == "netezza"
    assert source.get("label") == "SmartWire (Netezza)"
    drivers = source.findall("drivers/driver")
    assert len(drivers) == 1
    driver = drivers[0]
    assert driver.get("id") == "smartwire_jdbc"
    assert driver.get("label") == "SmartWire (Netezza)"
    assert driver.get("description") == "SmartWire JDBC driver for IBM Netezza"
    assert driver.get("class") == "biz.smartassociates.smartwire.jdbc.SmartWireDriver"
    assert driver.get("sampleURL") == "jdbc:smartwire://{host}:{port}/{database}"
    assert driver.get("defaultPort") == "5480"
    assert driver.get("allowsEmptyPassword") == "true"
    files = driver.findall("file")
    assert [(f.get("type"), f.get("path")) for f in files] == [
        ("jar", "maven:/biz.smart-associates:smartwire-jdbc:RELEASE")]
    params = {p.get("name"): p.get("value") for p in driver.findall("parameter")}
    assert params == {"meta-model": "netezza"}
    types = ext.findall("dataSourceType")
    assert [t.get("id") for t in types] == ["smartwire"]
    assert source.get("dataSourceType") == "smartwire"


def test_icons_are_present_and_match_the_docs_icons(built):
    root = ET.fromstring(_plugin_xml(built))
    referenced = set()
    for element in root.iter():
        for attr in ("icon", "iconBig"):
            if element.get(attr):
                referenced.add(element.get(attr))
    assert referenced == {"icons/smartwire_icon.png", "icons/smartwire_icon_big.png"}
    sizes = {"smartwire_icon.png": (16, 16), "smartwire_icon@2x.png": (32, 32),
             "smartwire_icon_big.png": (64, 64)}
    for name, size in sizes.items():
        data = built["bundle"].read("icons/" + name)
        with open(os.path.join(ICON_DIR, name), "rb") as handle:
            assert data == handle.read()
        assert _png_size(data) == size


def test_feature_lists_the_bundle(built):
    root = ET.fromstring(built["feature"].read("feature.xml"))
    assert root.get("id") == BUNDLE_ID
    assert root.get("version") == built["version"]
    assert root.get("label") == "SmartWire (Netezza)"
    plugins = root.findall("plugin")
    assert [(p.get("id"), p.get("version")) for p in plugins] == [(BUNDLE_ID, built["version"])]


def test_content_xml_units(built):
    root = ET.fromstring(built["archive"].read("content.xml"))
    units = {u.get("id"): u for u in root.find("units")}
    v = built["version"]
    group = units[BUNDLE_ID + ".feature.group"]
    props = {p.get("name"): p.get("value") for p in group.find("properties")}
    assert props["org.eclipse.equinox.p2.type.group"] == "true"
    assert props["org.eclipse.equinox.p2.name"] == "SmartWire (Netezza)"
    required = {r.get("name"): r.get("range") for r in group.find("requires")}
    assert required[BUNDLE_ID] == "[%s,%s]" % (v, v)
    assert required[BUNDLE_ID + ".feature.jar"] == "[%s,%s]" % (v, v)
    # "Group items by category" is on by default: without a category unit,
    # the Install New Software dialog shows an empty list.
    categories = [u for u in units.values()
                  if any(p.get("name") == "org.eclipse.equinox.p2.type.category"
                         and p.get("value") == "true" for p in u.iter("property"))]
    assert len(categories) == 1
    cat_req = [r.get("name") for r in categories[0].find("requires")]
    assert cat_req == [BUNDLE_ID + ".feature.group"]
    bundle = units[BUNDLE_ID]
    provided = {(p.get("namespace"), p.get("name")) for p in bundle.find("provides")}
    assert ("osgi.bundle", BUNDLE_ID) in provided
    bundle_reqs = {r.get("name") for r in bundle.find("requires")
                   if r.get("namespace") == "osgi.bundle"}
    assert bundle_reqs == {"org.jkiss.dbeaver.model", "org.jkiss.dbeaver.ext.generic",
                           "org.jkiss.dbeaver.ext.netezza"}
    assert root.find("units").get("size") == str(len(units))


def test_artifacts_xml_checksums_match_the_jars(built):
    root = ET.fromstring(built["archive"].read("artifacts.xml"))
    v = built["version"]
    paths = {"osgi.bundle": "plugins/%s_%s.jar" % (BUNDLE_ID, v),
             "org.eclipse.update.feature": "features/%s_%s.jar" % (BUNDLE_ID, v)}
    artifacts = root.find("artifacts")
    assert artifacts.get("size") == "2"
    for artifact in artifacts:
        assert artifact.get("id") == BUNDLE_ID and artifact.get("version") == v
        data = built["archive"].read(paths[artifact.get("classifier")])
        props = {p.get("name"): p.get("value") for p in artifact.find("properties")}
        assert props["download.size"] == str(len(data))
        assert props["download.checksum.sha-256"] == hashlib.sha256(data).hexdigest()


def test_p2_index_names_the_xml_repositories(built):
    text = built["archive"].read("p2.index").decode("ascii")
    assert "metadata.repository.factory.order=content.xml" in text
    assert "artifact.repository.factory.order=artifacts.xml" in text
