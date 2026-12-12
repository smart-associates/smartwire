package biz.smartassociates.smartwire.jdbc;

import org.w3c.dom.Document;

import java.io.IOException;
import java.io.PrintStream;
import java.net.URISyntaxException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.security.CodeSource;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.List;

/**
 * {@code java -jar smartwirejdbc.jar [--help|--version|--install-dbeaver|--uninstall-dbeaver]}
 *
 * With no argument, or a help argument, it prints what the jar is and how
 * to use it as a JDBC driver. With no argument and no console (a double-click
 * on the jar), the help also shows in a dialog.
 *
 * WHY this lives on the driver jar itself rather than as a separate
 * download: the jar already contains the one thing DBeaver needs (the
 * driver classes) and this driver's defining property is zero runtime
 * dependencies -- adding a Main-Class costs nothing extra to ship and
 * means "one jar, one command" instead of a second artifact to distribute,
 * version, and keep in sync.
 *
 * This class does NOT run at driver-load time -- only when the jar is
 * invoked directly with {@code java -jar}. Loading the jar as a JDBC
 * driver (the ServiceLoader / DriverManager path) never touches this
 * class, so it cannot affect ordinary connection behaviour.
 */
public final class Cli {

    private Cli() {}

    /** The documentation of the driver. */
    static final String DOC_URL = "https://github.com/smart-associates/smartwire/tree/main/smartwire-drivers/smartwire-jdbc";

    /** The arguments that ask for the help (exit 0). */
    private static final List<String> HELP_ARGS = java.util.Arrays.asList("--help", "-h", "-?", "/?", "help");

    public static void main(String[] args) {
        boolean console = System.console() != null;
        int code = launch(args, System.out, System.err, console, headless(), Cli::showDialog);
        // A dialog started the AWT threads; exit so that the JVM ends.
        if (code != 0 || (args.length == 0 && !console)) System.exit(code);
    }

    /**
     * The testable entry point of main. A double-click on the jar starts it
     * with javaw: no argument and no console, so the printed help is lost.
     * Then the same help also shows in a dialog. Never with an argument, and
     * never on a headless JVM.
     */
    static int launch(String[] args, PrintStream out, PrintStream err, boolean console, boolean headless,
                      java.util.function.Consumer<String> dialog) {
        int code;
        try {
            code = run(args, out, err);
        } catch (Exception e) {
            err.println("error: " + e.getMessage());
            return 1;
        }
        if (args.length == 0 && !console && !headless) dialog.accept(helpText());
        return code;
    }

    /** True when the JVM has no display. A runtime with no java.desktop module counts as headless. */
    private static boolean headless() {
        try {
            return java.awt.GraphicsEnvironment.isHeadless();
        } catch (LinkageError | RuntimeException e) {
            return true;
        }
    }

    private static void showDialog(String text) {
        try {
            javax.swing.JTextArea area = new javax.swing.JTextArea(text, 30, 80);
            area.setEditable(false);
            area.setFont(new java.awt.Font(java.awt.Font.MONOSPACED, java.awt.Font.PLAIN, 12));
            area.setCaretPosition(0);
            javax.swing.JOptionPane.showMessageDialog(null, new javax.swing.JScrollPane(area),
                "SmartWire JDBC driver " + driverVersion(), javax.swing.JOptionPane.INFORMATION_MESSAGE);
        } catch (LinkageError | RuntimeException e) {
            System.err.println("the help dialog cannot open: " + e);
        }
    }

