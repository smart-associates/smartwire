package biz.smartassociates.smartwire.jdbc;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.PosixFilePermissions;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.SQLTimeoutException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;

/**
 * Offline checks for session settings (#102), one group per item of
 * docs/session-settings.md section 8. No network except a local fake server
 * on 127.0.0.1; no appliance, no credentials.
 */
public class SessionSettingsTest {

    static int checks, failures;
    static Path tmp;

    public static void main(String[] args) throws Exception {
        tmp = Files.createTempDirectory("sw-session-");
        try {
            catalogCopy();
            names();
            types();
            unknownAndInactive();
            quoting();
            precedence();
            fileErrors();
            siteCatalog();
            catalogRules();
            siteTrustAndCache();
            givenTwice();
            folderVariables();
            noCancelKey();
            lateTimerDoesNotCancelNextRun();
            cancelSendsOutsideTheLock();
            noticeCap();
            alignment95();
            review99();
            windowsChecks();
            linksAndRaces();
            plainCancelWarning();
            failedSetClosesSocket();
            noRoundTripWithoutSettings();
            queryTimeoutAndCancel();
        } finally {
            deleteTree(tmp);
        }
        System.out.println("SessionSettingsTest: " + checks + " checks, " + failures + " failures");
        if (failures > 0) System.exit(1);
    }

    // ---- helpers ---------------------------------------------------------------

    static void check(boolean ok, String what) {
        checks++;
        if (!ok) { failures++; System.out.println("FAIL: " + what); }
    }

    interface Body { void run() throws Exception; }

    /** The body must throw SQLException whose message holds every part. */
    static void expectError(String what, Body b, String... parts) {
        try {
            b.run();
            check(false, what + ": no error");
        } catch (Exception e) {
            String m = String.valueOf(e.getMessage());
            boolean ok = e instanceof SQLException;
            for (String p : parts) ok &= m.contains(p);
            check(ok, what + ": got " + e);
        }
    }

    static SessionSettings.Sources sources(Map<String, String> env) {
        SessionSettings.Sources s = new SessionSettings.Sources();
        Map<String, String> e = new HashMap<>(env);
        e.putIfAbsent(SessionSettings.ENV_MACHINE_FILE, "");
        e.putIfAbsent(SessionSettings.ENV_USER_FILE, "");
        s.env = e;
        try { s.machineUid = SessionSettings.processUid(); s.userUid = s.machineUid; }   // tests do not run as root
        catch (SQLException ex) { throw new IllegalStateException(ex); }
        return s;
    }

    static Path file(String name, String text) throws IOException {
        Path p = tmp.resolve(name);
        Files.write(p, text.getBytes(StandardCharsets.UTF_8));
        try { Files.setPosixFilePermissions(p, PosixFilePermissions.fromString("rw-------")); }
        catch (UnsupportedOperationException ignore) { /* not POSIX */ }
        return p;
    }

    static SessionSettings.Resolved resolve(Map<String, String> env, Map<String, String> conn) throws SQLException {
        return SessionSettings.resolve(sources(env), conn, "nz1.example.com", 5480, "SALES");
    }

    static Map<String, String> map(String... kv) {
        Map<String, String> m = new java.util.LinkedHashMap<>();
        for (int i = 0; i < kv.length; i += 2) m.put(kv[i], kv[i + 1]);
        return m;
    }

    static SessionSettings.Applied find(SessionSettings.Resolved r, String name) {
        for (SessionSettings.Applied a : r.statements) if (a.row.name.equals(name)) return a;
        return null;
    }

    static SessionSettings.Row row(String name) throws SQLException {
        return SessionSettings.loadCatalog(Collections.emptyMap()).lookup(name);
    }

    // ---- a catalog copy equal to the source --------------------------------

    static void catalogCopy() throws Exception {
        Path src = null;
        for (Path d = Paths.get(System.getProperty("user.dir")).toAbsolutePath(); d != null; d = d.getParent()) {
            Path c = d.resolve("smartwire-drivers").resolve("session-settings.json");
            if (Files.exists(c)) { src = c; break; }
            c = d.resolve("session-settings.json");
            if (Files.exists(c) && d.getFileName() != null && d.getFileName().toString().equals("smartwire-drivers")) { src = c; break; }
        }
        check(src != null, "the source catalog smartwire-drivers/session-settings.json is found from " + System.getProperty("user.dir"));
        if (src == null) return;
        byte[] shipped;
        try (InputStream in = SessionSettings.class.getResourceAsStream(SessionSettings.CATALOG_RESOURCE)) {
            check(in != null, "the catalog resource is on the class path");
            if (in == null) return;
            shipped = in.readAllBytes();
        }
        check(Arrays.equals(shipped, Files.readAllBytes(src)),
            "the shipped catalog copy is byte-equal to " + src + " (copy the source file over the resource)");
        check(SessionSettings.loadCatalog(Collections.emptyMap()).rows.size() == 28, "the shipped catalog has 28 rows");
    }

    // ---- names -------------------------------------------------------------------

    static void names() throws Exception {
        check(SessionSettings.normalise("  Time-Zone ").equals("time_zone"), "normalise trims, lowers, maps '-'");
        check(SessionSettings.normalise("client.application name").equals("client_application_name"), "normalise maps '.' and ' '");
        check(row("TIMEZONE").name.equals("time_zone"), "an alias matches its row");
        check(row("Application-Name").name.equals("client_application_name"), "an alias goes through the same normalise");
        check(row("statement.timeout").name.equals("query_timeout"), "query_timeout alias");
    }

    // ---- every type: good values, bad values, limits -------------------------

    static String ok(String name, String raw) throws SQLException {
        return SessionSettings.checkValue(row(name), raw, "test");
    }

    static void bad(String name, String raw, String reason) {
        expectError("bad " + name + "=" + raw, () -> ok(name, raw), "'" + name + "'", "(from test)", reason);
    }

    static void types() throws Exception {
        // bool
        for (String t : new String[]{"true", "ON", "1", "Yes"}) check(ok("enable_hashjoin", t).equals("TRUE"), "bool true: " + t);
        for (String f : new String[]{"false", "Off", "0", "NO"}) check(ok("enable_hashjoin", f).equals("FALSE"), "bool false: " + f);
        bad("enable_hashjoin", "maybe", "expected true/false");
        bad("enable_hashjoin", "", "expected true/false");
        // int with limits (inlist_threshold 2..2147483647, query_timeout 0..2147483)
        check(ok("inlist_threshold", "2").equals("2"), "int at min");
        check(ok("inlist_threshold", "2147483647").equals("2147483647"), "int at max");
        check(ok("inlist_threshold", "+10").equals("10"), "int with sign");
        bad("inlist_threshold", "1", "below the minimum 2");
        bad("inlist_threshold", "2147483648", "above the maximum");
        bad("inlist_threshold", "99999999999999999999999", "outside the 64-bit integer range");
        bad("inlist_threshold", "9223372036854775808", "outside the 64-bit integer range");
        bad("factrel_size_threshold", "1e999999999", "finite decimal");
        bad("factrel_size_threshold", "1e2147483648", "finite decimal");
        bad("factrel_size_threshold", "-1e999999999", "finite decimal");
        check(ok("factrel_size_threshold", "1e20").equals("1e20"), "number >= 1e15 uses the e form: " + ok("factrel_size_threshold", "1e20"));
        check(ok("factrel_size_threshold", "123456789012345").equals("123456789012345"), "integral below 1e15 is digits");
        bad("inlist_threshold", "3.5", "decimal integer");
        bad("inlist_threshold", "1e3", "decimal integer");
        bad("inlist_threshold", "5; DROP", "decimal integer");
        check(ok("query_timeout", "0").equals("0"), "query_timeout 0");
        bad("query_timeout", "-1", "below the minimum 0");
        bad("query_timeout", "2147484", "above the maximum 2147483");
        // number (factrel_size_threshold min 1000, no max)
        check(ok("factrel_size_threshold", "1000").equals("1000"), "number at min");
        check(ok("factrel_size_threshold", "1500.50").equals("1.5005e3"), "non-integral number in e form: " + ok("factrel_size_threshold", "1500.50"));
        check(ok("factrel_size_threshold", "1e8").equals("100000000"), "number exponent, plain output");
        bad("factrel_size_threshold", "999.99", "below the minimum 1000");
        bad("factrel_size_threshold", "NaN", "finite decimal");
        bad("factrel_size_threshold", "Infinity", "finite decimal");
        bad("factrel_size_threshold", "1,5", "finite decimal");
        // enum
        check(ok("priority", "low").equals("LOW"), "enum is case-insensitive, upper case");
        check(ok("priority", "Critical").equals("CRITICAL"), "enum allowed spelling");
        bad("priority", "URGENT", "expected one of");
        bad("priority", "LOW; DROP TABLE t", "expected one of");
        // string (max_length 512, printable ASCII)
        check(ok("client_application_name", "Finance ETL").equals("Finance ETL"), "string plain");
        char[] max = new char[512]; Arrays.fill(max, 'a');
        check(ok("client_application_name", new String(max)).length() == 512, "string at max_length");
        bad("client_application_name", new String(max) + "a", "longer than 512");
        bad("client_application_name", "tab\there", "printable ASCII");
        bad("client_application_name", "café", "printable ASCII");
        bad("client_application_name", "line\nbreak", "printable ASCII");
        // timezone
        check(ok("time_zone", "Europe/Warsaw").equals("Europe/Warsaw"), "timezone IANA name");
        check(ok("time_zone", "europe/warsaw").equals("Europe/Warsaw"), "timezone is case-insensitive, canonical spelling");
        check(ok("time_zone", "UTC").equals("UTC"), "timezone UTC is accepted");
        bad("time_zone", "+05:30", "offset is not allowed");
        bad("time_zone", "-02:00", "offset is not allowed");
        bad("time_zone", "Mars/Olympus", "not an IANA time zone");
        bad("time_zone", "", "offset is not allowed");
        for (String z : new String[]{"Etc/GMT+5", "Etc/GMT-3", "GMT0", "Etc/UTC+1", "UTC+05:30", "Etc/GMT0", "5"})
            bad("time_zone", z, "offset is not allowed");
        check(ok("time_zone", "Etc/UTC").equals("Etc/UTC"), "Etc/UTC accepted");
        check(ok("time_zone", "America/Argentina/Buenos_Aires").equals("America/Argentina/Buenos_Aires"), "deep zone accepted");
    }

