package biz.smartassociates.smartwire.jdbc;

import java.io.IOException;
import java.io.InputStream;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFileAttributes;
import java.nio.file.attribute.PosixFilePermission;
import java.sql.SQLException;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;

/**
 * Session settings (#102). The contract is docs/session-settings.md; the
 * section numbers below refer to it.
 *
 * <p>The option space is DATA: the catalog session-settings.json (shipped in
 * the jar, byte-equal to smartwire-drivers/session-settings.json) plus the
 * site rows of the file that SMARTWIRE_SESSION_CATALOG names. No setting name
 * is written in this class. A row is applied when it is active; a row with
 * apply=set runs its sql_template, a row with apply=client (query_timeout)
 * is handled by the driver itself.
 *
 * <p>Every check fails loud with the setting name and its source. A missing
 * file is the only thing that is silently "nothing to do".
 */
final class SessionSettings {

    static final String CATALOG_RESOURCE = "/biz/smartassociates/smartwire/jdbc/session-settings.json";
    static final String ENV_PREFIX = "SMARTWIRE_SESSION_";
    static final String ENV_CATALOG = "SMARTWIRE_SESSION_CATALOG";
    static final String ENV_MACHINE_FILE = "SMARTWIRE_SESSION_MACHINE_FILE";
    static final String ENV_USER_FILE = "SMARTWIRE_SESSION_USER_FILE";
    /** Connection property prefix (section 4, JDBC). */
    static final String PROPERTY_PREFIX = "session.";

    private SessionSettings() { }

    // ---- section 3: names ----------------------------------------------------

    /** The ONE name function, used on both sides of every lookup: trim, lower
     *  case, and '-', '.' and ' ' become '_'. */
    static String normalise(String name) {
        if (name == null) return "";
        return name.trim().toLowerCase(Locale.ROOT).replace('-', '_').replace('.', '_').replace(' ', '_');
    }

    // ---- section 2: the catalog ---------------------------------------------

    /** One catalog row. Field names are the JSON field names. */
    static final class Row {
        int ruleOrder;
        String name;
        List<String> aliases = new ArrayList<>();
        String apply;
        String sqlTemplate;
        String show;
        String type;
        List<String> allowed;
        BigDecimal min, max;
        Integer maxLength;
        boolean isActive;
        String status;
        String reasonExcluded;
        /** Where the row came from: the shipped catalog or the site file. */
        String origin;
    }

    static final class Catalog {
        final List<Row> rows;
        private final Map<String, Row> byName = new HashMap<>();

        Catalog(List<Row> rows) {
            List<Row> sorted = new ArrayList<>(rows);
            sorted.sort(Comparator.comparingInt(r -> r.ruleOrder));
            this.rows = Collections.unmodifiableList(sorted);
            for (Row r : sorted) {
                byName.put(normalise(r.name), r);
                for (String a : r.aliases) byName.putIfAbsent(normalise(a), r);
            }
        }

        /** The row whose name or alias matches, or null. */
        Row lookup(String name) { return byName.get(normalise(name)); }
    }

    /** The shipped catalog, then the site rows (section 2). */
    static Catalog loadCatalog(Map<String, String> env) throws SQLException {
        List<Row> rows;
        try (InputStream in = SessionSettings.class.getResourceAsStream(CATALOG_RESOURCE)) {
            if (in == null) throw new SQLException("session settings: the shipped catalog " + CATALOG_RESOURCE + " is missing from the driver jar");
            rows = parseCatalog(new String(in.readAllBytes(), StandardCharsets.UTF_8), "shipped catalog");
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the shipped catalog: " + e.getMessage(), e);
        }
        String site = env.get(ENV_CATALOG);
        if (site != null && !site.isEmpty()) {
            String text;
            try {
                text = new String(Files.readAllBytes(Paths.get(site)), StandardCharsets.UTF_8);
            } catch (IOException e) {
                throw new SQLException("session settings: cannot read the site catalog " + site
                    + " (named by " + ENV_CATALOG + "): " + e, e);
            }
            List<Row> siteRows = parseCatalog(text, "site catalog " + site);
            Map<String, Row> merged = new LinkedHashMap<>();
            for (Row r : rows) merged.put(normalise(r.name), r);
            for (Row r : siteRows) merged.put(normalise(r.name), r);   // replace or add
            rows = new ArrayList<>(merged.values());
        }
        return new Catalog(rows);
    }