    /**
     * Testable entry point: returns an exit code instead of calling
     * System.exit. 0: help, version or a done command. 1: a command failed.
     * 2: an argument is not known (the error and the short usage go to err).
     */
    static int run(String[] args, PrintStream out, PrintStream err) throws Exception {
        if (args.length == 0) {
            printHelp(out);
            return 0;
        }
        for (String a : args) {
            if (HELP_ARGS.contains(a)) {
                printHelp(out);
                return 0;
            }
        }
        String bad = unknownArgument(args);
        if (bad != null) {
            err.println("error: " + bad);
            err.print(shortUsage());
            return 2;
        }
        if (has(args, "--version")) {
            out.print(versionText());
            return 0;
        }

        Path override = overridePath(args);

        if (has(args, "--install-dbeaver")) {
            return install(override, out, err);
        }
        if (has(args, "--uninstall-dbeaver")) {
            return uninstall(override, out, err);
        }
        err.println("error: --dbeaver-config needs --install-dbeaver or --uninstall-dbeaver");
        err.print(shortUsage());
        return 2;
    }

    /** The first argument that is not known, as an error text; null when all are known. */
    private static String unknownArgument(String[] args) {
        for (int i = 0; i < args.length; i++) {
            String a = args[i];
            if (a.equals("--dbeaver-config")) {
                if (i + 1 >= args.length) return "--dbeaver-config needs a path";
                i++;
            } else if (!a.equals("--version") && !a.equals("--install-dbeaver") && !a.equals("--uninstall-dbeaver")) {
                return "unknown argument: " + a;
            }
        }
        return null;
    }

    private static boolean has(String[] args, String flag) {
        for (String a : args) if (a.equals(flag)) return true;
        return false;
    }

    private static Path overridePath(String[] args) {
        for (int i = 0; i < args.length - 1; i++) {
            if (args[i].equals("--dbeaver-config")) return Paths.get(args[i + 1]);
        }
        return null;
    }

    static String shortUsage() {
        return "Usage: java -jar smartwirejdbc.jar [--help | --version |\n"
            + "         --install-dbeaver | --uninstall-dbeaver] [--dbeaver-config <path>]\n";
    }

    /** The default of a connection property, from the property table of the driver. */
    private static String dflt(String name) {
        for (SmartWireDriver.Prop p : SmartWireDriver.PROPS) if (p.name.equals(name)) return p.dflt;
        throw new IllegalStateException("the help names a property that the driver does not have: " + name);
    }

    /** The full help. Lines have at most 79 characters, except the documentation link (CliHelpTest). */
    static String helpText() {
        String v = driverVersion();
        StringBuilder b = new StringBuilder();
        b.append("SmartWire JDBC driver ").append(v).append(" (Smart Associates)\n")
         .append("A pure-Java Type 4 JDBC driver for IBM Netezza Performance Server\n")
         .append("(NPS) and IBM PureData System for Analytics. It needs no ODBC driver\n")
         .append("and no IBM client.\n\n")
         .append("USE AS A JDBC DRIVER\n")
         .append("  Put this jar on the class path of the application or the tool.\n")
         .append("  Maven:        biz.smart-associates:smartwire-jdbc:").append(v).append('\n')
         .append("  Driver class: biz.smartassociates.smartwire.jdbc.SmartWireDriver\n")
         .append("  URL:          jdbc:smartwire://<host>[:5480]/<database>\n")
         .append("  Example:      jdbc:smartwire://nps.example.com:5480/SALES\n")
         .append("  Add a property to the URL (?key=value&key=value), or give it in\n")
         .append("  the Properties of DriverManager.getConnection.\n\n")
         .append("MOST-USED CONNECTION PROPERTIES\n")
         .append("  user, password       The login (MD5 or SHA-256 password login).\n")
         .append("  kerberos=true        Kerberos single sign-on (the ticket cache). The\n")
         .append("                       driver requires the Kerberos login and checks\n")
         .append("                       the server. With no user, the user is the\n")
         .append("                       ticket principal before '@'.\n")
         .append("  krb5Principal, krb5Keytab\n")
         .append("                       Kerberos principal and keytab, for a service.\n")
         .append("  winSsoHelper=true    Windows single sign-on (SSPI helper). Unset: the\n")
         .append("                       driver tries it; false: never.\n")
         .append("  securityLevel=0..3   0 prefer plain, 1 only plain, 2 prefer TLS,\n")
         .append("                       3 only TLS. Default ").append(dflt("securityLevel")).append(".\n")
         .append("  sslVerify=none|ca|full\n")
         .append("                       The TLS certificate check. Default ").append(dflt("sslVerify")).append(".\n")
         .append("  sslRootCert=<file>   PEM file of the appliance certificate or its CA.\n")
         .append("  session.query_timeout=<seconds>\n")
         .append("                       The driver cancels a longer statement. Default:\n")
         .append("                       no limit. socketTimeout is the same setting.\n")
         .append("  loginTimeout=<seconds>\n")
         .append("                       Limit of the connect and the login. Default ").append(dflt("loginTimeout")).append("\n")
         .append("                       (no limit).\n")
         .append("  The driver refuses an unknown property name. The README lists all.\n\n")
         .append("DBEAVER\n")
         .append("  java -jar smartwirejdbc.jar --install-dbeaver\n")
         .append("  java -jar smartwirejdbc.jar --uninstall-dbeaver\n")
         .append("  These add or remove the SmartWire driver in DBeaver for the current\n")
         .append("  user only. They need no administrator rights. Close DBeaver first:\n")
         .append("  DBeaver writes its driver list again when it stops, and that removes\n")
         .append("  a change made while it ran. --dbeaver-config <path> sets the\n")
         .append("  drivers.xml file (it must be in the home directory of the user).\n\n")
         .append("OTHER COMMANDS\n")
         .append("  java -jar smartwirejdbc.jar --version   The versions.\n")
         .append("  java -jar smartwirejdbc.jar --help      This help.\n\n")
         .append("DOCUMENTATION\n")
         // The link is longer than 79 characters; a break would make it unusable.
         .append(DOC_URL).append('\n');
        return b.toString();
    }

