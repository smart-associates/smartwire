package biz.smartassociates.smartwire.jdbc;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The help and the version of {@code java -jar smartwirejdbc.jar} (owner
 * request 2026-12-11, PR #1031). Offline. Each check fails when its rule
 * is removed:
 * - no argument and every help spelling: the help, exit 0;
 * - an unknown argument: the error and the short usage on stderr, exit 2;
 * - the help names the driver class, the URL form and the Maven coordinates;
 * - every property name in the help is a key of the driver (no drift);
 * - lines have at most 79 characters;
 * - --version names the driver, JDBC and Java versions;
 * - a no-argument run with no console opens the dialog only when not headless.
 */
public class CliHelpTest {
    static int checks;
    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError("FAIL " + what);
        checks++;
    }

    static final class Run {
        int code;
        String out, err;
        final List<String> dialogs = new ArrayList<>();
    }

    static Run run(boolean console, boolean headless, String... args) {
        ByteArrayOutputStream o = new ByteArrayOutputStream(), e = new ByteArrayOutputStream();
        Run r = new Run();
        r.code = Cli.launch(args, new PrintStream(o, true), new PrintStream(e, true), console, headless, r.dialogs::add);
        r.out = o.toString(StandardCharsets.UTF_8);
        r.err = e.toString(StandardCharsets.UTF_8);
        return r;
    }

    public static void main(String[] a) throws Exception {
        String help = Cli.helpText();
        for (String[] args : new String[][]{{}, {"--help"}, {"-h"}, {"-?"}, {"/?"}, {"help"}}) {
            Run r = run(true, true, args);
            check(r.code == 0 && r.out.equals(help) && r.err.isEmpty(), "help for " + String.join(" ", args) + ": exit " + r.code);
        }
        Run bad = run(true, true, "--bogus");
        check(bad.code == 2 && bad.out.isEmpty() && bad.err.contains("unknown argument: --bogus")
            && bad.err.contains(Cli.shortUsage()), "an unknown argument: error, usage, exit 2: " + bad.code + " " + bad.err);
        Run bad2 = run(true, true, "--install-dbeaver", "--bogus");
        check(bad2.code == 2 && bad2.err.contains("--bogus"), "an unknown argument next to a command: exit 2, nothing done");
        Run noPath = run(true, true, "--install-dbeaver", "--dbeaver-config");
        check(noPath.code == 2 && noPath.err.contains("needs a path"), "--dbeaver-config with no path: exit 2");

        check(help.contains("biz.smartassociates.smartwire.jdbc.SmartWireDriver"), "help: driver class");
        check(help.contains("jdbc:smartwire://<host>[:5480]/<database>"), "help: URL form");
        check(help.contains("biz.smart-associates:smartwire-jdbc:" + Cli.driverVersion()), "help: Maven coordinates with the version");
        check(help.contains(Cli.DOC_URL) && help.contains("--install-dbeaver") && help.contains("--version"),
            "help: documentation link, DBeaver and version commands");
        // The documentation link alone is longer (86 characters): a break would make it unusable.
        for (String line : help.split("\n", -1)) check(line.length() <= 79 || line.equals(Cli.DOC_URL), "help line longer than 79: " + line);

        // Every key=... in the help and every name of the property lines is a key of the driver.
        List<String> names = new ArrayList<>();
        Matcher m = Pattern.compile("([A-Za-z_][A-Za-z0-9_.]*)=").matcher(help);
        while (m.find()) names.add(m.group(1));
        for (String n : new String[]{"user", "password", "krb5Principal", "krb5Keytab", "sslRootCert", "socketTimeout"}) {
            check(help.contains(n), "help names " + n);
            names.add(n);
        }
        check(names.size() >= 12, "help property names found: " + names);
        for (String n : names) {
            if (n.equals("key")) continue;   // the placeholder of ?key=value
            boolean known = n.startsWith("session.")
                ? SessionSettings.shippedCatalog().lookup(n.substring("session.".length())) != null
                : SmartWireDriver.canonicalKey(n) != null && SmartWireDriver.canonicalKey(n).equals(n);
            check(known, "the help names a property the driver does not have: " + n);
        }

        Run v = run(true, true, "--version");
        check(v.code == 0 && v.out.contains("SmartWire JDBC driver " + Cli.driverVersion())
            && v.out.contains("JDBC " + DriverVersion.JDBC_MAJOR + "." + DriverVersion.JDBC_MINOR)
            && v.out.contains("Java " + System.getProperty("java.version")), "--version: " + v.out);

        // A double-click: no argument and no console. Headless: print only, no dialog.
        Run hl = run(false, true);
        check(hl.code == 0 && hl.out.equals(help) && hl.dialogs.isEmpty(), "headless, no console: printed, no dialog");
        Run dc = run(false, false);
        check(dc.code == 0 && dc.dialogs.size() == 1 && dc.dialogs.get(0).equals(help), "no console, a display: the help dialog");
        check(run(true, false).dialogs.isEmpty(), "a console: no dialog");
        check(run(false, false, "--help").dialogs.isEmpty() && run(false, false, "--version").dialogs.isEmpty(),
            "an argument: never a dialog");
        System.out.println("[OK] CliHelpTest: " + checks + " checks passed");
    }
}