    static List<Row> parseCatalog(String json, String origin) throws SQLException {
        Object root;
        try {
            root = new Json(json).parseDocument();
        } catch (IllegalArgumentException e) {
            throw new SQLException("session settings: " + origin + " is not valid JSON: " + e.getMessage(), e);
        }
        if (!(root instanceof Map) || !(((Map<?, ?>) root).get("settings") instanceof List))
            throw new SQLException("session settings: " + origin + " has no \"settings\" array");
        List<Row> out = new ArrayList<>();
        int i = 0;
        for (Object o : (List<?>) ((Map<?, ?>) root).get("settings")) {
            String where = origin + " row " + i++;
            if (!(o instanceof Map)) throw new SQLException("session settings: " + where + " is not an object");
            Map<?, ?> m = (Map<?, ?>) o;
            Row r = new Row();
            r.origin = origin;
            r.name = reqString(m, "name", where);
            where = where + " ('" + r.name + "')";
            Object ro = m.get("rule_order");
            if (!(ro instanceof BigDecimal)) throw new SQLException("session settings: " + where + ": rule_order must be a number");
            r.ruleOrder = ((BigDecimal) ro).intValueExact();
            Object al = m.get("aliases");
            if (al instanceof List) for (Object a : (List<?>) al) r.aliases.add(String.valueOf(a));
            r.apply = reqString(m, "apply", where);
            if (!r.apply.equals("set") && !r.apply.equals("client"))
                throw new SQLException("session settings: " + where + ": apply must be set or client (got '" + r.apply + "')");
            r.sqlTemplate = optString(m, "sql_template");
            r.show = optString(m, "show");
            r.type = reqString(m, "type", where);
            Object allowed = m.get("allowed");
            if (allowed instanceof List) {
                r.allowed = new ArrayList<>();
                for (Object a : (List<?>) allowed) r.allowed.add(String.valueOf(a));
            }
            r.min = optNumber(m, "min", where);
            r.max = optNumber(m, "max", where);
            BigDecimal ml = optNumber(m, "max_length", where);
            r.maxLength = ml == null ? null : ml.intValueExact();
            Object act = m.get("is_active");
            if (!(act instanceof Boolean)) throw new SQLException("session settings: " + where + ": is_active must be true or false");
            r.isActive = (Boolean) act;
            r.status = optString(m, "status");
            r.reasonExcluded = optString(m, "reason_excluded");
            if (r.isActive) {
                if (!TYPES.contains(r.type))
                    throw new SQLException("session settings: " + where + ": unknown type '" + r.type + "'");
                if (r.apply.equals("set") && (r.sqlTemplate == null || !r.sqlTemplate.contains("{value}")))
                    throw new SQLException("session settings: " + where + ": an active set row needs a sql_template with {value}");
                if (r.type.equals("enum") && (r.allowed == null || r.allowed.isEmpty()))
                    throw new SQLException("session settings: " + where + ": an enum row needs allowed values");
            }
            out.add(r);
        }
        return out;
    }

    private static final Set<String> TYPES = new TreeSet<>(java.util.Arrays.asList(
        "bool", "int", "number", "enum", "string", "timezone"));

    private static String reqString(Map<?, ?> m, String k, String where) throws SQLException {
        Object v = m.get(k);
        if (!(v instanceof String) || ((String) v).isEmpty())
            throw new SQLException("session settings: " + where + ": field " + k + " must be a non-empty string");
        return (String) v;
    }
    private static String optString(Map<?, ?> m, String k) {
        Object v = m.get(k);
        return v instanceof String ? (String) v : null;
    }
    private static BigDecimal optNumber(Map<?, ?> m, String k, String where) throws SQLException {
        Object v = m.get(k);
        if (v == null) return null;
        if (!(v instanceof BigDecimal)) throw new SQLException("session settings: " + where + ": " + k + " must be a number or null");
        return (BigDecimal) v;
    }

    // ---- section 5: values ---------------------------------------------------