    private static void printHelp(PrintStream out) {
        out.print(helpText());
    }

    static String versionText() {
        return "SmartWire JDBC driver " + driverVersion() + "\n"
            + "JDBC " + DriverVersion.JDBC_MAJOR + "." + DriverVersion.JDBC_MINOR + "\n"
            + "Java " + System.getProperty("java.version") + " (" + System.getProperty("java.vendor") + ")\n";
    }

    /** The version in the jar manifest, else the version file of the build. */
    static String driverVersion() {
        Package p = SmartWireDriver.class.getPackage();
        String v = (p != null) ? p.getImplementationVersion() : null;
        return v != null ? v : DriverVersion.VERSION;
    }

    // ---- install / uninstall ------------------------------------------------

    private static int install(Path override, PrintStream out, PrintStream err) throws Exception {
        if (!confirmDbeaverNotRunning(err)) return 1;

        Path jarPath = locateRunningJar();
        Path home = Paths.get(System.getProperty("user.home"));
        Resolution resolution = resolveConfig(override, home, out, err, /*allowCreate=*/ true);
        if (resolution == null) return 1;
        Path config = resolution.path;

        Document doc;
        if (resolution.exists) {
            Path backup = backupFile(config);
            out.println("Backed up existing config to: " + backup);
            doc = DriversXmlEditor.parse(config);
        } else {
            // Freshly-installed DBeaver has a populated workspace but no
            // .metadata/.config/drivers.xml yet (verified live on macOS) --
            // there is nothing to back up, so create the directory chain
            // and start from a minimal valid <drivers><provider id="generic">
            // skeleton rather than refusing.
            out.println("No existing drivers.xml found under this DBeaver workspace -- creating one.");
            Files.createDirectories(config.getParent());
            doc = DriversXmlEditor.createEmpty();
        }

        boolean created = DriversXmlEditor.upsertSmartWireDriver(doc, jarPath.toString());
        if (resolution.exists && !DriversXmlEditor.hasBundledNetezzaEntry(doc)) {
            out.println("Note: no bundled 'netezza' driver entry was found in this file --");
            out.println("      nothing to preserve, but nothing was touched either.");
        }
        DriversXmlEditor.writeAndVerify(doc, config, /*expectSmartWireEntry=*/ true);

        out.println((created ? "Added" : "Updated") + " the '" + DriversXmlEditor.DRIVER_ID
                + "' driver entry in: " + config);
        out.println("Library path: " + jarPath);
        out.println();
        out.println("Next steps:");
        out.println("  1. Start DBeaver and create a new connection using driver '"
                + DriversXmlEditor.DRIVER_NAME + "'.");
        out.println("  2. Leave the password field EMPTY to authenticate with your Kerberos");
        out.println("     ticket (run kinit first); fill in a password for local-user auth.");
        return 0;
    }