    // ---- unknown name and inactive row -------------------------------------

    static void unknownAndInactive() {
        expectError("unknown name", () -> resolve(Collections.emptyMap(), map("no_such_thing", "1")),
            "unknown session setting 'no_such_thing' (from connection property session.no_such_thing)");
        expectError("inactive row", () -> resolve(Collections.emptyMap(), map("enable_hashagg", "on")),
            "session setting 'enable_hashagg' is not enabled: ", "(from connection property session.enable_hashagg)");
        expectError("needs-implementation row", () -> resolve(map("SMARTWIRE_SESSION_DATESTYLE", "ISO"), null),
            "session setting 'DATESTYLE' is not enabled: ", "(from environment variable SMARTWIRE_SESSION_DATESTYLE)");
        try {
            String reason = row("enable_hashagg").reasonExcluded;
            check(reason != null && !reason.isEmpty(), "the inactive row has a reason_excluded");
            resolve(Collections.emptyMap(), map("enable_hashagg", "on"));
        } catch (SQLException e) {
            try { check(e.getMessage().contains(row("enable_hashagg").reasonExcluded), "the error carries reason_excluded"); }
            catch (SQLException x) { check(false, x.toString()); }
        }
    }

    // ---- quoting -------------------------------------------------------------

    /** The statement with every '...' literal removed (with '' inside). */
    static String outsideLiterals(String sql) {
        return sql.replaceAll("'([^']|'')*'", "''");
    }

    static void quoting() throws Exception {
        String evil = "x'; DROP TABLE t; --";
        SessionSettings.Resolved r = resolve(Collections.emptyMap(), map("client_application_name", evil));
        String sql = find(r, "client_application_name").sql();
        check(sql.equals("SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'"), "one literal, quote doubled: " + sql);
        check(!outsideLiterals(sql).toUpperCase().contains("DROP"), "DROP is never outside the literal: " + sql);
        check(outsideLiterals(sql).equals("SET CLIENT_APPLICATION_NAME TO ''"), "exactly one literal: " + outsideLiterals(sql));
        // Every non-string type refuses the same text rather than quoting it.
        for (String n : new String[]{"enable_hashjoin", "inlist_threshold", "factrel_size_threshold", "priority", "time_zone"})
            expectError("injection in " + n, () -> resolve(Collections.emptyMap(), map(n, evil)), "invalid value", n);
    }

    // ---- sources and precedence ----------------------------------------------

    static void precedence() throws Exception {
        Path machine = file("machine.conf", String.join("\n",
            "# machine file", "; also a comment", "[default]",
            "client_application_name = machine", "client_user_id = machine", "client_workstation_name = machine",
            "client_accounting_string = machine", "priority = normal",
            "[NZ1.EXAMPLE.COM:5480/sales]", "inlist_threshold = 50",
            "[other.example.com:5480/SALES]", "inlist_threshold = 60", ""));
        Path user = file("user.conf", String.join("\n",
            "[nz1.example.com:5480/SALES]", "client_user_id = user-target",
            "[default]", "client_user_id = user-default", "client_workstation_name = user",
            "client_accounting_string = user", "time_zone = Europe/Warsaw", ""));
        Map<String, String> env = map(
            SessionSettings.ENV_MACHINE_FILE, machine.toString(),
            SessionSettings.ENV_USER_FILE, user.toString(),
            "SMARTWIRE_SESSION_CLIENT_WORKSTATION_NAME", "env",
            "SMARTWIRE_SESSION_client-accounting-string", "env",
            "SMARTWIRE_SESSION_QUERY_TIMEOUT", "30");
        SessionSettings.Resolved r = resolve(env, map("client.accounting.string", "conn"));
        check(find(r, "client_application_name").value.equals("machine"), "machine file alone");
        check(find(r, "client_application_name").source.equals("machine file " + machine + " line 4"), "source names file and line: " + find(r, "client_application_name").source);
        check(find(r, "client_user_id").value.equals("user-target"), "user > machine, and target section wins over [default] in the same file");
        check(find(r, "client_workstation_name").value.equals("env"), "environment > user");
        check(find(r, "client_workstation_name").source.equals("environment variable SMARTWIRE_SESSION_CLIENT_WORKSTATION_NAME"), "env source");
        check(find(r, "client_accounting_string").value.equals("conn"), "connection > environment");
        check(find(r, "client_accounting_string").source.equals("connection property session.client.accounting.string"), "connection source");
        check(find(r, "inlist_threshold").value.equals("50"), "target section matched case-insensitively; other host ignored");
        check(find(r, "priority").value.equals("NORMAL"), "enum from file");
        check(find(r, "time_zone").value.equals("Europe/Warsaw"), "timezone from user file");
        check(r.queryTimeoutSeconds == 30 && r.queryTimeoutSource.startsWith("environment"), "query_timeout is a client row, from env");
        check(find(r, "query_timeout") == null, "query_timeout is never sent as SQL");
        // rule_order
        List<Integer> orders = new ArrayList<>();
        for (SessionSettings.Applied a : r.statements) orders.add(a.row.ruleOrder);
        List<Integer> sorted = new ArrayList<>(orders); Collections.sort(sorted);
        check(orders.equals(sorted) && orders.get(0) == 10, "statements in rule_order: " + orders);
        // The URL form and Properties both feed session.* keys; Properties win.
        Properties props = new Properties();
        props.setProperty("session.priority", "high");
        SmartWireDriver.Params p = SmartWireDriver.parse(
            "jdbc:smartwire://h:5480/DB?session.priority=low&session.time_zone=UTC&user=u", props);
        check("high".equals(p.session.get("priority")) && "UTC".equals(p.session.get("time_zone")) && "u".equals(p.user),
            "URL and Properties session.* keys, Properties last: " + p.session);
        // An empty file variable switches that file off.
        SessionSettings.Resolved off = resolve(map(SessionSettings.ENV_MACHINE_FILE, "", SessionSettings.ENV_USER_FILE, ""), null);
        check(off.isEmpty(), "both files off and nothing else: no settings");
        // A missing file is not an error.
        SessionSettings.Resolved missing = resolve(map(SessionSettings.ENV_USER_FILE, tmp.resolve("nope.conf").toString()), null);
        check(missing.isEmpty(), "a missing file is not an error");
    }

    // ---- file errors and POSIX checks ----------------------------------------

    static void fileErrors() throws Exception {
        Path badLine = file("bad.conf", "[default]\n\ntime_zone Europe/Warsaw\n");
        expectError("unparsable line", () -> resolve(map(SessionSettings.ENV_USER_FILE, badLine.toString()), null),
            badLine.toString(), "line 3");
        Path noSection = file("nosec.conf", "time_zone = UTC\n");
        expectError("setting outside a section", () -> resolve(map(SessionSettings.ENV_USER_FILE, noSection.toString()), null),
            noSection.toString(), "line 1", "section");
        Path badSection = file("badsec.conf", "[whatever]\ntime_zone = UTC\n");
        expectError("bad section", () -> resolve(map(SessionSettings.ENV_USER_FILE, badSection.toString()), null),
            badSection.toString(), "line 1");
        Path badValue = file("badval.conf", "[default]\ntime_zone = +05:30\n");
        expectError("bad value in a file", () -> resolve(map(SessionSettings.ENV_USER_FILE, badValue.toString()), null),
            "user file " + badValue + " line 2", "offset");
        if (Files.getFileAttributeView(tmp, java.nio.file.attribute.PosixFileAttributeView.class) == null) {
            System.out.println("NOTE: no POSIX attributes here; the permission checks are not run");
            return;
        }
        Path gw = file("gw.conf", "[default]\ntime_zone = UTC\n");
        Files.setPosixFilePermissions(gw, PosixFilePermissions.fromString("rw-rw----"));
        expectError("group-writable machine file", () -> resolve(map(SessionSettings.ENV_MACHINE_FILE, gw.toString()), null),
            "machine file " + gw, "group-writable or world-writable");
        Path ww = file("ww.conf", "[default]\ntime_zone = UTC\n");
        Files.setPosixFilePermissions(ww, PosixFilePermissions.fromString("rw-r--rw-"));
        expectError("world-writable user file", () -> resolve(map(SessionSettings.ENV_USER_FILE, ww.toString()), null),
            "user file " + ww, "world-writable");
        Path good = file("good.conf", "[default]\ntime_zone = UTC\n");
        SessionSettings.Sources s = sources(map(SessionSettings.ENV_MACHINE_FILE, good.toString()));
        s.machineUid = 987654;
        expectError("machine file not owned by the expected uid", () -> SessionSettings.resolve(s, null, "h", 5480, "D"),
            "machine file " + good, "owned by uid " + SessionSettings.processUid(), "not by uid 987654");
        SessionSettings.Sources u = sources(map(SessionSettings.ENV_USER_FILE, good.toString()));
        u.userUid = 987655;
        // A root-owned user file is allowed (9.5), so this case needs a non-root run.
        if (SessionSettings.processUid() != 0) expectError("user file owned by another uid", () -> SessionSettings.resolve(u, null, "h", 5480, "D"),
            "user file " + good, "not by uid 987655");
        // The default owners: machine file uid 0, user file the process uid,
        // which -Duser.name cannot change (9.5).
        SessionSettings.Sources d = new SessionSettings.Sources();
        String saved = System.getProperty("user.name");
        System.setProperty("user.name", "root-impostor");
        try {
            check(d.machineUid == 0 && d.userUid() == SessionSettings.processUid(), "default owners by uid, not by user.name");
        } finally { System.setProperty("user.name", saved); }
    }