    private static final java.util.regex.Pattern INT = java.util.regex.Pattern.compile("[+-]?[0-9]+");
    private static final java.util.regex.Pattern NUMBER =
        java.util.regex.Pattern.compile("[+-]?([0-9]+(\\.[0-9]*)?|\\.[0-9]+)([eE][+-]?[0-9]+)?");

    /** Zone ids by lower-case name, so the check is case-insensitive and the
     *  literal carries the database's own spelling. */
    private static final Map<String, String> ZONES = new HashMap<>();
    static {
        for (String z : ZoneId.getAvailableZoneIds()) ZONES.put(z.toLowerCase(Locale.ROOT), z);
    }

    /** Check a raw value against its row and return the checked value, ready
     *  for the SQL literal (section 5). Throws with the reason. */
    static String checkValue(Row r, String raw, String source) throws SQLException {
        String v = raw == null ? "" : raw.trim();
        String bad = "invalid value '" + printable(raw) + "' for session setting '" + r.name + "' (from " + source + "): ";
        switch (r.type) {
            case "bool": {
                switch (v.toLowerCase(Locale.ROOT)) {
                    case "true": case "on": case "1": case "yes": return "TRUE";
                    case "false": case "off": case "0": case "no": return "FALSE";
                    default: throw new SQLException(bad + "expected true/false/on/off/1/0/yes/no");
                }
            }
            case "int": {
                if (!INT.matcher(v).matches()) throw new SQLException(bad + "expected a decimal integer");
                BigInteger n = new BigInteger(v);
                checkRange(new BigDecimal(n), r, bad);
                return n.toString();
            }
            case "number": {
                if (!NUMBER.matcher(v).matches()) throw new SQLException(bad + "expected a finite decimal number");
                BigDecimal n = new BigDecimal(v);
                checkRange(n, r, bad);
                return n.stripTrailingZeros().toPlainString();
            }
            case "enum": {
                for (String a : r.allowed) if (a.equalsIgnoreCase(v)) return a.toUpperCase(Locale.ROOT);
                throw new SQLException(bad + "expected one of " + r.allowed);
            }
            case "string": {
                String s = raw == null ? "" : raw;
                for (int i = 0; i < s.length(); i++) {
                    char c = s.charAt(i);
                    if (c < 0x20 || c > 0x7E) throw new SQLException(bad + "only printable ASCII (0x20..0x7E) is allowed");
                }
                if (r.maxLength != null && s.length() > r.maxLength)
                    throw new SQLException(bad + "longer than " + r.maxLength + " characters");
                return s;
            }
            case "timezone": {
                // NPS takes any string and falls back to UTC in silence; only a
                // zone name that the client knows passes. Offsets are refused.
                if (v.isEmpty() || v.charAt(0) == '+' || v.charAt(0) == '-' || Character.isDigit(v.charAt(0)))
                    throw new SQLException(bad + "an offset is not allowed; use an IANA zone name such as Europe/Warsaw or UTC");
                String z = ZONES.get(v.toLowerCase(Locale.ROOT));
                if (z == null) throw new SQLException(bad + "not an IANA time zone name known to this Java runtime");
                return z;
            }
            default:
                throw new SQLException(bad + "the catalog type '" + r.type + "' is not known to this driver");
        }
    }

    private static void checkRange(BigDecimal n, Row r, String bad) throws SQLException {
        if (r.min != null && n.compareTo(r.min) < 0) throw new SQLException(bad + "below the minimum " + r.min.toPlainString());
        if (r.max != null && n.compareTo(r.max) > 0) throw new SQLException(bad + "above the maximum " + r.max.toPlainString());
    }

    /** The SQL literal of a checked value. Strings and zones are single-quoted
     *  with ' doubled; the other types are already bare tokens. */
    static String literal(Row r, String checked) {
        if (r.type.equals("string") || r.type.equals("timezone")) return "'" + checked.replace("'", "''") + "'";
        return checked;
    }

    static String buildSql(Row r, String checked) {
        return r.sqlTemplate.replace("{value}", literal(r, checked));
    }

    private static String printable(String s) {
        if (s == null) return "";
        StringBuilder b = new StringBuilder();
        for (char c : s.toCharArray()) b.append(c >= 0x20 && c <= 0x7E ? String.valueOf(c) : String.format("\\u%04x", (int) c));
        return b.toString();
    }