    private static int uninstall(Path override, PrintStream out, PrintStream err) throws Exception {
        if (!confirmDbeaverNotRunning(err)) return 1;

        Path home = Paths.get(System.getProperty("user.home"));
        // Uninstall never creates a fresh config -- an absent drivers.xml
        // simply means there is nothing of ours to remove.
        Resolution resolution = resolveConfig(override, home, out, err, /*allowCreate=*/ false);
        if (resolution == null) return 1;
        if (!resolution.exists) {
            out.println("No drivers.xml exists yet under this DBeaver workspace -- nothing to remove.");
            return 0;
        }
        Path config = resolution.path;

        Path backup = backupFile(config);
        out.println("Backed up existing config to: " + backup);

        Document doc = DriversXmlEditor.parse(config);
        boolean removed = DriversXmlEditor.removeSmartWireDriver(doc);
        if (!removed) {
            out.println("No '" + DriversXmlEditor.DRIVER_ID + "' driver entry was present -- nothing to remove.");
            return 0;
        }
        DriversXmlEditor.writeAndVerify(doc, config, /*expectSmartWireEntry=*/ false);
        out.println("Removed the '" + DriversXmlEditor.DRIVER_ID + "' driver entry from: " + config);
        return 0;
    }

    /**
     * Refuses to proceed if DBeaver is running. This is deliberately the
     * FIRST thing both install and uninstall do -- see
     * {@link DbeaverProcessCheck} for why a running DBeaver silently
     * discards any edit made to drivers.xml.
     */
    private static boolean confirmDbeaverNotRunning(PrintStream err) {
        boolean running;
        try {
            running = DbeaverProcessCheck.isDbeaverRunning();
        } catch (IllegalStateException e) {
            err.println("error: could not determine whether DBeaver is running (" + e.getMessage() + ").");
            err.println("Refusing to proceed: editing drivers.xml while DBeaver is open silently");
            err.println("discards the change when DBeaver next exits. Close DBeaver and retry.");
            return false;
        }
        if (running) {
            err.println("error: DBeaver appears to be running.");
            err.println("DBeaver rewrites drivers.xml from its in-memory registry on exit, which");
            err.println("would silently discard this change. Close DBeaver completely, then retry.");
            return false;
        }
        return true;
    }

    /** Outcome of resolving which drivers.xml to operate on. */
    private static final class Resolution {
        final Path path;
        final boolean exists;
        Resolution(Path path, boolean exists) { this.path = path; this.exists = exists; }
    }