    // ---- Windows owner and ACL rules (pure functions; no Windows needed) -----

    static java.nio.file.attribute.AclEntry ace(String who, java.nio.file.attribute.AclEntryType t,
                                                java.nio.file.attribute.AclEntryPermission... perms) {
        java.nio.file.attribute.UserPrincipal up = () -> who;
        return java.nio.file.attribute.AclEntry.newBuilder().setType(t).setPrincipal(up)
            .setPermissions(perms).build();
    }

    static void windowsChecks() {
        java.nio.file.attribute.AclEntryType A = java.nio.file.attribute.AclEntryType.ALLOW,
            D = java.nio.file.attribute.AclEntryType.DENY;
        java.nio.file.attribute.AclEntryPermission R = java.nio.file.attribute.AclEntryPermission.READ_DATA;
        List<java.nio.file.attribute.AclEntry> safe = Arrays.asList(
            ace("NT AUTHORITY\\SYSTEM", A, java.nio.file.attribute.AclEntryPermission.values()),
            ace("BUILTIN\\Administrators", A, java.nio.file.attribute.AclEntryPermission.values()),
            ace("BUILTIN\\Users", A, R, java.nio.file.attribute.AclEntryPermission.READ_ATTRIBUTES),
            ace("Everyone", D, java.nio.file.attribute.AclEntryPermission.WRITE_DATA));
        for (String o : new String[]{"NT AUTHORITY\\SYSTEM", "BUILTIN\\Administrators", "NT SERVICE\\TrustedInstaller", "builtin\\administrators"})
            check(SessionSettings.windowsMachineRefusal(o, safe) == null, "trusted owner with a read-only Users ACE: " + o);
        String r = SessionSettings.windowsMachineRefusal("HOST\\alice", safe);
        check(r != null && r.contains("owned by 'HOST\\alice'"), "non-admin owner refused: " + r);
        for (java.nio.file.attribute.AclEntryPermission p : SessionSettings.WINDOWS_WRITE)
            for (String who : new String[]{"BUILTIN\\Users", "NT AUTHORITY\\Authenticated Users", "Everyone", "CREATOR OWNER", "HOST\\alice"}) {
                List<java.nio.file.attribute.AclEntry> acl = new ArrayList<>(safe);
                acl.add(ace(who, A, R, p));
                String why = SessionSettings.windowsMachineRefusal("NT AUTHORITY\\SYSTEM", acl);
                check(why != null && why.contains(who) && why.contains(p.name()), "Allow " + p + " to " + who + " refused: " + why);
            }
        // The measured ProgramData case: Users:(CI)(WD,AD) inherited by the directory.
        List<java.nio.file.attribute.AclEntry> pd = new ArrayList<>(safe);
        pd.add(java.nio.file.attribute.AclEntry.newBuilder().setType(A).setPrincipal(() -> "BUILTIN\\Users")
            .setPermissions(java.nio.file.attribute.AclEntryPermission.WRITE_DATA, java.nio.file.attribute.AclEntryPermission.APPEND_DATA)
            .setFlags(java.nio.file.attribute.AclEntryFlag.DIRECTORY_INHERIT).build());
        check(SessionSettings.windowsMachineRefusal("NT AUTHORITY\\SYSTEM", pd) != null, "inherited Users (WD,AD) on the directory refused");
        // 9.5 user file: owner may be the user or an admin account; write
        // rights only for the user and the admin accounts.
        List<java.nio.file.attribute.AclEntry> userAcl = new ArrayList<>(safe);
        userAcl.add(ace("HOST\\alice", A, java.nio.file.attribute.AclEntryPermission.values()));
        check(SessionSettings.windowsRefusal("HOST\\alice", userAcl, "alice", "HOST") == null, "user file owned by the user");
        check(SessionSettings.windowsRefusal("BUILTIN\\Administrators", userAcl, "alice", "HOST") == null,
            "user file owned by Administrators (elevated editor) passes");
        check(SessionSettings.windowsRefusal("HOST\\bob", userAcl, "alice", "HOST") != null, "user file owned by another user refused");
        List<java.nio.file.attribute.AclEntry> userBad = new ArrayList<>(userAcl);
        userBad.add(ace("Everyone", A, java.nio.file.attribute.AclEntryPermission.WRITE_DATA));
        String ub = SessionSettings.windowsRefusal("HOST\\alice", userBad, "alice", "HOST");
        check(ub != null && ub.contains("Everyone"), "user file writable by Everyone refused: " + ub);
        check(SessionSettings.windowsMachineRefusal("NT AUTHORITY\\SYSTEM", userAcl) != null,
            "the same ACL is refused for a machine file (alice may write)");
        // #111: a NULL DACL reaches Java as an empty list; refuse it.
        String nd = SessionSettings.windowsMachineRefusal("BUILTIN\\Administrators", new ArrayList<>());
        check(nd != null && nd.contains("NULL DACL"), "#111 empty ACL (NULL DACL) refused: " + nd);
        check(SessionSettings.windowsRefusal("HOST\\alice", new ArrayList<>(), "alice", "HOST") != null,
            "#111 user file with an empty ACL refused");
        // #111: an ALLOW entry that decodes to no specific right holds only
        // generic bits (GENERIC_ALL / GENERIC_WRITE); refuse it.
        List<java.nio.file.attribute.AclEntry> gen = new ArrayList<>(safe);
        gen.add(ace("BUILTIN\\Users", A));
        String g = SessionSettings.windowsMachineRefusal("BUILTIN\\Administrators", gen);
        check(g != null && g.contains("generic"), "#111 generic-only ALLOW to Users refused: " + g);
        // Measured: a new folder under C:\\ProgramData inherits CREATOR OWNER
        // (OI)(CI)(IO) GENERIC_ALL, which Java decodes to no rights. It is
        // inherit-only, so it gives no right on the folder: not refused.
        List<java.nio.file.attribute.AclEntry> io = new ArrayList<>(safe);
        io.add(java.nio.file.attribute.AclEntry.newBuilder().setType(A).setPrincipal(() -> "\\CREATOR OWNER")
            .setFlags(java.nio.file.attribute.AclEntryFlag.FILE_INHERIT, java.nio.file.attribute.AclEntryFlag.DIRECTORY_INHERIT,
                      java.nio.file.attribute.AclEntryFlag.INHERIT_ONLY).build());
        check(SessionSettings.windowsMachineRefusal("BUILTIN\\Administrators", io) == null,
            "#111 inherit-only generic CREATOR OWNER entry (ProgramData default) is not refused");
        List<java.nio.file.attribute.AclEntry> genDeny = new ArrayList<>(safe);
        genDeny.add(ace("BUILTIN\\Users", D));
        check(SessionSettings.windowsMachineRefusal("BUILTIN\\Administrators", genDeny) == null,
            "#111 a generic-only DENY entry is not refused");
        List<java.nio.file.attribute.AclEntry> genAdmin = new ArrayList<>(safe);
        genAdmin.add(ace("BUILTIN\\Administrators", A));
        check(SessionSettings.windowsMachineRefusal("BUILTIN\\Administrators", genAdmin) == null,
            "#111 a generic-only entry for a trusted account is not refused");
        check(SessionSettings.windowsIsCurrentUser("HOST\\alice", "alice", "HOST"), "user file owner DOMAIN\\user");
        check(SessionSettings.windowsIsCurrentUser("alice", "Alice", null), "user file owner without domain");
        check(!SessionSettings.windowsIsCurrentUser("OTHER\\alice", "alice", "HOST"), "same name, other domain refused");
        check(!SessionSettings.windowsIsCurrentUser("BUILTIN\\Administrators", "alice", "HOST"), "user file owned by Administrators refused");
    }

    // ---- links, reparse points and check-then-read --------------------------

