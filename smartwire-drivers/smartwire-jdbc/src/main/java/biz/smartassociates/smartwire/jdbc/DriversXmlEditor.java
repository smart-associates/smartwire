package biz.smartassociates.smartwire.jdbc;

import org.w3c.dom.Document;
import org.w3c.dom.Element;
import org.w3c.dom.Node;
import org.w3c.dom.NodeList;
import org.xml.sax.SAXException;

import javax.xml.XMLConstants;
import javax.xml.parsers.DocumentBuilder;
import javax.xml.parsers.DocumentBuilderFactory;
import javax.xml.parsers.ParserConfigurationException;
import javax.xml.transform.OutputKeys;
import javax.xml.transform.Transformer;
import javax.xml.transform.TransformerException;
import javax.xml.transform.TransformerFactory;
import javax.xml.transform.dom.DOMSource;
import javax.xml.transform.stream.StreamResult;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Reads, upserts, and writes the {@code <driver id="smartwire">} entry
 * inside a DBeaver {@code drivers.xml}, using only {@code javax.xml} (the
 * JDK's own DOM parser/transformer) -- this driver's defining property is
 * zero runtime dependencies, and that must hold for this tool too.
 */
final class DriversXmlEditor {

    /** Our driver id -- must never collide with DBeaver's own bundled "netezza" id. */
    static final String DRIVER_ID = "smartwire";
    static final String DRIVER_NAME = "SmartWire";
    static final String DRIVER_CLASS = "biz.smartassociates.smartwire.jdbc.SmartWireDriver";
    static final String DEFAULT_PORT = "5480";
    static final String DESCRIPTION =
            "Smart Associates SmartWire driver for IBM Netezza (NPS) appliances";

    private DriversXmlEditor() {}

    /**
     * Builds a fresh, minimal, valid {@code drivers.xml} document: root
     * {@code <drivers>} containing a single {@code <provider id="generic">}
     * -- matching the real shape DBeaver itself writes once a custom
     * driver exists. Used ONLY when a genuine DBeaver workspace exists but
     * has never had a custom driver added (freshly-installed DBeaver,
     * verified live on macOS: {@code DBeaverData/workspace6/} present, but
     * {@code .metadata/.config/} entirely absent) -- never when no
     * workspace exists at all, which stays a hard refusal upstream.
     */
    static Document createEmpty() throws ParserConfigurationException {
        DocumentBuilderFactory dbf = DocumentBuilderFactory.newInstance();
        Document doc = dbf.newDocumentBuilder().newDocument();
        Element root = doc.createElement("drivers");
        doc.appendChild(root);
        Element provider = doc.createElement("provider");
        provider.setAttribute("id", "generic");
        root.appendChild(provider);
        return doc;
    }

    /**
     * Parses an existing {@code drivers.xml}. XXE (external entity)
     * resolution is disabled: this file is user-writable configuration, not
     * a trusted source of external includes, and there is no reason for a
     * driver-install tool to fetch or expand anything beyond the file's own
     * literal content.
     */
    static Document parse(Path file) throws IOException, SAXException {
        try {
            DocumentBuilderFactory dbf = DocumentBuilderFactory.newInstance();
            dbf.setFeature("http://apache.org/xml/features/disallow-doctype-decl", true);
            dbf.setFeature("http://xml.org/sax/features/external-general-entities", false);
            dbf.setFeature("http://xml.org/sax/features/external-parameter-entities", false);
            dbf.setXIncludeAware(false);
            dbf.setExpandEntityReferences(false);
            DocumentBuilder builder = dbf.newDocumentBuilder();
            try (var in = Files.newInputStream(file)) {
                return builder.parse(in);
            }
        } catch (ParserConfigurationException e) {
            // Every feature toggled above is a standard JAXP feature supported
            // by the bundled Xerces implementation shipped in every JDK; this
            // should be unreachable, but fail loudly rather than silently
            // parsing with weaker protections if a JDK ever lacks one.
            throw new IOException("XML parser configuration failed: " + e.getMessage(), e);
        }
    }

    /**
     * Finds the DOM parent element that already contains DBeaver's bundled
     * {@code id="netezza"} driver, if present. We insert our entry as a
     * SIBLING of that element rather than assuming a fixed schema (root
     * {@code <drivers>} directly, or nested under
     * {@code <provider id="generic">} -- DBeaver has used both shapes
     * across versions) -- this is what lets the tool coexist with whatever
     * structure a given DBeaver install actually wrote, without ever
     * touching the bundled entry itself.
     */
    private static Element findBundledNetezzaParent(Document doc) {
        Element bundled = findDriverElement(doc, "netezza");
        if (bundled == null) return null;
        Node parent = bundled.getParentNode();
        return (parent instanceof Element) ? (Element) parent : null;
    }

    /** Finds a top-level container to hold driver entries when no bundled netezza entry exists yet. */
    private static Element findOrCreateContainer(Document doc) {
        Element existingParent = findBundledNetezzaParent(doc);
        if (existingParent != null) return existingParent;

        Element root = doc.getDocumentElement();
        if (root == null) {
            throw new IllegalStateException("drivers.xml has no root element -- refusing to guess a schema");
        }
        // Prefer an existing <provider id="generic"> if one is already there
        // (DBeaver's documented custom-driver home), otherwise fall back to
        // the root itself -- both shapes are accepted by DBeaver in the wild.
        NodeList providers = root.getElementsByTagName("provider");
        for (int i = 0; i < providers.getLength(); i++) {
            Element p = (Element) providers.item(i);
            if ("generic".equals(p.getAttribute("id"))) return p;
        }
        return root;
    }

    private static Element findDriverElement(Document doc, String id) {
        NodeList drivers = doc.getElementsByTagName("driver");
        for (int i = 0; i < drivers.getLength(); i++) {
            Element d = (Element) drivers.item(i);
            if (id.equals(d.getAttribute("id"))) return d;
        }
        return null;
    }

    /**
     * Adds or updates our {@code smartwire} driver entry in place. Idempotent:
     * a second call against the same document (or the file written by a
     * previous run) updates the existing element's attributes and library
     * path rather than appending a duplicate.
     *
     * @param jarPath absolute path to the jar currently running this tool
     * @return true if a new entry was created, false if an existing one was updated
     */
    static boolean upsertSmartWireDriver(Document doc, String jarPath) {
        Element existing = findDriverElement(doc, DRIVER_ID);
        Element driver = existing != null ? existing : doc.createElement("driver");

        driver.setAttribute("id", DRIVER_ID);
        driver.setAttribute("name", DRIVER_NAME);
        driver.setAttribute("class", DRIVER_CLASS);
        // Derive the URL template's prefix from the driver's own constant
        // rather than a hardcoded literal, so the two can never drift apart
        // -- acceptsURL() accepts ONLY "jdbc:smartwire:"; "jdbc:netezza://"
        // was deliberately dropped with no alias (issue #9, finding #1).
        driver.setAttribute("url", SmartWireDriver.URL_PREFIX + "//{host}:{port}/{database}");
        driver.setAttribute("port", DEFAULT_PORT);
        driver.setAttribute("categories", "sql,analytic");
        driver.setAttribute("embedded", "false");
        driver.setAttribute("custom", "true");
        // Without this, DBeaver demands a non-empty password and Kerberos
        // (triggered by the SERVER offering AUTH_REQ_KRB5, never by a
        // client-side "authMethod" property) can never even be attempted --
        // see issue #9's field-findings comment.
        driver.setAttribute("allowsEmptyPassword", "true");
        driver.setAttribute("description", DESCRIPTION);

        // Replace any existing <library> children with a single fresh one
        // pointing at THIS run's jar location, so a driver moved/reinstalled
        // to a new path is correctly re-pointed rather than accumulating
        // stale library entries.
        NodeList existingLibs = driver.getElementsByTagName("library");
        for (int i = existingLibs.getLength() - 1; i >= 0; i--) {
            driver.removeChild(existingLibs.item(i));
        }
        Element library = doc.createElement("library");
        library.setAttribute("type", "jar");
        library.setAttribute("path", jarPath);
        driver.appendChild(library);

        if (existing == null) {
            findOrCreateContainer(doc).appendChild(driver);
            return true;
        }
        return false;
    }

    /**
     * Removes our {@code smartwire} driver entry, leaving every other
     * element (including the bundled {@code netezza} entry and any of the
     * user's own custom drivers) completely untouched.
     *
     * @return true if an entry was found and removed
     */
    static boolean removeSmartWireDriver(Document doc) {
        Element existing = findDriverElement(doc, DRIVER_ID);
        if (existing == null) return false;
        existing.getParentNode().removeChild(existing);
        return true;
    }

    /** True if a {@code driver id="netezza"} element is present anywhere in the document. */
    static boolean hasBundledNetezzaEntry(Document doc) {
        return findDriverElement(doc, "netezza") != null;
    }

    /**
     * Serializes {@code doc} to {@code file}, then verifies the candidate the
     * SAME way DBeaver would consume it before ever replacing the live file:
     * (1) no UTF-8 BOM ahead of the {@code <?xml} prolog -- a real bug found
     * live where DBeaver's SAX parser discarded the ENTIRE file (and the
     * user's pre-existing override with it) on a BOM it refused to parse
     * through; (2) a real re-parse, the same class of parse DBeaver performs;
     * (3) our {@code smartwire} entry is actually present/absent as expected
     * in the RE-PARSED document, not merely written -- a write can succeed
     * and report success while still producing output DBeaver won't load or
     * won't show the entry in, so "the write call returned" is not proof by
     * itself.
     *
     * @param expectSmartWireEntry whether the {@code smartwire} driver id
     *     must be present (install) or absent (uninstall) in the verified
     *     result
     */
    static void writeAndVerify(Document doc, Path file, boolean expectSmartWireEntry)
            throws IOException, TransformerException, SAXException {
        Path tmp = file.resolveSibling(file.getFileName().toString() + ".tmp");
        try {
            TransformerFactory tf = TransformerFactory.newInstance();
            // Disable external DTD/stylesheet resolution on the writer side
            // too -- defence in depth, matching the reader-side XXE guards.
            tf.setAttribute(XMLConstants.ACCESS_EXTERNAL_DTD, "");
            tf.setAttribute(XMLConstants.ACCESS_EXTERNAL_STYLESHEET, "");
            Transformer transformer = tf.newTransformer();
            transformer.setOutputProperty(OutputKeys.INDENT, "yes");
            transformer.setOutputProperty(OutputKeys.ENCODING, StandardCharsets.UTF_8.name());
            transformer.setOutputProperty("{http://xml.apache.org/xslt}indent-amount", "2");
            try (var out = Files.newOutputStream(tmp)) {
                transformer.transform(new DOMSource(doc), new StreamResult(out));
            }

            // (1) BOM check: inspect the ACTUAL first three bytes on disk,
            // not the Transformer's declared encoding -- the declared
            // encoding says nothing about whether some layer prepended a
            // mark. javax.xml.transform never emits one itself, but this
            // check is what would have caught the PowerShell sibling's bug
            // had it existed there, and keeps all three implementations
            // honest against the same failure mode.
            byte[] head = new byte[3];
            try (var in = Files.newInputStream(tmp)) {
                int n = in.read(head);
                if (n == 3 && (head[0] & 0xFF) == 0xEF && (head[1] & 0xFF) == 0xBB && (head[2] & 0xFF) == 0xBF) {
                    throw new IOException(
                            "internal XML write produced a UTF-8 BOM -- DBeaver's SAX parser would "
                            + "discard the entire file and silently fall back to built-in drivers");
                }
            }

            // (2) Re-parse the file we just wrote BEFORE replacing the real
            // config -- a malformed drivers.xml can stop DBeaver from
            // loading ANY driver, so we must never leave a broken file in
            // place even transiently.
            Document reparsed = parse(tmp);

            // (3) Confirm OUR entry actually reads back the way we expect,
            // in the re-parsed document -- not the in-memory `doc` we just
            // serialized, which would only prove the DOM API worked, not
            // that the bytes on disk are what DBeaver will actually load.
            boolean present = findDriverElement(reparsed, DRIVER_ID) != null;
            if (present != expectSmartWireEntry) {
                throw new IOException(
                        "internal XML write did not produce the expected '" + DRIVER_ID
                        + "' entry state (expected present=" + expectSmartWireEntry
                        + ", found present=" + present + ") -- refusing to replace the live file");
            }

            Files.move(tmp, file, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
        } finally {
            Files.deleteIfExists(tmp);
        }
    }
}