    // ---- section 4: sources --------------------------------------------------

    /** What the resolver may read. Defaults are the real system; tests replace them. */
    static final class Sources {
        Map<String, String> env = System.getenv();
        boolean windows = System.getProperty("os.name", "").toLowerCase(Locale.ROOT).startsWith("windows");
        String home = System.getProperty("user.home");
        /** Owner a POSIX machine file must have. */
        String machineOwner = "root";
        /** Owner a POSIX user file must have. */
        String userOwner = System.getProperty("user.name");

        Path machineFile() {
            if (env.containsKey(ENV_MACHINE_FILE)) { String v = env.get(ENV_MACHINE_FILE); return v.isEmpty() ? null : Paths.get(v); }
            if (windows) { String pd = env.get("ProgramData"); return pd == null ? null : Paths.get(pd, "SmartWire", "session.conf"); }
            return Paths.get("/etc/smartwire/session.conf");
        }
        Path userFile() {
            if (env.containsKey(ENV_USER_FILE)) { String v = env.get(ENV_USER_FILE); return v.isEmpty() ? null : Paths.get(v); }
            if (windows) { String ad = env.get("APPDATA"); return ad == null ? null : Paths.get(ad, "SmartWire", "session.conf"); }
            return home == null ? null : Paths.get(home, ".smartwire", "session.conf");
        }
    }

    /** One checked setting, ready to apply. */
    static final class Applied {
        final Row row;
        final String value;     // the checked value
        final String source;    // where the winning value came from
        Applied(Row row, String value, String source) { this.row = row; this.value = value; this.source = source; }
        /** The SQL statement for a set row; null for a client row. */
        String sql() { return row.apply.equals("set") ? buildSql(row, value) : null; }
    }

    /** The settings for one connection: set rows in rule_order, plus the
     *  client-side query timeout (0 = no limit). */
    static final class Resolved {
        final List<Applied> statements = new ArrayList<>();
        int queryTimeoutSeconds;
        String queryTimeoutSource;
        boolean isEmpty() { return statements.isEmpty() && queryTimeoutSource == null; }
    }

    /**
     * Resolve every source for the target host:port/database. connection holds
     * the raw session.* keys (without the prefix) of the URL and Properties.
     */
    static Resolved resolve(Sources src, Map<String, String> connection, String host, int port, String database)
            throws SQLException {
        Catalog cat = loadCatalog(src.env);
        // name (normalised row name) -> {checked value, source}; higher sources put later.
        Map<String, Applied> chosen = new HashMap<>();
        readFile(src, cat, src.machineFile(), "machine file", src.machineOwner, host, port, database, chosen);
        readFile(src, cat, src.userFile(), "user file", src.userOwner, host, port, database, chosen);
        Map<String, String> env = new TreeMap<>(src.env);   // sorted: deterministic errors
        for (Map.Entry<String, String> e : env.entrySet()) {
            String k = e.getKey();
            if (!k.startsWith(ENV_PREFIX) || k.equals(ENV_CATALOG) || k.equals(ENV_MACHINE_FILE) || k.equals(ENV_USER_FILE)) continue;
            put(cat, chosen, k.substring(ENV_PREFIX.length()), e.getValue(), "environment variable " + k);
        }
        if (connection != null)
            for (Map.Entry<String, String> e : connection.entrySet())
                put(cat, chosen, e.getKey(), e.getValue(), "connection property " + PROPERTY_PREFIX + e.getKey());

        Resolved out = new Resolved();
        List<Applied> all = new ArrayList<>(chosen.values());
        all.sort(Comparator.comparingInt(a -> a.row.ruleOrder));
        for (Applied a : all) {
            if (a.row.apply.equals("set")) out.statements.add(a);
            else if (a.row.type.equals("int")) {   // the only client row: query_timeout (section 7)
                out.queryTimeoutSeconds = Integer.parseInt(a.value);
                out.queryTimeoutSource = a.source;
            } else {
                throw new SQLException("session setting '" + a.row.name + "' (from " + a.source
                    + "): apply=client is supported only for an int timeout row");
            }
        }
        return out;
    }