    static void linksAndRaces() throws Exception {
        Path real = file("real.conf", "[default]\ntime_zone = UTC\n");
        Path link = tmp.resolve("link.conf");
        try {
            Files.createSymbolicLink(link, real);
        } catch (UnsupportedOperationException | IOException e) {
            System.out.println("NOTE: symbolic links not available here: " + e);
            return;
        }
        expectError("symlinked file", () -> resolve(map(SessionSettings.ENV_USER_FILE, link.toString()), null),
            "user file " + link, "is a symbolic link");
        Path dangling = tmp.resolve("dangling.conf");
        Files.createSymbolicLink(dangling, tmp.resolve("absent.conf"));
        expectError("dangling symlink is not 'missing'", () -> resolve(map(SessionSettings.ENV_USER_FILE, dangling.toString()), null),
            "is a symbolic link");
        Path realDir = Files.createDirectory(tmp.resolve("realdir"));
        Path inDir = realDir.resolve("s.conf");
        Files.write(inDir, "[default]\ntime_zone = UTC\n".getBytes(StandardCharsets.UTF_8));
        Files.setPosixFilePermissions(inDir, PosixFilePermissions.fromString("rw-------"));
        Path linkDir = tmp.resolve("linkdir");
        Files.createSymbolicLink(linkDir, realDir);
        expectError("file in a symlinked directory", () -> resolve(map(SessionSettings.ENV_USER_FILE, linkDir.resolve("s.conf").toString()), null),
            "its directory", "is a symbolic link");
        check(resolve(map(SessionSettings.ENV_USER_FILE, inDir.toString()), null).statements.size() == 1, "the same file by its real path is read");
        Path dir = Files.createDirectory(tmp.resolve("adir.conf"));
        expectError("a directory as the file", () -> resolve(map(SessionSettings.ENV_USER_FILE, dir.toString()), null), "not a regular file");
        // Identity comparison (pure).
        java.nio.file.attribute.BasicFileAttributes a = Files.readAttributes(real, java.nio.file.attribute.BasicFileAttributes.class);
        check(SessionSettings.changed(a, a, a.size(), a.size()) == null, "same attributes: no change");
        java.nio.file.attribute.BasicFileAttributes other = Files.readAttributes(inDir, java.nio.file.attribute.BasicFileAttributes.class);
        String d = SessionSettings.changed(a, other, a.size(), a.size());
        check(d != null && d.contains("file key"), "a swapped file is refused: " + d);
        check(String.valueOf(SessionSettings.changed(a, a, a.size() + 1, a.size())).contains("read"), "a channel size difference is refused");
        Files.write(real, "[default]\ntime_zone = Europe/Warsaw\n".getBytes(StandardCharsets.UTF_8));
        java.nio.file.attribute.BasicFileAttributes grown = Files.readAttributes(real, java.nio.file.attribute.BasicFileAttributes.class);
        check(String.valueOf(SessionSettings.changed(a, grown, a.size(), a.size())).contains("size"), "a rewritten file is refused");
        posixDirs110();
    }

    /** #110: on POSIX every directory up to "/" must be owned by root or the
     *  expected uid and not group- or world-writable without the sticky bit,
     *  so no other user can exchange the file between the check and the read. */
    static void posixDirs110() throws Exception {
        check(SessionSettings.posixDirVerdict(0, 0755, 1000) == null, "#110 root-owned 0755 directory passes");
        check(SessionSettings.posixDirVerdict(1000, 0700, 1000) == null, "#110 own 0700 directory passes");
        check(SessionSettings.posixDirVerdict(0, 01777, 1000) == null, "#110 sticky 1777 (/tmp) passes");
        check(SessionSettings.posixDirVerdict(0, 0775, 1000) != null, "#110 group-writable directory refused");
        check(SessionSettings.posixDirVerdict(0, 0757, 0) != null, "#110 world-writable directory refused");
        check(SessionSettings.posixDirVerdict(2000, 0755, 1000) != null, "#110 directory of another uid refused");
        if (Files.getFileAttributeView(tmp, java.nio.file.attribute.PosixFileAttributeView.class) == null) return;
        Path shared = Files.createDirectory(tmp.resolve("shared110"));
        Path f = shared.resolve("s.conf");
        Files.write(f, "[default]\ntime_zone = UTC\n".getBytes(StandardCharsets.UTF_8));
        Files.setPosixFilePermissions(f, PosixFilePermissions.fromString("rw-------"));
        check(resolve(map(SessionSettings.ENV_USER_FILE, f.toString()), null).statements.size() == 1,
            "#110 a file in a private directory is read");
        Files.setPosixFilePermissions(shared, PosixFilePermissions.fromString("rwxrwxr-x"));
        expectError("#110 a file in a group-writable directory", () -> resolve(map(SessionSettings.ENV_USER_FILE, f.toString()), null),
            "the directory " + shared.toRealPath(), "group-writable");
        Path sub = Files.createDirectory(shared.resolve("sub"));
        Path g = sub.resolve("s.conf");
        Files.copy(f, g);
        Files.setPosixFilePermissions(g, PosixFilePermissions.fromString("rw-------"));
        expectError("#110 a group-writable grandparent directory", () -> resolve(map(SessionSettings.ENV_USER_FILE, g.toString()), null),
            "the directory " + shared.toRealPath());
        // A symbolic link in a group-writable directory, to a private
        // directory: the real chain passes, but a co-user could repoint the
        // link, so the configured path is refused.
        Path priv = Files.createDirectory(tmp.resolve("priv110"));
        Path inner = Files.createDirectory(priv.resolve("x"));
        Path h = inner.resolve("s.conf");
        Files.copy(f, h);
        Files.setPosixFilePermissions(h, PosixFilePermissions.fromString("rw-------"));
        check(resolve(map(SessionSettings.ENV_USER_FILE, h.toString()), null).statements.size() == 1,
            "#110 the private file by its real path is read");
        Path hop = Files.createSymbolicLink(sub.resolve("hop"), priv);
        expectError("#110 a link in a group-writable directory on the configured path",
            () -> resolve(map(SessionSettings.ENV_USER_FILE, hop.resolve("x").resolve("s.conf").toString()), null),
            "the directory " + shared);
        // A link in a private directory: accepted, and the driver reads the
        // canonical path.
        Path safeHop = Files.createSymbolicLink(tmp.resolve("hop110"), priv);
        Path viaHop = safeHop.resolve("x").resolve("s.conf");
        check(SessionSettings.canonical(null, viaHop, "user file", SessionSettings.processUid()).equals(h.toRealPath()),
            "#110 the driver uses the canonical path of a file reached through a safe link");
        check(resolve(map(SessionSettings.ENV_USER_FILE, viaHop.toString()), null).statements.size() == 1,
            "#110 a file reached through a safe link is read");
        expectError("#110 '..' in the configured path",
            () -> resolve(map(SessionSettings.ENV_USER_FILE, safeHop.toString() + "/x/../x/s.conf"), null), "'.' or '..'");
        Files.setPosixFilePermissions(shared, PosixFilePermissions.fromString("rwx------"));
    }

    static void plainCancelWarning() throws Exception {
        java.util.logging.Logger log = java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc");
        List<String> seen = Collections.synchronizedList(new ArrayList<>());
        java.util.logging.Handler h = new java.util.logging.Handler() {
            @Override public void publish(java.util.logging.LogRecord r) {
                if (r.getLevel() == java.util.logging.Level.WARNING && r.getMessage().contains("plaintext")) seen.add(r.getMessage());
            }
            @Override public void flush() { }
            @Override public void close() { }
        };
        log.addHandler(h);
        try (FakeServer f = new FakeServer(); SmartWireConnection c = connect(f, Collections.emptyMap(), null)) {
            check(!c.warnPlainCancelOnce(false), "no warning on a plaintext session");
            check(c.warnPlainCancelOnce(true), "the first cancel on a TLS session warns");
            check(!c.warnPlainCancelOnce(true) && !c.warnPlainCancelOnce(true), "later cancels do not warn again");
            check(seen.size() == 1 && seen.get(0).contains("cancel key"), "exactly one WARNING record: " + seen);
        } finally {
            log.removeHandler(h);
        }
    }

    // ---- site catalog --------------------------------------------------------

