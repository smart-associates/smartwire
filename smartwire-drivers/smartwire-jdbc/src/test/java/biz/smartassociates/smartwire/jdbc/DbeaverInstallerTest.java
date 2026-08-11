package biz.smartassociates.smartwire.jdbc;

import org.w3c.dom.Document;
import org.w3c.dom.Element;
import org.w3c.dom.NodeList;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;

/**
 * Self-test for the DBeaver install/uninstall feature (issue #9), following
 * this project's existing convention of plain {@code main()}-based tests
 * (no JUnit dependency -- this driver ships with zero runtime dependencies
 * and the test tree mirrors that). Run:
 *   java -cp target/classes:target/test-classes biz.smartassociates.smartwire.jdbc.DbeaverInstallerTest
 */
public class DbeaverInstallerTest {

    private static int checks = 0;

    public static void main(String[] args) throws Exception {
        testWindowsStoreCandidateGlobbing();
        testWindowsStandaloneCandidate();
        testMacCandidate();
        testLinuxCandidate();
        testIsWithinHome();
        testUpsertIsIdempotentAndPreservesBundledNetezza();
        testRemoveLeavesNetezzaUntouched();
        testCreateEmptySkeletonMatchesRealShape();
        testMalformedXmlRaisesClearError();
        testWriteAndVerifyRoundTrips();
        testWriteAndVerifyRejectsEntryStateMismatch();
        testUrlTemplateMatchesDriverPrefix();
        System.out.println("[OK] DbeaverInstallerTest: " + checks + " checks passed");
    }

    private static void check(boolean cond, String msg) {
        checks++;
        if (!cond) throw new AssertionError("FAILED: " + msg);
    }

    // ---- DbeaverPaths: per-OS candidate selection --------------------------

    private static void testWindowsStoreCandidateGlobbing() throws IOException {
        Path tmp = Files.createTempDirectory("smartwire-win-store");
        Path localAppData = tmp.resolve("Local");
        Path pkg = localAppData.resolve("Packages").resolve("DBeaverCorp.DBeaverCE_abc123xyz");
        Files.createDirectories(pkg);
        // A sibling package that must NOT be picked up as ours.
        Files.createDirectories(localAppData.resolve("Packages").resolve("SomeOtherVendor.App_zzz"));

        List<Path> candidates = DbeaverPaths.candidates("Windows 11", Map.of("LOCALAPPDATA", localAppData.toString()), tmp);
        check(candidates.size() == 1, "expected exactly one Windows Store candidate, got " + candidates);
        check(candidates.get(0).toString().contains("DBeaverCorp.DBeaverCE_abc123xyz"),
                "candidate should be under the matched package dir: " + candidates.get(0));
        check(candidates.get(0).toString().endsWith(
                Path.of("LocalCache", "Roaming", "DBeaverData", "workspace6", ".metadata", ".config", "drivers.xml").toString()),
                "candidate should end with the documented workspace6 path: " + candidates.get(0));
        deleteRecursive(tmp);
    }

    private static void testWindowsStandaloneCandidate() {
        Path home = Path.of("/fake/home");
        List<Path> candidates = DbeaverPaths.candidates("Windows 10",
                Map.of("APPDATA", "C:\\Users\\test\\AppData\\Roaming"), home);
        check(candidates.stream().anyMatch(p -> p.toString().contains("DBeaverData")),
                "standalone Windows candidate should be present when APPDATA is set: " + candidates);
    }

    private static void testMacCandidate() {
        Path home = Path.of("/Users/test");
        List<Path> candidates = DbeaverPaths.candidates("Mac OS X", Map.of(), home);
        check(candidates.size() == 1, "expected exactly one macOS candidate, got " + candidates);
        check(candidates.get(0).equals(home.resolve("Library/DBeaverData/workspace6/.metadata/.config/drivers.xml")),
                "unexpected macOS candidate: " + candidates.get(0));
    }

    private static void testLinuxCandidate() {
        Path home = Path.of("/home/test");
        List<Path> candidates = DbeaverPaths.candidates("Linux", Map.of(), home);
        check(candidates.size() == 1, "expected exactly one Linux candidate, got " + candidates);
        check(candidates.get(0).equals(home.resolve(".local/share/DBeaverData/workspace6/.metadata/.config/drivers.xml")),
                "unexpected Linux candidate: " + candidates.get(0));
    }

    // ---- current-user-only boundary enforcement ----------------------------

    private static void testIsWithinHome() {
        Path home = Path.of("/home/alice").toAbsolutePath();
        check(DbeaverPaths.isWithinHome(home.resolve("x/y/drivers.xml"), home),
                "a path under home must be accepted");
        check(!DbeaverPaths.isWithinHome(Path.of("/home/bob/drivers.xml"), home),
                "a path under a DIFFERENT user's home must be refused");
        check(!DbeaverPaths.isWithinHome(Path.of("/etc/drivers.xml"), home),
                "a machine-wide path must be refused");
    }

    // ---- DriversXmlEditor: upsert / idempotency / preservation -------------