    private static void put(Catalog cat, Map<String, Applied> chosen, String name, String value, String source)
            throws SQLException {
        Row r = cat.lookup(name);
        if (r == null) throw new SQLException("unknown session setting '" + name + "' (from " + source + ")");
        if (!r.isActive)
            throw new SQLException("session setting '" + name + "' is not enabled: " + r.reasonExcluded + " (from " + source + ")");
        chosen.put(normalise(r.name), new Applied(r, checkValue(r, value, source), source));
    }

    // ---- section 4.1: the INI file ------------------------------------------

    private static void readFile(Sources src, Catalog cat, Path p, String kind, String owner,
                                 String host, int port, String database, Map<String, Applied> chosen)
            throws SQLException {
        if (p == null || !Files.exists(p, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return;   // missing: not an error
        checkNotLink(p, kind);
        java.nio.file.attribute.BasicFileAttributes before = attrs(p, kind);
        if (Files.getFileAttributeView(p, PosixFileAttributeView.class) != null) checkPosix(p, kind, owner);
        else if (src.windows) checkWindows(p, kind, src.env);
        List<String> lines = java.util.Arrays.asList(readChecked(p, kind, before).split("\\r?\\n", -1));
        // [default] first, then the target section, so the target wins in this file.
        List<String[]> defaults = new ArrayList<>(), target = new ArrayList<>();
        List<String[]> current = null;
        for (int i = 0; i < lines.size(); i++) {
            String line = lines.get(i).trim();
            int no = i + 1;
            if (i == 0 && line.startsWith("﻿")) line = line.substring(1).trim();
            if (line.isEmpty() || line.startsWith("#") || line.startsWith(";")) continue;
            if (line.startsWith("[")) {
                if (!line.endsWith("]"))
                    throw new SQLException("session settings: " + kind + " " + p + " line " + no + ": a section header must end with ']'");
                String sec = line.substring(1, line.length() - 1).trim();
                if (sec.equalsIgnoreCase("default")) current = defaults;
                else current = sectionMatches(sec, host, port, database, kind, p, no) ? target : new ArrayList<>();
                continue;
            }
            int eq = line.indexOf('=');
            if (eq <= 0)
                throw new SQLException("session settings: " + kind + " " + p + " line " + no + ": expected 'name = value'");
            if (current == null)
                throw new SQLException("session settings: " + kind + " " + p + " line " + no
                    + ": a setting must be inside a [default] or [host:port/database] section");
            current.add(new String[]{line.substring(0, eq).trim(), line.substring(eq + 1).trim(), String.valueOf(no)});
        }
        for (String[] kv : defaults) put(cat, chosen, kv[0], kv[1], kind + " " + p + " line " + kv[2]);
        for (String[] kv : target) put(cat, chosen, kv[0], kv[1], kind + " " + p + " line " + kv[2]);
    }

    /** Refuse the file or its directory when it is a symbolic link, a
     *  junction or another reparse point. Java reports a Windows reparse
     *  point that is not a symbolic link (a junction, a mount point) as
     *  isOther() with NOFOLLOW_LINKS. */
    static void checkNotLink(Path p, String kind) throws SQLException {
        Path dir = p.toAbsolutePath().getParent();
        for (Path x : dir == null ? java.util.Arrays.asList(p) : java.util.Arrays.asList(p, dir)) {
            String what = x == p ? "it" : "its directory " + x;
            if (Files.isSymbolicLink(x))
                throw new SQLException("session settings: refusing the " + kind + " " + p + ": " + what + " is a symbolic link");
            java.nio.file.attribute.BasicFileAttributes a = attrs(x, kind);
            if (a.isOther())
                throw new SQLException("session settings: refusing the " + kind + " " + p + ": " + what
                    + " is a junction, reparse point or special file");
            if (x == p && !a.isRegularFile())
                throw new SQLException("session settings: refusing the " + kind + " " + p + ": it is not a regular file");
        }
    }

    static java.nio.file.attribute.BasicFileAttributes attrs(Path x, String kind) throws SQLException {
        try {
            return Files.readAttributes(x, java.nio.file.attribute.BasicFileAttributes.class, java.nio.file.LinkOption.NOFOLLOW_LINKS);
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the attributes of the " + kind + " " + x + ": " + e, e);
        }
    }

    /** Read the file through one channel opened with NOFOLLOW_LINKS, then
     *  refuse it when the file key, size or modification time differ from
     *  the values taken at the check, or the channel size differs. Java
     *  cannot read attributes from an open channel, so the "after" values
     *  come from the path again (see the report for the limits). */
    static String readChecked(Path p, String kind, java.nio.file.attribute.BasicFileAttributes before) throws SQLException {
        byte[] data;
        long chanSize;
        try (java.nio.channels.SeekableByteChannel ch = Files.newByteChannel(p,
                java.nio.file.StandardOpenOption.READ, java.nio.file.LinkOption.NOFOLLOW_LINKS)) {
            chanSize = ch.size();
            java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
            java.nio.ByteBuffer buf = java.nio.ByteBuffer.allocate(8192);
            while (ch.read(buf) >= 0) {
                out.write(buf.array(), 0, buf.position());
                buf.clear();
                if (out.size() > (1 << 20)) throw new SQLException("session settings: the " + kind + " " + p + " is larger than 1 MiB");
            }
            data = out.toByteArray();
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the " + kind + " " + p + ": " + e, e);
        }
        java.nio.file.attribute.BasicFileAttributes after = attrs(p, kind);
        String diff = changed(before, after, chanSize, data.length);
        if (diff != null)
            throw new SQLException("session settings: refusing the " + kind + " " + p + ": it changed between the check and the read (" + diff + ")");
        try {
            return StandardCharsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(data)).toString();
        } catch (java.nio.charset.CharacterCodingException e) {
            throw new SQLException("session settings: the " + kind + " " + p + " is not valid UTF-8", e);
        }
    }

    /** Pure: null when the identity is the same, else what differs. */
    static String changed(java.nio.file.attribute.BasicFileAttributes before, java.nio.file.attribute.BasicFileAttributes after,
                          long channelSize, long bytesRead) {
        if (!java.util.Objects.equals(before.fileKey(), after.fileKey())) return "file key " + before.fileKey() + " -> " + after.fileKey();
        if (before.size() != after.size()) return "size " + before.size() + " -> " + after.size();
        if (!before.lastModifiedTime().equals(after.lastModifiedTime())) return "modified time " + before.lastModifiedTime() + " -> " + after.lastModifiedTime();
        if (channelSize != before.size() || bytesRead != before.size()) return "read " + bytesRead + " bytes of " + before.size();
        return null;
    }

    /** [host:port/database], each part compared case-insensitively. */
    private static boolean sectionMatches(String sec, String host, int port, String database,
                                          String kind, Path p, int no) throws SQLException {
        int slash = sec.indexOf('/');
        int colon = slash < 0 ? -1 : sec.lastIndexOf(':', slash);
        if (slash < 0 || colon <= 0)
            throw new SQLException("session settings: " + kind + " " + p + " line " + no
                + ": section [" + sec + "] must be [default] or [host:port/database]");
        int secPort;
        try {
            secPort = Integer.parseInt(sec.substring(colon + 1, slash).trim());
        } catch (NumberFormatException e) {
            throw new SQLException("session settings: " + kind + " " + p + " line " + no + ": bad port in section [" + sec + "]");
        }
        return sec.substring(0, colon).trim().equalsIgnoreCase(host)
            && secPort == port
            && sec.substring(slash + 1).trim().equalsIgnoreCase(database == null ? "" : database);
    }

    /** POSIX: the owner must be the expected one and the file must not be
     *  group- or world-writable (section 4.1). No check where the file
     *  system has no POSIX attributes (Windows). */
    static void checkPosix(Path p, String kind, String owner) throws SQLException {
        PosixFileAttributeView view = Files.getFileAttributeView(p, PosixFileAttributeView.class);
        if (view == null) return;
        PosixFileAttributes a;
        try {
            a = view.readAttributes();
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the attributes of the " + kind + " " + p + ": " + e, e);
        }
        Set<PosixFilePermission> perms = a.permissions();
        if (perms.contains(PosixFilePermission.GROUP_WRITE) || perms.contains(PosixFilePermission.OTHERS_WRITE))
            throw new SQLException("session settings: refusing the " + kind + " " + p
                + ": it is group-writable or world-writable");
        String actual = a.owner().getName();
        if (owner == null || !owner.equals(actual))
            throw new SQLException("session settings: refusing the " + kind + " " + p
                + ": it is owned by '" + actual + "', not by '" + owner + "'");
    }

    // ---- section 4.1 on Windows (security review of #102) ---------------------

    /** Owners a Windows machine file and its directory may have. Java gives
     *  names, not SIDs: these are the English names of S-1-5-18,
     *  S-1-5-32-544 and the TrustedInstaller service SID. On a Windows with
     *  other localised account names the file is refused (fail closed). */
    static final Set<String> WINDOWS_TRUSTED = new TreeSet<>(String.CASE_INSENSITIVE_ORDER);
    static {
        WINDOWS_TRUSTED.addAll(java.util.Arrays.asList(
            "NT AUTHORITY\\SYSTEM", "SYSTEM",
            "BUILTIN\\Administrators", "Administrators",
            "NT SERVICE\\TrustedInstaller", "TrustedInstaller"));
    }

    /** Rights that let a principal change the file or plant one in the
     *  directory. Java maps GENERIC_WRITE/GENERIC_ALL to these specific bits
     *  only after Windows expands them; see the limits in the report. */
    static final Set<java.nio.file.attribute.AclEntryPermission> WINDOWS_WRITE = java.util.EnumSet.of(
        java.nio.file.attribute.AclEntryPermission.WRITE_DATA,
        java.nio.file.attribute.AclEntryPermission.APPEND_DATA,
        java.nio.file.attribute.AclEntryPermission.DELETE,
        java.nio.file.attribute.AclEntryPermission.DELETE_CHILD,
        java.nio.file.attribute.AclEntryPermission.WRITE_ACL,
        java.nio.file.attribute.AclEntryPermission.WRITE_OWNER);

    static void checkWindows(Path p, String kind, Map<String, String> env) throws SQLException {
        try {
            if (kind.equals("machine file")) {
                Path dir = p.toAbsolutePath().getParent();
                for (Path x : dir == null ? java.util.Arrays.asList(p) : java.util.Arrays.asList(p, dir)) {
                    java.nio.file.attribute.AclFileAttributeView v =
                        Files.getFileAttributeView(x, java.nio.file.attribute.AclFileAttributeView.class);
                    if (v == null) throw new SQLException("session settings: refusing the " + kind + " " + p
                        + ": cannot read the owner and ACL of " + x);
                    String why = windowsMachineRefusal(v.getOwner().getName(), v.getAcl());
                    if (why != null) throw new SQLException("session settings: refusing the " + kind + " " + p
                        + ": " + (x == p ? "the file" : "its directory " + x) + " " + why);
                }
            } else {
                java.nio.file.attribute.FileOwnerAttributeView v =
                    Files.getFileAttributeView(p, java.nio.file.attribute.FileOwnerAttributeView.class);
                String owner = v == null ? "?" : v.getOwner().getName();
                if (!windowsIsCurrentUser(owner, System.getProperty("user.name"), env.get("USERDOMAIN")))
                    throw new SQLException("session settings: refusing the " + kind + " " + p
                        + ": it is owned by '" + owner + "', not by the current user");
            }
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the owner or ACL of the " + kind + " " + p + ": " + e, e);
        }
    }

    /** Pure check: null when the owner and the ACL are safe, else the reason. */
    static String windowsMachineRefusal(String owner, List<java.nio.file.attribute.AclEntry> acl) {
        if (!WINDOWS_TRUSTED.contains(owner))
            return "is owned by '" + owner + "', not by SYSTEM, Administrators or TrustedInstaller";
        for (java.nio.file.attribute.AclEntry e : acl) {
            if (e.type() != java.nio.file.attribute.AclEntryType.ALLOW) continue;
            if (WINDOWS_TRUSTED.contains(e.principal().getName())) continue;
            Set<java.nio.file.attribute.AclEntryPermission> w = java.util.EnumSet.noneOf(java.nio.file.attribute.AclEntryPermission.class);
            w.addAll(e.permissions());
            w.retainAll(WINDOWS_WRITE);
            if (!w.isEmpty()) return "lets '" + e.principal().getName() + "' write it (" + w + ")";
        }
        return null;
    }

    /** DOMAIN-backslash-user or a bare user, against user.name (and USERDOMAIN when set). */
    static boolean windowsIsCurrentUser(String owner, String user, String domain) {
        if (owner == null || user == null) return false;
        int bs = owner.indexOf('\\');
        String name = bs < 0 ? owner : owner.substring(bs + 1);
        if (!name.equalsIgnoreCase(user)) return false;
        return bs < 0 || domain == null || domain.isEmpty() || owner.substring(0, bs).equalsIgnoreCase(domain);
    }

    // ---- minimal JSON reader (the jar has zero dependencies) -----------------

    /** Objects become LinkedHashMap, arrays ArrayList, numbers BigDecimal. */
    static final class Json {
        private final String s;
        private int i;
        Json(String s) { this.s = s; }

        Object parseDocument() {
            Object v = value();
            ws();
            if (i != s.length()) throw err("trailing text");
            return v;
        }
        private IllegalArgumentException err(String what) {
            int line = 1;
            for (int k = 0; k < Math.min(i, s.length()); k++) if (s.charAt(k) == '\n') line++;
            return new IllegalArgumentException(what + " at line " + line);
        }
        private void ws() { while (i < s.length() && Character.isWhitespace(s.charAt(i))) i++; }
        private Object value() {
            ws();
            if (i >= s.length()) throw err("unexpected end");
            char c = s.charAt(i);
            if (c == '{') return object();
            if (c == '[') return array();
            if (c == '"') return string();
            if (s.startsWith("true", i)) { i += 4; return Boolean.TRUE; }
            if (s.startsWith("false", i)) { i += 5; return Boolean.FALSE; }
            if (s.startsWith("null", i)) { i += 4; return null; }
            int st = i;
            while (i < s.length() && "+-0123456789.eE".indexOf(s.charAt(i)) >= 0) i++;
            if (st == i) throw err("unexpected character '" + c + "'");
            try { return new BigDecimal(s.substring(st, i)); } catch (NumberFormatException e) { throw err("bad number"); }
        }
        private Map<String, Object> object() {
            Map<String, Object> m = new LinkedHashMap<>();
            i++; ws();
            if (i < s.length() && s.charAt(i) == '}') { i++; return m; }
            while (true) {
                ws();
                if (i >= s.length() || s.charAt(i) != '"') throw err("expected a key");
                String k = string();
                ws();
                if (i >= s.length() || s.charAt(i) != ':') throw err("expected ':'");
                i++;
                m.put(k, value());
                ws();
                if (i >= s.length()) throw err("unexpected end");
                char c = s.charAt(i++);
                if (c == '}') return m;
                if (c != ',') throw err("expected ',' or '}'");
            }
        }
        private List<Object> array() {
            List<Object> l = new ArrayList<>();
            i++; ws();
            if (i < s.length() && s.charAt(i) == ']') { i++; return l; }
            while (true) {
                l.add(value());
                ws();
                if (i >= s.length()) throw err("unexpected end");
                char c = s.charAt(i++);
                if (c == ']') return l;
                if (c != ',') throw err("expected ',' or ']'");
            }
        }
        private String string() {
            StringBuilder b = new StringBuilder();
            i++;
            while (true) {
                if (i >= s.length()) throw err("unterminated string");
                char c = s.charAt(i++);
                if (c == '"') return b.toString();
                if (c != '\\') { b.append(c); continue; }
                if (i >= s.length()) throw err("unterminated escape");
                char e = s.charAt(i++);
                switch (e) {
                    case '"': b.append('"'); break;
                    case '\\': b.append('\\'); break;
                    case '/': b.append('/'); break;
                    case 'b': b.append('\b'); break;
                    case 'f': b.append('\f'); break;
                    case 'n': b.append('\n'); break;
                    case 'r': b.append('\r'); break;
                    case 't': b.append('\t'); break;
                    case 'u':
                        if (i + 4 > s.length()) throw err("bad \\u escape");
                        try { b.append((char) Integer.parseInt(s.substring(i, i + 4), 16)); }
                        catch (NumberFormatException x) { throw err("bad \\u escape"); }
                        i += 4; break;
                    default: throw err("bad escape \\" + e);
                }
            }
        }
    }
}