    static void siteCatalog() throws Exception {
        Path off = file("site-off.json", "{\"version\":1,\"settings\":[{\"rule_order\":10,\"name\":\"time_zone\",\"aliases\":[\"timezone\"],"
            + "\"apply\":\"set\",\"sql_template\":\"SET TIME ZONE {value}\",\"show\":\"TIME ZONE\",\"type\":\"timezone\","
            + "\"allowed\":null,\"min\":null,\"max\":null,\"max_length\":null,\"is_active\":false,\"status\":\"rejected\","
            + "\"reason_excluded\":\"site policy: the zone comes from the server\"}]}");
        expectError("a site row switches time_zone off", () -> resolve(map(SessionSettings.ENV_CATALOG, off.toString()), map("timezone", "UTC")),
            "session setting 'timezone' is not enabled: site policy: the zone comes from the server");
        check(resolve(Collections.emptyMap(), map("timezone", "UTC")).statements.size() == 1, "without the site file the row is on");

        Path add = file("site-add.json", "{\"version\":1,\"settings\":[{\"rule_order\":500,\"name\":\"site_knob\",\"aliases\":[\"knob\"],"
            + "\"apply\":\"set\",\"sql_template\":\"SET SITE_KNOB TO {value}\",\"show\":\"SITE_KNOB\",\"type\":\"int\","
            + "\"allowed\":null,\"min\":1,\"max\":9,\"max_length\":null,\"is_active\":true,\"status\":\"enabled\",\"reason_excluded\":null}]}");
        SessionSettings.Resolved r = resolve(map(SessionSettings.ENV_CATALOG, add.toString()), map("knob", "7", "priority", "low"));
        check(find(r, "site_knob") != null && find(r, "site_knob").sql().equals("SET SITE_KNOB TO 7"), "a site row adds a setting");
        check(r.statements.get(r.statements.size() - 1).row.name.equals("site_knob"), "a site row sorts by its rule_order");
        expectError("site row limits", () -> resolve(map(SessionSettings.ENV_CATALOG, add.toString()), map("knob", "10")), "above the maximum 9");
        expectError("without the site file the name is unknown", () -> resolve(Collections.emptyMap(), map("knob", "7")), "unknown session setting 'knob'");

        expectError("missing site catalog", () -> resolve(map(SessionSettings.ENV_CATALOG, tmp.resolve("none.json").toString()), null),
            "cannot read the site catalog", "none.json");
        Path broken = file("broken.json", "{\"settings\": [ {\"name\": }");
        expectError("malformed site catalog", () -> resolve(map(SessionSettings.ENV_CATALOG, broken.toString()), null),
            "broken.json", "not valid JSON");
    }

    // ---- a fake NPS: handshake, BackendKeyData, simple queries, cancel -------

    static final class FakeServer implements AutoCloseable {
        static final int PID = 4242, KEY = 0x5EC12E7;
        final ServerSocket srv = new ServerSocket(0, 50, java.net.InetAddress.getLoopbackAddress());
        final List<String> queries = Collections.synchronizedList(new ArrayList<>());
        final List<byte[]> cancels = Collections.synchronizedList(new ArrayList<>());
        final java.util.concurrent.CountDownLatch cancelled = new java.util.concurrent.CountDownLatch(1);
        volatile Socket session;
        /** Statements that fail with this server error. */
        final Map<String, String> errors = new HashMap<>();
        volatile boolean sendKey = true;

        FakeServer() throws IOException {
            Thread t = new Thread(() -> {
                try {
                    while (true) {
                        Socket s = srv.accept();
                        if (session == null) { session = s; Thread h = new Thread(() -> serve(s)); h.setDaemon(true); h.start(); }
                        else readCancel(s);
                    }
                } catch (IOException closed) { /* done */ }
            });
            t.setDaemon(true);
            t.start();
        }

        int port() { return srv.getLocalPort(); }

        void readCancel(Socket s) {
            try (Socket c = s) {
                c.setSoTimeout(2000);
                byte[] b = new DataInputStream(c.getInputStream()).readNBytes(16);
                cancels.add(b);
                cancelled.countDown();
            } catch (IOException e) { cancels.add(new byte[0]); }
        }

        static void msg(OutputStream o, char type, String body) throws IOException {
            byte[] b = body.getBytes(StandardCharsets.UTF_8);
            o.write(type); o.write(new byte[4]);
            o.write(new byte[]{(byte) (b.length >>> 24), (byte) (b.length >>> 16), (byte) (b.length >>> 8), (byte) b.length});
            o.write(b);
        }

        void serve(Socket s) {
            try {
                DataInputStream in = new DataInputStream(s.getInputStream());
                OutputStream out = s.getOutputStream();
                while (true) {   // handshake: 'N' to every frame until CLIENT_DONE
                    int len = in.readInt();
                    byte[] body = in.readNBytes(len - 4);
                    int op = ((body[0] & 0xFF) << 8) | (body[1] & 0xFF);
                    if (op == 1000) break;
                    out.write('N'); out.flush();
                }
                out.write('R'); out.write(new byte[4]);                      // AUTH_OK
                if (sendKey) {
                    out.write('K'); out.write(new byte[8]);                  // marker + length
                    out.write(new byte[]{0, 0, (byte) (PID >>> 8), (byte) PID,
                        (byte) (KEY >>> 24), (byte) (KEY >>> 16), (byte) (KEY >>> 8), (byte) KEY});
                }
                out.write('Z'); out.write(new byte[8]);
                out.flush();
                while (true) {
                    int p = in.read();
                    if (p < 0) return;
                    in.readNBytes(4);
                    java.io.ByteArrayOutputStream q = new java.io.ByteArrayOutputStream();
                    int c;
                    while ((c = in.read()) > 0) q.write(c);
                    String sql = q.toString(StandardCharsets.UTF_8);
                    queries.add(sql);
                    if (sql.equals("FAILLATER")) {
                        // 4 s: well after the 1 s timer, also on a loaded CI runner.
                        Thread.sleep(4000);
                        msg(out, 'E', "ERROR:  something else went wrong");
                    } else if (sql.equals("DELAY")) {
                        Thread.sleep(1300);
                        msg(out, 'C', "SET VARIABLE");
                    } else if (sql.equals("SLOW2")) {
                        // Ends normally after 2 s unless a cancel arrives.
                        if (cancelled.await(2, java.util.concurrent.TimeUnit.SECONDS))
                            msg(out, 'E', "ERROR:  Query was cancelled.");
                        else msg(out, 'C', "SET VARIABLE");
                    } else if (sql.equals("NOTICES")) {
                        for (int i = 1; i <= 150; i++) msg(out, 'N', "NOTICE:  n" + i);
                        msg(out, 'C', "SET VARIABLE");
                    } else if (sql.equals("SLOW11")) {
                        // #465: NPS 11.2 answers a cancelled scan with this text.
                        if (cancelled.await(20, java.util.concurrent.TimeUnit.SECONDS))
                            msg(out, 'E', "ERROR:  Transaction rolled back by client");
                        else msg(out, 'C', "SELECT");
                    } else if (sql.equals("SLOW")) {
                        // Runs until a CancelRequest arrives (at most 20 s).
                        if (cancelled.await(20, java.util.concurrent.TimeUnit.SECONDS))
                            msg(out, 'E', "ERROR:  Query was cancelled.");
                        else msg(out, 'C', "SELECT");
                    } else if (errors.containsKey(sql)) {
                        msg(out, 'E', errors.get(sql));
                    } else if (sql.startsWith("SELECT")) {
                        out.write('T'); out.write(new byte[4]);
                        byte[] t = {0, 1, 'x', 0, 0, 0, 0, 23, 0, 4, 0, 0, 0, 0, 0};
                        out.write(new byte[]{0, 0, 0, (byte) t.length}); out.write(t);
                        out.write('D'); out.write(new byte[4]);
                        byte[] d = {(byte) 0x80, 0, 0, 0, 5, '1'};
                        out.write(new byte[]{0, 0, 0, (byte) d.length}); out.write(d);
                        msg(out, 'C', "SELECT");
                    } else {
                        msg(out, 'C', "SET VARIABLE");
                    }
                    out.write('Z'); out.write(new byte[8]);
                    out.flush();
                }
            } catch (Exception e) { /* client closed */ }
        }

        /** True when the client closed the session socket (EOF within 2 s). */
        boolean sessionClosedByClient() throws Exception {
            Thread.sleep(100);
            for (int i = 0; i < 20; i++) {
                if (session != null && session.isClosed()) return true;
                try {
                    session.setSoTimeout(100);
                    if (session.getInputStream().read() < 0) return true;
                } catch (java.net.SocketTimeoutException e) { /* still open */ }
                catch (IOException e) { return true; }
            }
            return false;
        }

        @Override public void close() throws IOException { srv.close(); if (session != null) session.close(); }
    }

    // ---- 9.1 catalog rules ---------------------------------------------------

    static String row(String name, String apply, String template, String type, String allowed, String aliases) {
        return "{\"rule_order\":600,\"name\":\"" + name + "\",\"aliases\":[" + aliases + "],\"apply\":\"" + apply + "\","
            + "\"sql_template\":" + (template == null ? "null" : "\"" + template.replace("\"", "\\\"") + "\"")
            + ",\"show\":null,\"type\":\"" + type + "\",\"allowed\":" + allowed
            + ",\"min\":null,\"max\":null,\"max_length\":64,\"is_active\":true,\"status\":\"enabled\",\"reason_excluded\":null}";
    }

    static Path site(String name, String... rows) throws IOException {
        return file(name, "{\"version\":1,\"settings\":[" + String.join(",", rows) + "]}");
    }

    static void siteError(String what, Path site, String... parts) {
        expectError(what, () -> resolve(map(SessionSettings.ENV_CATALOG, site.toString()), null), parts);
    }