    /**
     * Finds the drivers.xml to operate on, distinguishing three cases
     * (issue #9 amendment, from a live fresh-macOS-install finding):
     *
     * 1. The file already exists -- use it as-is.
     * 2. The file is absent, but its DBeaver WORKSPACE exists (a real,
     *    freshly-installed DBeaver that has simply never had a custom
     *    driver added has a populated {@code workspace6/} with no
     *    {@code .metadata/.config/} subtree at all) -- if {@code allowCreate}
     *    is true (install path only), report "doesn't exist yet" so the
     *    caller creates a fresh one; uninstall never creates anything.
     * 3. Neither the file nor its workspace exists -- refuse and list every
     *    path checked, rather than fabricating an entire DBeaver workspace
     *    from nothing.
     */
    private static Resolution resolveConfig(Path override, Path home, PrintStream out, PrintStream err,
                                             boolean allowCreate) throws IOException {
        List<Path> checked;
        if (override != null) {
            checked = List.of(override);
        } else {
            checked = DbeaverPaths.candidates(System.getProperty("os.name"), System.getenv(), home);
        }

        Path existing = checked.stream().filter(Files::exists).findFirst().orElse(null);
        // Regardless of whether the config FILE exists, a candidate whose
        // WORKSPACE directory already exists means "real DBeaver install"
        // -- either already customized (existing != null) or freshly
        // installed and never customized (workspace present, .config
        // absent, the live macOS finding). Either way there is a genuine
        // DBeaver to operate against, as opposed to no DBeaver at all.
        Path workspacePresent = checked.stream()
                .filter(c -> {
                    Path root = DbeaverPaths.workspaceRootFor(c);
                    return root != null && Files.isDirectory(root);
                })
                .findFirst().orElse(null);
        Path candidate = (existing != null) ? existing : workspacePresent;

        if (candidate == null) {
            err.println("error: no DBeaver workspace found. Checked:");
            for (Path p : checked) err.println("  - " + p);
            err.println("Start DBeaver at least once (so it creates its workspace), or pass");
            err.println("--dbeaver-config <path> explicitly.");
            return null;
        }

        // Enforce "current user only" even against an explicit override --
        // a caller-supplied path pointing outside this user's home (another
        // profile, or a machine-wide location) is refused, never followed.
        if (!DbeaverPaths.isWithinHome(candidate, home)) {
            err.println("error: resolved config path is outside your home directory:");
            err.println("  " + candidate.toAbsolutePath().normalize());
            err.println("This tool only configures DBeaver for the current user (" + home + ") and");
            err.println("refuses to write anywhere else.");
            return null;
        }

        boolean exists = (existing != null);
        if (!exists && !allowCreate) {
            return new Resolution(candidate, false);
        }

        out.println("Using DBeaver config: " + candidate + (exists ? "" : " (will be created)"));
        return new Resolution(candidate, exists);
    }

    private static Path backupFile(Path config) throws IOException {
        String stamp = LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss"));
        Path backup = config.resolveSibling(config.getFileName().toString() + "." + stamp + ".bak");
        // Two runs within the same second (a real collision hit while
        // building this feature's own proof transcript, running install
        // twice back-to-back) must not fail with FileAlreadyExistsException
        // -- append an incrementing suffix rather than losing the backup.
        int suffix = 1;
        while (Files.exists(backup)) {
            backup = config.resolveSibling(config.getFileName().toString() + "." + stamp + "-" + suffix + ".bak");
            suffix++;
        }
        Files.copy(config, backup);
        return backup;
    }

    /**
     * Resolves the absolute path of the jar currently running this class,
     * so the emitted {@code <library path="...">} always points at wherever
     * THIS user actually put the jar, rather than a guessed or hardcoded
     * location. Fails loudly (rather than writing a wrong path) if the code
     * source cannot be determined -- e.g. running from exploded classes
     * instead of a jar.
     */
    private static Path locateRunningJar() {
        try {
            CodeSource source = Cli.class.getProtectionDomain().getCodeSource();
            if (source == null || source.getLocation() == null) {
                throw new IllegalStateException("no code source available");
            }
            Path path = Paths.get(source.getLocation().toURI());
            if (!Files.isRegularFile(path)) {
                throw new IllegalStateException("code source is not a jar file: " + path
                        + " (are you running from exploded classes instead of `java -jar`?)");
            }
            return path.toAbsolutePath().normalize();
        } catch (URISyntaxException | IllegalStateException e) {
            throw new IllegalStateException("could not determine this jar's own path: " + e.getMessage(), e);
        }
    }
}