    private static Document parseString(String xml) throws Exception {
        Path tmp = Files.createTempFile("drivers", ".xml");
        Files.writeString(tmp, xml);
        try {
            return DriversXmlEditor.parse(tmp);
        } finally {
            Files.deleteIfExists(tmp);
        }
    }

    private static final String SAMPLE_WITH_NETEZZA =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
            "<drivers>\n" +
            "  <provider id=\"generic\">\n" +
            "    <driver id=\"netezza\" name=\"Netezza\" class=\"org.netezza.Driver\"\n" +
            "            url=\"jdbc:netezza://{host}:{port}/{database}\" port=\"5480\" custom=\"false\">\n" +
            "      <library type=\"jar\" path=\"/opt/dbeaver/drivers/nzjdbc.jar\"/>\n" +
            "    </driver>\n" +
            "  </provider>\n" +
            "</drivers>\n";

    private static void testUpsertIsIdempotentAndPreservesBundledNetezza() throws Exception {
        Document doc = parseString(SAMPLE_WITH_NETEZZA);

        boolean created1 = DriversXmlEditor.upsertSmartWireDriver(doc, "/opt/smartwire/smartwirejdbc.jar");
        check(created1, "first upsert should report creation");
        check(countDriverElements(doc, "smartwire") == 1, "exactly one smartwire entry after first upsert");
        check(countDriverElements(doc, "netezza") == 1, "bundled netezza entry must survive untouched");
        Element netezza = findDriver(doc, "netezza");
        check("org.netezza.Driver".equals(netezza.getAttribute("class")), "netezza class must be unchanged");
        check("false".equals(netezza.getAttribute("custom")), "netezza custom flag must be unchanged");
        check("jdbc:netezza://{host}:{port}/{database}".equals(netezza.getAttribute("url")),
                "netezza url template must be unchanged");

        // Second upsert with a DIFFERENT jar path -- must UPDATE in place, not duplicate.
        boolean created2 = DriversXmlEditor.upsertSmartWireDriver(doc, "/new/path/smartwirejdbc.jar");
        check(!created2, "second upsert should report update, not creation");
        check(countDriverElements(doc, "smartwire") == 1, "must still be exactly one smartwire entry (idempotent)");
        check(countDriverElements(doc, "netezza") == 1, "netezza entry must still be untouched after second upsert");

        Element sw = findDriver(doc, "smartwire");
        check("SmartWire".equals(sw.getAttribute("name")), "wrong driver name");
        check(DriversXmlEditor.DRIVER_CLASS.equals(sw.getAttribute("class")), "wrong driver class");
        check(("jdbc:smartwire://{host}:{port}/{database}").equals(sw.getAttribute("url")), "wrong url template");
        check("5480".equals(sw.getAttribute("port")), "wrong default port");
        check("true".equals(sw.getAttribute("custom")), "custom must be true -- protects DBeaver's own bundled entry from Reset to Defaults confusion");
        check("true".equals(sw.getAttribute("allowsEmptyPassword")), "allowsEmptyPassword must be true -- required for Kerberos to even be attempted");
        NodeList libs = sw.getElementsByTagName("library");
        check(libs.getLength() == 1, "must have exactly one library element after re-pointing");
        check("/new/path/smartwirejdbc.jar".equals(((Element) libs.item(0)).getAttribute("path")),
                "library path must be re-pointed to the latest jar location");
    }

    private static void testRemoveLeavesNetezzaUntouched() throws Exception {
        Document doc = parseString(SAMPLE_WITH_NETEZZA);
        DriversXmlEditor.upsertSmartWireDriver(doc, "/opt/smartwire/smartwirejdbc.jar");
        boolean removed = DriversXmlEditor.removeSmartWireDriver(doc);
        check(removed, "remove should report success when the entry exists");
        check(countDriverElements(doc, "smartwire") == 0, "smartwire entry must be gone");
        check(countDriverElements(doc, "netezza") == 1, "netezza entry must remain after uninstall");

        boolean removedAgain = DriversXmlEditor.removeSmartWireDriver(doc);
        check(!removedAgain, "removing a second time must report nothing-to-remove, not an error");
    }

    private static void testCreateEmptySkeletonMatchesRealShape() throws Exception {
        Document doc = DriversXmlEditor.createEmpty();
        check("drivers".equals(doc.getDocumentElement().getTagName()), "root element must be <drivers>");
        NodeList providers = doc.getElementsByTagName("provider");
        check(providers.getLength() == 1, "fresh skeleton must have exactly one <provider>");
        check("generic".equals(((Element) providers.item(0)).getAttribute("id")),
                "fresh skeleton's provider id must be 'generic' -- matches DBeaver's own documented shape");

        boolean created = DriversXmlEditor.upsertSmartWireDriver(doc, "/opt/smartwire/smartwirejdbc.jar");
        check(created, "upsert into a fresh skeleton should report creation");
        check(countDriverElements(doc, "smartwire") == 1, "fresh skeleton + upsert should yield one smartwire entry");
    }