    static void catalogRules() throws Exception {
        String[][] badTemplates = {
            {"SET X TO {value} {value}", "exactly once"}, {"SET X TO 1", "exactly once"},
            {"SELECT {value}", "must start with"}, {"DROP TABLE t {value}", "must start with"},
            {"SET X TO {value}; DROP TABLE t", "must not contain"}, {"SET X TO '{value}'", "must not contain"},
            {"SET X TO {value} -- c", "must not contain"}, {"SET X TO {value} /* c */", "must not contain"},
            {"SET X TO \"{value}\"", "must not contain"}};
        int i = 0;
        for (String[] t : badTemplates)
            siteError("template " + t[0], site("tpl" + i++ + ".json", row("site_x", "set", t[0], "int", "null", "")), "sql_template", t[1]);
        check(resolve(map(SessionSettings.ENV_CATALOG, site("tplok.json", row("site_x", "set", "alter session set X to {value}", "int", "null", "")).toString()),
            map("site_x", "4")).statements.size() == 1, "a lower-case ALTER SESSION SET template is accepted");
        siteError("enum word with a space", site("en1.json", row("site_e", "set", "SET E TO {value}", "enum", "[\"LOW\",\"A B\"]", "")),
            "allowed value 'A B'");
        siteError("enum word with a quote", site("en2.json", row("site_e", "set", "SET E TO {value}", "enum", "[\"X'Y\"]", "")),
            "allowed value 'X'Y'");
        siteError("enum word with a semicolon", site("en3.json", row("site_e", "set", "SET E TO {value}", "enum", "[\"A;DROP\"]", "")),
            "must match ^[A-Za-z0-9_]+$");
        siteError("client row other than query_timeout", site("cl.json", row("site_c", "client", null, "int", "null", "")),
            "session setting 'site_c': apply=client is not implemented by this driver");
        // A client row that replaces query_timeout by its name is accepted.
        check(resolve(map(SessionSettings.ENV_CATALOG, site("qt.json", row("query_timeout", "client", null, "int", "null", "")).toString()),
            map("query_timeout", "5")).queryTimeoutSeconds == 5, "a site query_timeout client row is accepted");
        siteError("alias collides with a shipped name", site("co1.json", row("site_y", "set", "SET Y TO {value}", "int", "null", "\"time-zone\"")),
            "collide on the name 'time_zone'");
        siteError("alias collides with a shipped alias", site("co2.json", row("site_y", "set", "SET Y TO {value}", "int", "null", "\"TimeZone\"")),
            "collide on the name 'timezone'");
        siteError("two site rows collide", site("co3.json", row("site_a", "set", "SET A TO {value}", "int", "null", "\"k\""),
            row("site_b", "set", "SET B TO {value}", "int", "null", "\"K\"")), "collide on the name 'k'");
        check(resolve(map(SessionSettings.ENV_CATALOG, site("co4.json", row("Time-Zone", "set", "SET Y TO {value}", "int", "null", "")).toString()), map("time_zone", "3")).statements.get(0).sql().equals("SET Y TO 3"), "9.9.6: a normalised spelling of a shipped name replaces it");
        siteError("huge rule_order", file("ro.json", "{\"settings\":[" + row("site_r", "set", "SET R TO {value}", "int", "null", "").replace("\"rule_order\":600", "\"rule_order\":1e999999999") + "]}"),
            "rule_order must be an integer");
    }

    static void siteTrustAndCache() throws Exception {
        if (Files.getFileAttributeView(tmp, java.nio.file.attribute.PosixFileAttributeView.class) == null) return;
        Path ok = site("trust.json", row("site_t", "set", "SET T TO {value}", "int", "null", ""));
        Files.setPosixFilePermissions(ok, PosixFilePermissions.fromString("rw-rw-r--"));
        siteError("group-writable site catalog", ok, "site catalog " + ok, "group-writable");
        Files.setPosixFilePermissions(ok, PosixFilePermissions.fromString("rw-r--r--"));
        SessionSettings.Sources s = sources(map(SessionSettings.ENV_CATALOG, ok.toString()));
        s.machineUid = 987654;
        expectError("site catalog not owned by root", () -> SessionSettings.resolve(s, null, "h", 5480, "D"), "site catalog " + ok, "not by uid 987654");
        Path ln = tmp.resolve("trust-link.json");
        Files.createSymbolicLink(ln, ok);
        siteError("symlinked site catalog", ln, "site catalog " + ln, "symbolic link");
        expectError("relative site catalog path", () -> resolve(map(SessionSettings.ENV_CATALOG, "rel.json"), null), "absolute path");
        // 9.8: parsed once until path, size or mtime changes; shipped catalog once.
        int before = SessionSettings.siteParses;
        resolve(map(SessionSettings.ENV_CATALOG, ok.toString()), map("site_t", "1"));
        resolve(map(SessionSettings.ENV_CATALOG, ok.toString()), map("site_t", "2"));
        check(SessionSettings.siteParses == before + 1, "the site catalog is parsed once for the same file: " + (SessionSettings.siteParses - before));
        Files.write(ok, (new String(Files.readAllBytes(ok), StandardCharsets.UTF_8) + " ").getBytes(StandardCharsets.UTF_8));
        resolve(map(SessionSettings.ENV_CATALOG, ok.toString()), map("site_t", "3"));
        check(SessionSettings.siteParses == before + 2, "a changed site catalog is parsed again");
        check(SessionSettings.shippedCatalog() == SessionSettings.shippedCatalog(), "the shipped catalog is loaded once per process");
    }

    // ---- 9.2 names given twice ------------------------------------------------

    static void givenTwice() throws Exception {
        Properties props = new Properties();
        props.setProperty("session.timezone", "UTC");
        props.setProperty("session.time-zone", "UTC");
        SmartWireDriver.Params p = SmartWireDriver.parse("jdbc:smartwire://h:5480/D", props);
        expectError("alias and name in Properties", () -> SessionSettings.resolve(sources(Collections.emptyMap()), p.session, "h", 5480, "D"),
            "session setting 'time_zone' is given twice in the connection properties (as '");
        SmartWireDriver.Params u = SmartWireDriver.parse("jdbc:smartwire://h:5480/D?session.timezone=UTC&session.time_zone=UTC", null);
        expectError("alias and name in the URL", () -> SessionSettings.resolve(sources(Collections.emptyMap()), u.session, "h", 5480, "D"),
            "is given twice in the connection properties (as 'timezone' and 'time_zone')");
        expectError("alias and name in the environment", () -> resolve(map("SMARTWIRE_SESSION_TIMEZONE", "UTC", "SMARTWIRE_SESSION_TIME_ZONE", "UTC"), null),
            "session setting 'time_zone' is given twice in the environment (as 'TIMEZONE' and 'TIME_ZONE')");
        Path f = file("twice.conf", "[default]\ntimezone = UTC\ntime_zone = UTC\n");
        expectError("twice in one section", () -> resolve(map(SessionSettings.ENV_USER_FILE, f.toString()), null),
            "is given twice in the user file " + f + " section [default] (as 'timezone' and 'time_zone')");
        Path g = file("twice-ok.conf", "[default]\ntimezone = UTC\n[nz1.example.com:5480/SALES]\ntime_zone = Europe/Warsaw\n");
        SessionSettings.Resolved r = resolve(map(SessionSettings.ENV_USER_FILE, g.toString()), null);
        check(find(r, "time_zone").value.equals("Europe/Warsaw"), "[default] alias then target name: target wins, no error");
    }

    // ---- 9.4 folder variables ------------------------------------------------

    static void folderVariables() throws Exception {
        SessionSettings.Sources s = new SessionSettings.Sources();
        s.windows = false;
        s.env = map();
        check(s.userFile() == null, "no HOME: no user file");
        s.env = map("HOME", "");
        check(s.userFile() == null, "empty HOME: no user file");
        s.env = map("HOME", "relative/dir");
        check(s.userFile() == null, "relative HOME: no user file");
        s.env = map("HOME", "/home/x");
        check(s.userFile().equals(Paths.get("/home/x/.smartwire/session.conf")), "HOME gives the user file");
        s.windows = true;
        s.env = map();
        check(s.userFile() == null && s.machineFile() == null, "Windows without APPDATA and ProgramData: no files");
        s.env = map("APPDATA", "", "ProgramData", "");
        check(s.userFile() == null && s.machineFile() == null, "Windows with empty APPDATA and ProgramData: no files");
        s.env = map(SessionSettings.ENV_USER_FILE, "rel.conf");
        expectError("relative override", s::userFile, "must be an absolute path");
    }

    // ---- 9.6 query_timeout and cancel ----------------------------------------

    static void noCancelKey() throws Exception {
        try (FakeServer f = new FakeServer()) {
            f.sendKey = false;
            try (SmartWireConnection c = connect(f, Collections.emptyMap(), null); Statement s = c.createStatement()) {
                try (ResultSet rs = s.executeQuery("SELECT 1")) { check(rs.next(), "no K and no timeout: statements run"); }
                s.setQueryTimeout(3);
                int n = f.queries.size();
                expectError("no K and a timeout", () -> s.executeQuery("SELECT 1"), SmartWireConnection.NO_CANCEL_KEY);
                check(f.queries.size() == n, "the statement was not sent");
                // 9.9.4: idle cancel() without K returns (see review99).
            }
        }
        try (FakeServer f = new FakeServer()) {
            f.sendKey = false;
            Properties props = new Properties();
            props.setProperty("session.query_timeout", "5");
            try (SmartWireConnection c = connect(f, Collections.emptyMap(), props); Statement s = c.createStatement()) {
                expectError("no K and a session query_timeout", () -> s.execute("SELECT 1"), "the server sent no cancel key");
            }
        }
    }

