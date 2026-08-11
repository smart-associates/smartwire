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
 * {@code java -jar smartwirejdbc.jar --install-dbeaver|--uninstall-dbeaver|--version|--help}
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

    public static void main(String[] args) {
        PrintStream out = System.out;
        PrintStream err = System.err;
        try {
            int code = run(args, out, err);
            if (code != 0) System.exit(code);
        } catch (Exception e) {
            err.println("error: " + e.getMessage());
            System.exit(1);
        }
    }

    /** Testable entry point: returns an exit code instead of calling System.exit. */
    static int run(String[] args, PrintStream out, PrintStream err) throws Exception {
        if (args.length == 0 || has(args, "--help") || has(args, "-h")) {
            printHelp(out);
            return args.length == 0 ? 1 : 0;
        }
        if (has(args, "--version")) {
            out.println("smartwire-jdbc " + driverVersion());
            return 0;
        }

        Path override = overridePath(args);

        if (has(args, "--install-dbeaver")) {
            return install(override, out, err);
        }
        if (has(args, "--uninstall-dbeaver")) {
            return uninstall(override, out, err);
        }

        err.println("error: unrecognised arguments: " + String.join(" ", args));
        printHelp(err);
        return 1;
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

    private static void printHelp(PrintStream out) {
        out.println("smartwire-jdbc -- Smart Associates SmartWire JDBC driver");
        out.println();
        out.println("Usage:");
        out.println("  java -jar smartwirejdbc.jar --install-dbeaver [--dbeaver-config <path>]");
        out.println("  java -jar smartwirejdbc.jar --uninstall-dbeaver [--dbeaver-config <path>]");
        out.println("  java -jar smartwirejdbc.jar --version");
        out.println("  java -jar smartwirejdbc.jar --help");
        out.println();
        out.println("--install-dbeaver / --uninstall-dbeaver configure DBeaver for the CURRENT");
        out.println("operating-system user ONLY. They never write to another user's profile,");
        out.println("never touch anything machine-wide, and never require administrator or");
        out.println("root privileges. Paths are resolved from this user's own environment");
        out.println("(user.home / %APPDATA% / %LOCALAPPDATA%) -- never a hardcoded or globbed");
        out.println("C:\\Users\\* path.");
        out.println();
        out.println("DBeaver MUST be closed before running either command: DBeaver rewrites");
        out.println("drivers.xml from its in-memory registry on exit, which silently discards");
        out.println("any change made while it was still running.");
        out.println();
        out.println("--dbeaver-config <path> overrides auto-discovery of drivers.xml (mainly");
        out.println("for testing); the path must still resolve inside this user's own home.");
    }

    private static String driverVersion() {
        Package p = SmartWireDriver.class.getPackage();
        String v = (p != null) ? p.getImplementationVersion() : null;
        return v != null ? v : "0.1.0-dev";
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