    private static void testMalformedXmlRaisesClearError() throws Exception {
        Path tmp = Files.createTempFile("malformed-drivers", ".xml");
        Files.writeString(tmp, "<drivers><provider id=\"generic\"><driver id=\"netezza\"></drivers>");
        boolean threw = false;
        try {
            DriversXmlEditor.parse(tmp);
        } catch (Exception e) {
            threw = true;
        } finally {
            Files.deleteIfExists(tmp);
        }
        check(threw, "parsing malformed XML must raise, not silently return a partial/empty document");
    }

    private static void testWriteAndVerifyRoundTrips() throws Exception {
        Document doc = parseString(SAMPLE_WITH_NETEZZA);
        DriversXmlEditor.upsertSmartWireDriver(doc, "/opt/smartwire/smartwirejdbc.jar");
        Path out = Files.createTempFile("drivers-out", ".xml");
        Files.deleteIfExists(out); // writeAndVerify must create it fresh
        try {
            DriversXmlEditor.writeAndVerify(doc, out, /*expectSmartWireEntry=*/ true);
            check(Files.exists(out), "writeAndVerify must produce the target file");
            // Re-parsing again (independently of writeAndVerify's own internal
            // re-parse) proves the file on disk is genuinely well-formed, not
            // just that the in-memory transform succeeded.
            Document reparsed = DriversXmlEditor.parse(out);
            check(countDriverElements(reparsed, "smartwire") == 1, "round-tripped file must still have the smartwire entry");
            check(countDriverElements(reparsed, "netezza") == 1, "round-tripped file must still have the netezza entry");
        } finally {
            Files.deleteIfExists(out);
        }
    }

    private static void testWriteAndVerifyRejectsEntryStateMismatch() throws Exception {
        // Deliverable B's third check: the write must fail if the entry we
        // expect present/absent doesn't match what a re-parse of the ACTUAL
        // bytes shows -- guards against a writer that reports success while
        // producing output DBeaver wouldn't show the entry in.
        Document doc = parseString(SAMPLE_WITH_NETEZZA);
        DriversXmlEditor.upsertSmartWireDriver(doc, "/opt/smartwire/smartwirejdbc.jar");
        Path out = Files.createTempFile("drivers-mismatch", ".xml");
        Files.deleteIfExists(out);
        boolean threw = false;
        boolean liveFileLeftBehind = false;
        try {
            // doc actually HAS the smartwire entry, but we claim to expect it
            // absent (as if this were an uninstall) -- must be refused.
            DriversXmlEditor.writeAndVerify(doc, out, /*expectSmartWireEntry=*/ false);
        } catch (IOException e) {
            threw = true;
            liveFileLeftBehind = Files.exists(out);
        } finally {
            Files.deleteIfExists(out);
        }
        check(threw, "writeAndVerify must refuse when the re-parsed entry state doesn't match what was expected");
        check(!liveFileLeftBehind, "a rejected write must not leave a live file behind");
    }

    private static void testUrlTemplateMatchesDriverPrefix() throws Exception {
        // Guards against exactly the regression issue #9's field-findings
        // comment reported: a hand-typed "jdbc:netezza://" template that
        // acceptsURL() rejects. The URL we emit must be built from the
        // driver's own URL_PREFIX constant, never a separate literal.
        Document doc = parseString(SAMPLE_WITH_NETEZZA);
        DriversXmlEditor.upsertSmartWireDriver(doc, "/opt/smartwire/smartwirejdbc.jar");
        String url = findDriver(doc, "smartwire").getAttribute("url");
        check(url.startsWith(SmartWireDriver.URL_PREFIX), "emitted url must start with SmartWireDriver.URL_PREFIX: " + url);
        check(SmartWireDriver.URL_PREFIX.startsWith("jdbc:smartwire:"), "sanity: URL_PREFIX itself must be jdbc:smartwire:");
        check(!url.contains("jdbc:netezza"), "emitted url must never contain the dropped legacy jdbc:netezza: prefix");
    }

    // ---- helpers ------------------------------------------------------------

    private static int countDriverElements(Document doc, String id) {
        NodeList drivers = doc.getElementsByTagName("driver");
        int n = 0;
        for (int i = 0; i < drivers.getLength(); i++) {
            if (id.equals(((Element) drivers.item(i)).getAttribute("id"))) n++;
        }
        return n;
    }

    private static Element findDriver(Document doc, String id) {
        NodeList drivers = doc.getElementsByTagName("driver");
        for (int i = 0; i < drivers.getLength(); i++) {
            Element d = (Element) drivers.item(i);
            if (id.equals(d.getAttribute("id"))) return d;
        }
        throw new AssertionError("no <driver id=\"" + id + "\"> found");
    }

    private static void deleteRecursive(Path root) throws IOException {
        if (!Files.exists(root)) return;
        try (var walk = Files.walk(root)) {
            walk.sorted((a, b) -> b.getNameCount() - a.getNameCount()).forEach(p -> {
                try { Files.deleteIfExists(p); } catch (IOException ignored) {}
            });
        }
    }
}