    /** The old guard compared the Statement object: a timer task that had
     *  already started cancelled the NEXT run of the same Statement. */
    static void lateTimerDoesNotCancelNextRun() throws Exception {
        try (FakeServer f = new FakeServer(); SmartWireConnection c = connect(f, Collections.emptyMap(), null);
             Statement s = c.createStatement()) {
            SmartWireStatement.timerHookForTests = () -> {
                try { Thread.sleep(800); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
            };
            try {
                s.setQueryTimeout(1);
                s.execute("DELAY");          // 1.3 s; the timer fires at 1 s and waits 0.8 s in the hook
                s.setQueryTimeout(0);
                long t0 = System.nanoTime();
                try {
                    s.execute("SLOW2");      // runs while the late timer task wakes up
                    check(true, "the next run ended normally");
                } catch (SQLException e) {
                    check(false, "a late timer cancelled the next run: " + e);
                }
                check((System.nanoTime() - t0) / 1e9 > 1.5, "the next run ran its full length");
                check(f.cancels.isEmpty(), "no CancelRequest was sent: " + f.cancels.size());
            } finally {
                SmartWireStatement.timerHookForTests = null;
            }
        }
    }

    /** 9.6.3: a slow cancel send must not block the end of the run. */
    static void cancelSendsOutsideTheLock() throws Exception {
        try (FakeServer f = new FakeServer(); SmartWireConnection c = connect(f, Collections.emptyMap(), null)) {
            SmartWireStatement st = (SmartWireStatement) c.createStatement();
            long run = c.beginRun(st);
            java.util.concurrent.CountDownLatch inSend = new java.util.concurrent.CountDownLatch(1);
            SmartWireConnection.beforeCancelSendForTests = () -> {
                inSend.countDown();
                try { Thread.sleep(1500); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
            };
            // #1064 (9.10.1): a cancel request goes out only while a query waits
            // for its 'Z', so a query of the run waits on the server here.
            Thread q = new Thread(() -> { try { c.wire().query("DELAY"); } catch (java.io.IOException e) { System.out.println("query: " + e); } });
            q.setDaemon(true);
            q.start();
            for (int i = 0; i < 100 && !f.queries.contains("DELAY"); i++) Thread.sleep(10);
            Thread.sleep(100);
            try {
                Thread t = new Thread(() -> { try { c.cancelRun(run); } catch (SQLException e) { System.out.println("cancel: " + e); } });
                t.start();
                check(inSend.await(2, java.util.concurrent.TimeUnit.SECONDS), "the cancel reached its send step");
                long t0 = System.nanoTime();
                c.endRun(run);
                long nextRun = c.beginRun(st);
                c.endRun(nextRun);
                double ms = (System.nanoTime() - t0) / 1e6;
                check(ms < 300, "endRun and the next beginRun do not wait for the cancel socket: " + ms + " ms");
                t.join();
                q.join(5000);
            } finally {
                SmartWireConnection.beforeCancelSendForTests = null;
            }
        }
    }

    // ---- 9.7 notices -----------------------------------------------------------

    static void noticeCap() throws Exception {
        try (FakeServer f = new FakeServer(); SmartWireConnection c = connect(f, Collections.emptyMap(), null);
             Statement s = c.createStatement()) {
            s.execute("NOTICES");
            List<String> n = c.wire().lastNotices;
            check(n.size() == 100, "at most 100 notices kept: " + n.size());
            check(n.get(0).endsWith("n51") && n.get(99).endsWith("n150"), "the last 100 are kept: " + n.get(0) + " .. " + n.get(99));
        }
    }

    static void review99() throws Exception {
        // 9.9.5 number literal examples (pure; no catalog min applies).
        String[][] lit = {{"1e15", "1e15"}, {"1.5e20", "1.5e20"}, {"1e-7", "1e-7"}, {"2.5e-10", "2.5e-10"},
            {"999999999999999", "999999999999999"}, {"-42", "-42"}, {"0", "0"}, {"0.5", "5e-1"}, {"-1500.5", "-1.5005e3"},
            {"123456789012345678", "1.2345678901234568e17"}};
        for (String[] l : lit) {
            String got = SessionSettings.numberLiteral(Double.parseDouble(l[0]));
            check(got.equals(l[1]), "number literal " + l[0] + " -> " + l[1] + " (got " + got + ")");
        }
        // 9.9.2 long input
        char[] c = new char[65]; Arrays.fill(c, '1');
        bad("inlist_threshold", new String(c), "longer than 64 characters");
        bad("factrel_size_threshold", new String(c), "longer than 64 characters");
        check(ok("inlist_threshold", "0000000000000000000000000000000000000000000000000000000000000009").equals("9"), "64 characters is accepted");
        // 9.9.6 a site row replaces a shipped row by the normalised name
        Path rep = site("rep.json", row("Priority", "set", "ALTER SESSION SET PRIORITY TO {value}", "enum", "[\"LOW\"]", ""));
        SessionSettings.Resolved r = resolve(map(SessionSettings.ENV_CATALOG, rep.toString()), map("priority", "low"));
        check(r.statements.size() == 1 && r.statements.get(0).row.name.equals("Priority"), "site row 'Priority' replaced shipped 'priority'");
        expectError("the replaced row has the site rules", () -> resolve(map(SessionSettings.ENV_CATALOG, rep.toString()), map("priority", "high")),
            "expected one of [LOW]");
        // 9.9.1 trust is re-checked on every connect, even with a cached parse
        if (Files.getFileAttributeView(tmp, java.nio.file.attribute.PosixFileAttributeView.class) != null) {
            Path t = site("retrust.json", row("site_rt", "set", "SET RT TO {value}", "int", "null", ""));
            Files.setPosixFilePermissions(t, PosixFilePermissions.fromString("rw-r--r--"));
            check(resolve(map(SessionSettings.ENV_CATALOG, t.toString()), map("site_rt", "1")).statements.size() == 1, "site catalog loads");
            Files.setPosixFilePermissions(t, PosixFilePermissions.fromString("rw-rw-rw-"));
            siteError("chmod 666 after a load", t, "world-writable");
        }
        // 9.9.4 cancel() with nothing running returns, even without a K
        try (FakeServer f = new FakeServer()) {
            f.sendKey = false;
            try (SmartWireConnection cn = connect(f, Collections.emptyMap(), null); Statement s = cn.createStatement()) {
                try { s.cancel(); check(true, "idle cancel() without K returns"); }
                catch (SQLException e) { check(false, "idle cancel() without K threw: " + e); }
            }
        }
        // 9.9.3 a failed timer cancel clears the fired flag
        try (FakeServer f = new FakeServer(); SmartWireConnection cn = connect(f, Collections.emptyMap(), null);
             Statement s = cn.createStatement()) {
            // Inject the failure: closing the server socket frees its port, and
            // another test process can take it, so the cancel could succeed.
            SmartWireConnection.beforeCancelSendForTests = () -> {
                throw new IllegalStateException("injected cancel failure", new java.net.ConnectException("Connection refused (injected)"));
            };
            java.util.logging.Logger log = java.util.logging.Logger.getLogger("biz.smartassociates.smartwire.jdbc");
            List<String> warn = Collections.synchronizedList(new ArrayList<>());
            java.util.logging.Handler h = new java.util.logging.Handler() {
                @Override public void publish(java.util.logging.LogRecord rec) {
                    if (rec.getLevel() == java.util.logging.Level.WARNING) warn.add(rec.getMessage());
                }
                @Override public void flush() { }
                @Override public void close() { }
            };
            log.addHandler(h);
            try {
                s.setQueryTimeout(1);
                s.execute("FAILLATER");
                check(false, "FAILLATER returned");
            } catch (SQLTimeoutException e) {
                check(false, "a later unrelated error was reported as a timeout: " + e);
            } catch (SQLException e) {
                check(e.getMessage().contains("something else went wrong"), "the later error is reported as itself: " + e.getMessage());
            } finally {
                SmartWireConnection.beforeCancelSendForTests = null;
            }
            // The timer thread logs after its failed connect; under load that
            // can be after the statement ended, so wait for it (up to 10 s).
            long until = System.nanoTime() + 10_000_000_000L;
            while (warn.stream().noneMatch(w -> w.contains("cancel failed")) && System.nanoTime() < until) Thread.sleep(20);
            log.removeHandler(h);
            check(warn.stream().anyMatch(w -> w.contains("cancel failed") && w.contains("cause")), "WARNING with the cause: " + warn);
        }
        // One slow cancel must not delay other timeouts (found under load):
        // the timer thread hands each cancel to its own daemon thread.
        try (FakeServer fa = new FakeServer(); FakeServer fb = new FakeServer();
             SmartWireConnection ca = connect(fa, Collections.emptyMap(), null);
             SmartWireConnection cb = connect(fb, Collections.emptyMap(), null);
             Statement sa = ca.createStatement(); Statement sb = cb.createStatement()) {
            java.util.concurrent.atomic.AtomicBoolean first = new java.util.concurrent.atomic.AtomicBoolean(true);
            SmartWireStatement.timerHookForTests = () -> {
                if (first.getAndSet(false)) { try { Thread.sleep(3000); } catch (InterruptedException e) { /* end */ } }
            };
            Thread ta = new Thread(() -> {
                try { sa.setQueryTimeout(1); sa.execute("SLOW2"); } catch (SQLException e) { /* either way */ }
            });
            ta.start();
            Thread.sleep(200);   // A's timer fires first and holds its cancel for 3 s
            long t0 = System.nanoTime();
            try {
                sb.setQueryTimeout(1);
                sb.execute("SLOW2");
                check(false, "a blocked cancel of another statement delayed this timeout: SLOW2 ran to its end");
            } catch (SQLTimeoutException e) {
                long ms = (System.nanoTime() - t0) / 1_000_000;
                check(ms < 1900, "another statement's timeout fires on time while one cancel blocks (" + ms + " ms)");
            } catch (SQLException e) {
                check(false, "unexpected error while one cancel blocks: " + e);
            } finally {
                ta.join(6000);
                SmartWireStatement.timerHookForTests = null;
            }
        }
        // CI race: the timer has fired (flag set) and its cancel is still in
        // progress when an unrelated server error ends the statement. The
        // error must stay itself: a timeout needs the flag AND the server's
        // "Query was cancelled". The hook holds the send for 1 s, so the
        // error (at 4 s) always arrives while the cancel is in progress (1 s + 5 s hold).
        try (FakeServer f = new FakeServer(); SmartWireConnection cn = connect(f, Collections.emptyMap(), null);
             Statement s = cn.createStatement()) {
            SmartWireConnection.beforeCancelSendForTests = () -> {
                try { Thread.sleep(5000); } catch (InterruptedException e) { /* end */ }
                throw new IllegalStateException("injected cancel failure", new java.net.ConnectException("Connection refused (injected)"));
            };
            try {
                s.setQueryTimeout(1);
                s.execute("FAILLATER");
                check(false, "FAILLATER returned");
            } catch (SQLTimeoutException e) {
                check(false, "an error during an in-progress cancel was reported as a timeout: " + e);
            } catch (SQLException e) {
                check(e.getMessage().contains("something else went wrong"), "an error during an in-progress cancel stays itself: " + e.getMessage());
            } finally {
                Thread.sleep(3000);   // let the timer thread finish before the hook is removed
                SmartWireConnection.beforeCancelSendForTests = null;
            }
        }
    }

    static void alignment95() throws Exception {
        Path two = file("two.conf", "[default]\ntime_zone = UTC\n[nz1.example.com:5480/SALES]\npriority = low\n"
            + "[NZ1.EXAMPLE.COM:5480/sales]\npriority = high\n");
        expectError("two matching sections", () -> resolve(map(SessionSettings.ENV_USER_FILE, two.toString()), null),
            "user file " + two, "line 3 and line 5", "both match");
        Path one = file("one.conf", "[nz1.example.com:5480/SALES]\npriority = low\n[other:5480/SALES]\npriority = high\n");
        check(find(resolve(map(SessionSettings.ENV_USER_FILE, one.toString()), null), "priority").value.equals("LOW"),
            "one matching section and another host: no error");
        if (Files.getFileAttributeView(tmp, java.nio.file.attribute.PosixFileAttributeView.class) == null) return;
        long me = SessionSettings.processUid();
        Path f = file("rootowned.conf", "[default]\ntime_zone = UTC\n");
        // Simulate both cases with the expected uid instead of chown (tests
        // may not run as root): the file's owner is "me".
        SessionSettings.Sources asRootFile = sources(map(SessionSettings.ENV_USER_FILE, f.toString()));
        if (me == 0) {
            asRootFile.userUid = 4242;   // the user is someone else; the file is root-owned
            check(SessionSettings.resolve(asRootFile, null, "h", 5480, "D").statements.size() == 1,
                "a root-owned user file is accepted for another uid");
            SessionSettings.Sources m = sources(map(SessionSettings.ENV_MACHINE_FILE, f.toString()));
            m.machineUid = 4242;
            expectError("root-owned is not a free pass for the machine file rule", () -> SessionSettings.resolve(m, null, "h", 5480, "D"),
                "not by uid 4242");
        } else {
            System.out.println("NOTE: not root, so the root-owned user file case is not exercised");
        }
        SessionSettings.Sources other = sources(map(SessionSettings.ENV_USER_FILE, f.toString()));
        other.userUid = me + 1;
        if (me != 0) expectError("user file owned by another non-root uid", () -> SessionSettings.resolve(other, null, "h", 5480, "D"),
            "not by uid " + (me + 1));
    }

    static SmartWireConnection connect(FakeServer f, Map<String, String> env, Properties props) throws SQLException {
        SmartWireDriver.Params p = SmartWireDriver.parse("jdbc:smartwire://127.0.0.1:" + f.port() + "/SALES?user=u", props);
        return new SmartWireConnection(p, sources(env));
    }

    static void failedSetClosesSocket() throws Exception {
        try (FakeServer f = new FakeServer()) {
            f.errors.put("ALTER SESSION SET PRIORITY TO CRITICAL", "ERROR:  ALTER SESSION: request exceeds maximum priority limit.");
            Properties props = new Properties();
            props.setProperty("session.time_zone", "UTC");
            props.setProperty("session.priority", "critical");
            props.setProperty("session.inlist_threshold", "9");
            expectError("a failed SET fails the connection", () -> connect(f, Collections.emptyMap(), props),
                "session setting 'priority'", "(from connection property session.priority)",
                "request exceeds maximum priority limit", "the connection is closed");
            check(f.queries.contains("SET TIME ZONE 'UTC'"), "the earlier setting ran first: " + f.queries);
            check(!f.queries.contains("SET INLIST_THRESHOLD TO 9"), "nothing runs after the failed setting: " + f.queries);
            check(f.sessionClosedByClient(), "the driver closed the socket after the failed SET");
        }
    }

    static void noRoundTripWithoutSettings() throws Exception {
        try (FakeServer f = new FakeServer(); SmartWireConnection c = connect(f, Collections.emptyMap(), null)) {
            check(f.queries.size() == 3, "no setting: only the three bootstrap statements: " + f.queries);
            // #1024: the first statement after the login names the client release (NPS 11.2 then sends JSON types).
            check(f.queries.get(0).equals("SET CLIENT_VERSION = 'Release 12.0.5.0'"), "the first session statement is SET CLIENT_VERSION: " + f.queries);
            try (Statement s = c.createStatement()) {
                check(s.getQueryTimeout() == 0, "default query timeout is 0 (no limit)");
            }
        }
        try (FakeServer f = new FakeServer()) {
            Properties props = new Properties();
            props.setProperty("session.application_name", "x'; DROP TABLE t; --");
            try (SmartWireConnection c = connect(f, Collections.emptyMap(), props)) {
                check(f.queries.size() == 4, "one setting: one statement: " + f.queries);
                for (String q : f.queries)
                    check(!outsideLiterals(q).toUpperCase().contains("DROP"), "no DROP outside a literal on the wire: " + q);
            }
        }
    }

    static void queryTimeoutAndCancel() throws Exception {
        try (FakeServer f = new FakeServer()) {
            Properties props = new Properties();
            props.setProperty("session.query_timeout", "1");
            try (SmartWireConnection c = connect(f, Collections.emptyMap(), props); Statement s = c.createStatement()) {
                check(s.getQueryTimeout() == 1, "session query_timeout is the statement default");
                // Guard: cancel() with no statement running sends nothing.
                s.cancel();
                Thread.sleep(200);
                check(f.cancels.isEmpty(), "idle cancel() sends no CancelRequest");
                Statement other = c.createStatement();
                long t0 = System.nanoTime();
                try {
                    s.executeQuery("SLOW");
                    check(false, "SLOW returned; expected a timeout");
                } catch (SQLTimeoutException e) {
                    double sec = (System.nanoTime() - t0) / 1e9;
                    check(e.getMessage().contains("query timeout of 1 s expired"), "timeout error text: " + e.getMessage());
                    check(e.getMessage().contains("Query was cancelled."), "timeout error carries the server text");
                    check(sec >= 0.9 && sec < 5, "timeout after about 1 s: " + sec);
                    check("57014".equals(e.getSQLState()), "SQLState 57014");
                }
                check(f.cancels.size() == 1, "exactly one CancelRequest: " + f.cancels.size());
                if (!f.cancels.isEmpty()) {
                    java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(f.cancels.get(0));
                    check(f.cancels.get(0).length == 16 && b.getInt() == 16 && b.getInt() == 80877102
                        && b.getInt() == FakeServer.PID && b.getInt() == FakeServer.KEY,
                        "CancelRequest = 16, 80877102, pid, key (big-endian)");
                }
                other.cancel();   // another statement of this connection does not run
                try (ResultSet rs = s.executeQuery("SELECT 1")) {
                    check(rs.next() && "1".equals(rs.getString(1)), "the connection is usable after the timeout");
                }
                Thread.sleep(200);
                check(f.cancels.size() == 1, "cancel() of a statement that does not run sends nothing");
                expectError("negative timeout", () -> s.setQueryTimeout(-1), "query timeout must be 0");
                s.setQueryTimeout(0);
                check(s.getQueryTimeout() == 0, "setQueryTimeout replaces the session default");
            }
        }
    }

    static void deleteTree(Path p) throws IOException {
        if (!Files.exists(p)) return;
        try (java.util.stream.Stream<Path> w = Files.walk(p)) {
            w.sorted(java.util.Comparator.reverseOrder()).forEach(x -> { try { Files.delete(x); } catch (IOException e) { System.out.println("WARNING: " + e); } });
        }
    }
}
