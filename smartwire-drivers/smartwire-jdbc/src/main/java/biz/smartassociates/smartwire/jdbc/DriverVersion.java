package biz.smartassociates.smartwire.jdbc;

/**
 * #228: the driver version, from driver-version.properties, which the build
 * fills with the pom version. Before, DatabaseMetaData and Driver returned
 * the fixed text "0.1.0" (major 0, minor 1) for every release, and tools
 * print and compare these numbers.
 */
final class DriverVersion {
    private DriverVersion() {}

    static final String VERSION = load();

    /** The JDBC specification version that the driver reports (DatabaseMetaData, Cli --version). */
    static final int JDBC_MAJOR = 4, JDBC_MINOR = 2;

    private static String load() {
        java.util.Properties p = new java.util.Properties();
        try (java.io.InputStream in = DriverVersion.class.getResourceAsStream("driver-version.properties")) {
            if (in != null) p.load(in);
        } catch (java.io.IOException e) {
            SmartWireConnection.LOG.warning("driver-version.properties is not readable: " + e);
        }
        String v = p.getProperty("version");
        if (v == null || v.isEmpty() || v.startsWith("${")) {
            // A build that did not filter the file: say so, never a made-up number.
            SmartWireConnection.LOG.warning("the driver version is not known (driver-version.properties has no version)");
            return "unknown";
        }
        return v.trim();
    }

    /** Part {@code i} of the version (0 major, 1 minor), or 0 when the version is not known. */
    static int part(int i) {
        String[] p = VERSION.split("[.-]");
        try { return p.length > i ? Integer.parseInt(p[i]) : 0; }
        catch (NumberFormatException e) { return 0; }
    }
}
