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

        Catalog(List<Row> rows) throws SQLException {
            List<Row> sorted = new ArrayList<>(rows);
            sorted.sort(Comparator.comparingInt(r -> r.ruleOrder));
            this.rows = Collections.unmodifiableList(sorted);
            for (Row r : sorted) {
                List<String> keys = new ArrayList<>();
                keys.add(r.name);
                keys.addAll(r.aliases);
                for (String k : keys) {
                    Row prev = byName.get(normalise(k));
                    if (prev != null && prev != r)   // 9.1.5: a collision is an error
                        throw new SQLException("session settings: catalog rows '" + prev.name + "' (" + prev.origin
                            + ") and '" + r.name + "' (" + r.origin + ") collide on the name '" + normalise(k) + "'");
                    byName.put(normalise(k), r);
                }
            }
        }

        /** The row whose name or alias matches, or null. */
        Row lookup(String name) { return byName.get(normalise(name)); }
    }

    /** The shipped catalog, then the site rows (section 2). */
    static Catalog loadCatalog(Map<String, String> env) throws SQLException {
        Sources s = new Sources();
        s.env = env;
        return loadCatalog(s);
    }

    /** 9.8: the shipped catalog is parsed and checked once per process. */
    private static Catalog shipped;
    /** 9.8: the merged catalog for the last site file, keyed by path, size
     *  and modification time. */
    private static String siteKey;
    private static Catalog siteCatalog;
    /** Tests: how many times a site catalog was parsed. */
    static int siteParses;

    static synchronized Catalog shippedCatalog() throws SQLException {
        if (shipped != null) return shipped;
        try (InputStream in = SessionSettings.class.getResourceAsStream(CATALOG_RESOURCE)) {
            if (in == null) throw new SQLException("session settings: the shipped catalog " + CATALOG_RESOURCE + " is missing from the driver jar");
            shipped = new Catalog(parseCatalog(new String(in.readAllBytes(), StandardCharsets.UTF_8), "shipped catalog"));
            return shipped;
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the shipped catalog: " + e.getMessage(), e);
        }
    }

    static Catalog loadCatalog(Sources src) throws SQLException {
        Catalog base = shippedCatalog();
        String site = src.env.get(ENV_CATALOG);
        if (site == null || site.isEmpty()) return base;
        Path p = Paths.get(site);
        String kind = "site catalog";
        if (!p.isAbsolute()) throw new SQLException("session settings: the " + kind + " " + site
            + " (named by " + ENV_CATALOG + ") must be an absolute path");
        if (!Files.exists(p, java.nio.file.LinkOption.NOFOLLOW_LINKS))
            throw new SQLException("session settings: cannot read the " + kind + " " + site
                + " (named by " + ENV_CATALOG + "): the file does not exist");
        // 9.1.1: the same trust checks as the machine file, on every connect.
        checkNotLink(p, kind);
        // The file's own owner and mode first: the more specific reason wins.
        if (Files.getFileAttributeView(p, PosixFileAttributeView.class) != null) checkPosix(p, kind, src.machineUid);
        p = canonical(src, p, kind, src.machineUid);
        java.nio.file.attribute.BasicFileAttributes before = attrs(p, kind);
        trust(src, p, kind, src.machineUid);
        String key = p.toAbsolutePath() + "|" + before.size() + "|" + before.lastModifiedTime();
        synchronized (SessionSettings.class) {
            if (key.equals(siteKey)) return siteCatalog;
        }
        String text = readChecked(p, kind, before);
        siteParses++;
        List<Row> siteRows = parseCatalog(text, kind + " " + site);
        for (Row r : siteRows)
            if (!r.apply.equals("set") && !CLIENT_ROWS.contains(normalise(r.name)))
                throw new SQLException("session setting '" + r.name + "': apply=client is not implemented by this driver");
        Map<String, Row> merged = new LinkedHashMap<>();
        for (Row r : base.rows) merged.put(normalise(r.name), r);
        for (Row r : siteRows) merged.put(normalise(r.name), r);   // 9.9.6: replace by the normalised name
        Catalog c = new Catalog(new ArrayList<>(merged.values()));
        synchronized (SessionSettings.class) { siteKey = key; siteCatalog = c; }
        return c;
    }

    /** 9.1.2: the client rows this driver implements. */
    static final Set<String> CLIENT_ROWS = Collections.singleton("query_timeout");

    private static final java.util.regex.Pattern ENUM_WORD = java.util.regex.Pattern.compile("[A-Za-z0-9_]+");
    private static final java.util.regex.Pattern TEMPLATE_START =
        java.util.regex.Pattern.compile("(?i)^(SET |ALTER SESSION SET ).*", java.util.regex.Pattern.DOTALL);

    /** 9.1.3: one {value}, starts with SET or ALTER SESSION SET, no ; ' " -- or /*. */
    static String templateProblem(String t) {
        int first = t.indexOf("{value}");
        if (first < 0 || t.indexOf("{value}", first + 1) >= 0) return "must contain {value} exactly once";
        if (!TEMPLATE_START.matcher(t).matches()) return "must start with 'SET ' or 'ALTER SESSION SET '";
        if (t.contains(";") || t.contains("'") || t.contains("\"") || t.contains("--") || t.contains("/*"))
            return "must not contain ';', a quote, '--' or '/*'";
        return null;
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
            try { r.ruleOrder = ((BigDecimal) ro).intValueExact(); }
            catch (ArithmeticException e) { throw new SQLException("session settings: " + where + ": rule_order must be an integer", e); }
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
            try { r.maxLength = ml == null ? null : ml.intValueExact(); }
            catch (ArithmeticException e) { throw new SQLException("session settings: " + where + ": max_length must be an integer", e); }
            Object act = m.get("is_active");
            if (!(act instanceof Boolean)) throw new SQLException("session settings: " + where + ": is_active must be true or false");
            r.isActive = (Boolean) act;
            r.status = optString(m, "status");
            r.reasonExcluded = optString(m, "reason_excluded");
            if (r.sqlTemplate != null) {
                String why = templateProblem(r.sqlTemplate);
                if (why != null) throw new SQLException("session settings: " + where + ": sql_template " + why);
            }
            if (r.allowed != null)
                for (String a : r.allowed)
                    if (!ENUM_WORD.matcher(a).matches())
                        throw new SQLException("session settings: " + where + ": allowed value '" + a + "' must match ^[A-Za-z0-9_]+$");
            if (r.apply.equals("client") && !CLIENT_ROWS.contains(normalise(r.name)))
                throw new SQLException("session setting '" + r.name + "': apply=client is not implemented by this driver");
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
                if (v.length() > 64) throw new SQLException(bad + "longer than 64 characters");   // 9.9.2
                if (!INT.matcher(v).matches()) throw new SQLException(bad + "expected a decimal integer");
                long n;
                try { n = Long.parseLong(v.startsWith("+") ? v.substring(1) : v); }
                catch (NumberFormatException e) { throw new SQLException(bad + "outside the 64-bit integer range"); }
                checkRange(BigDecimal.valueOf(n), r, bad);
                return Long.toString(n);
            }
            case "number": {
                // 9.3: a finite IEEE double; never BigDecimal on raw input (a
                // huge exponent costs memory or throws a runtime exception).
                if (v.length() > 64) throw new SQLException(bad + "longer than 64 characters");   // 9.9.2
                if (!NUMBER.matcher(v).matches()) throw new SQLException(bad + "expected a finite decimal number");
                double d;
                try { d = Double.parseDouble(v); }
                catch (NumberFormatException e) { throw new SQLException(bad + "expected a finite decimal number"); }
                if (Double.isNaN(d) || Double.isInfinite(d)) throw new SQLException(bad + "expected a finite decimal number");
                checkRange(new BigDecimal(d), r, bad);
                return numberLiteral(d);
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
                if (v.isEmpty() || OFFSET.matcher(v).find())
                    throw new SQLException(bad + "an offset is not allowed; use an IANA zone name such as Europe/Warsaw or UTC");
                String z = ZONES.get(v.toLowerCase(Locale.ROOT));
                if (z == null) throw new SQLException(bad + "not an IANA time zone name known to this Java runtime");
                return z;
            }
            default:
                throw new SQLException(bad + "the catalog type '" + r.type + "' is not known to this driver");
        }
    }

    /** 9.3: names that NPS would read as an offset (and then use UTC). */
    static final java.util.regex.Pattern OFFSET =
        java.util.regex.Pattern.compile("(?i)(^[+\\-0-9])|((^|/)(gmt|utc|ut|uct)[+\\-]?[0-9])|[+]");

    /** 9.3: integer digits when integral and below 1e15, else the shortest
     *  round-trip form with a lower-case e. */
    static String numberLiteral(double d) {
        if (d == Math.rint(d) && Math.abs(d) < 1e15) return Long.toString((long) d);
        // 9.9.5: d.ddde<exp> from the round-trip digits of Double.toString.
        BigDecimal bd = new BigDecimal(Double.toString(d)).stripTrailingZeros();
        String digits = bd.unscaledValue().abs().toString();
        int exp = digits.length() - 1 - bd.scale();
        return (d < 0 ? "-" : "") + digits.charAt(0) + (digits.length() > 1 ? "." + digits.substring(1) : "") + "e" + exp;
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
        for (char c : s.toCharArray()) b.append(c >= 0x20 && c <= 0x7E ? String.valueOf(c) : String.format(java.util.Locale.ROOT, "\\u%04x", (int) c));
        return b.toString();
    }

    // ---- section 4: sources --------------------------------------------------

    /** What the resolver may read. Defaults are the real system; tests replace them. */
    static final class Sources {
        Map<String, String> env = System.getenv();
        boolean windows = System.getProperty("os.name", "").toLowerCase(Locale.ROOT).startsWith("windows");
        /** 9.5: numeric uid a POSIX machine file (and site catalog) must have. */
        long machineUid = 0;
        /** 9.5: numeric uid a POSIX user file must have: the process uid. */
        long userUid = -2;   // resolved on first use

        long userUid() throws SQLException {
            if (userUid == -2) userUid = processUid();
            return userUid;
        }

        Path machineFile() throws SQLException {
            if (env.containsKey(ENV_MACHINE_FILE)) return override(ENV_MACHINE_FILE);
            if (windows) return under("ProgramData", "machine file", "SmartWire", "session.conf");
            return Paths.get("/etc/smartwire/session.conf");
        }
        Path userFile() throws SQLException {
            if (env.containsKey(ENV_USER_FILE)) return override(ENV_USER_FILE);
            if (windows) return under("APPDATA", "user file", "SmartWire", "session.conf");
            return under("HOME", "user file", ".smartwire", "session.conf");
        }
        private Path override(String var) throws SQLException {
            String v = env.get(var);
            if (v.isEmpty()) return null;
            Path p = Paths.get(v);
            if (!p.isAbsolute()) throw new SQLException("session settings: " + var + " must be an absolute path (got '" + v + "')");
            return p;
        }
        /** 9.4: a missing, empty or relative folder variable means no file. */
        private Path under(String var, String kind, String a, String b) {
            String v = env.get(var);
            if (v == null || v.isEmpty() || !Paths.get(v).isAbsolute()) {
                SmartWireConnection.LOG.fine("session settings: no " + kind + ", because " + var + " is missing, empty or relative");
                return null;
            }
            return Paths.get(v, a, b);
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
        Catalog cat = loadCatalog(src);
        // name (normalised row name) -> {checked value, source}; higher sources put later.
        Map<String, Applied> chosen = new HashMap<>();
        readFile(src, cat, src.machineFile(), "machine file", src.machineUid, host, port, database, chosen);
        Path uf = src.userFile();
        if (uf != null) readFile(src, cat, uf, "user file", src.windows ? -1 : src.userUid(), host, port, database, chosen);
        Map<String, String> env = new TreeMap<>(src.env);   // sorted: deterministic errors
        Map<String, String> seen = new HashMap<>();
        for (Map.Entry<String, String> e : env.entrySet()) {
            String k = e.getKey();
            if (!k.startsWith(ENV_PREFIX) || k.equals(ENV_CATALOG) || k.equals(ENV_MACHINE_FILE) || k.equals(ENV_USER_FILE)) continue;
            put(cat, chosen, seen, "the environment", k.substring(ENV_PREFIX.length()), e.getValue(), "environment variable " + k);
        }
        if (connection != null) {
            seen = new HashMap<>();
            for (Map.Entry<String, String> e : connection.entrySet())
                put(cat, chosen, seen, "the connection properties", e.getKey(), e.getValue(), "connection property " + PROPERTY_PREFIX + e.getKey());
        }

        Resolved out = new Resolved();
        List<Applied> all = new ArrayList<>(chosen.values());
        all.sort(Comparator.comparingInt(a -> a.row.ruleOrder));
        for (Applied a : all) {
            if (a.row.apply.equals("set")) out.statements.add(a);
            else if (normalise(a.row.name).equals("query_timeout") && a.row.type.equals("int")) {   // 9.1.2
                long t = Long.parseLong(a.value);
                if (t < 0 || t > Integer.MAX_VALUE)
                    throw new SQLException("invalid value '" + a.value + "' for session setting '" + a.row.name
                        + "' (from " + a.source + "): outside 0.." + Integer.MAX_VALUE);
                out.queryTimeoutSeconds = (int) t;
                out.queryTimeoutSource = a.source;
            } else {
                throw new SQLException("session setting '" + a.row.name + "': apply=client is not implemented by this driver");
            }
        }
        return out;
    }

    /** seen: row name -> the spelling already given in this source (9.2). */
    private static void put(Catalog cat, Map<String, Applied> chosen, Map<String, String> seen, String sourceName,
                            String name, String value, String source) throws SQLException {
        Row r = cat.lookup(name);
        if (r == null) throw new SQLException("unknown session setting '" + name + "' (from " + source + ")");
        if (!r.isActive)
            throw new SQLException("session setting '" + name + "' is not enabled: " + r.reasonExcluded + " (from " + source + ")");
        String prev = seen.put(r.name, name);
        if (prev != null)
            throw new SQLException("session setting '" + r.name + "' is given twice in " + sourceName
                + " (as '" + prev + "' and '" + name + "')");
        chosen.put(normalise(r.name), new Applied(r, checkValue(r, value, source), source));
    }

    // ---- section 4.1: the INI file ------------------------------------------

    private static void readFile(Sources src, Catalog cat, Path p, String kind, long uid,
                                 String host, int port, String database, Map<String, Applied> chosen)
            throws SQLException {
        if (p == null || !Files.exists(p, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return;   // missing: not an error
        checkNotLink(p, kind);
        // The file's own owner and mode first: the more specific reason wins.
        if (Files.getFileAttributeView(p, PosixFileAttributeView.class) != null) checkPosix(p, kind, uid);
        p = canonical(src, p, kind, uid);
        java.nio.file.attribute.BasicFileAttributes before = attrs(p, kind);
        trust(src, p, kind, uid);
        List<String> lines = java.util.Arrays.asList(readChecked(p, kind, before).split("\\r?\\n", -1));
        // [default] first, then the target section, so the target wins in this
        // file. Each section is its own source for the "given twice" rule (9.2).
        List<List<String[]>> defaults = new ArrayList<>(), target = new ArrayList<>();
        List<String[]> current = null;
        int targetLine = 0;
        for (int i = 0; i < lines.size(); i++) {
            String line = lines.get(i).trim();
            int no = i + 1;
            if (i == 0 && line.startsWith("﻿")) line = line.substring(1).trim();
            if (line.isEmpty() || line.startsWith("#") || line.startsWith(";")) continue;
            if (line.startsWith("[")) {
                if (!line.endsWith("]"))
                    throw new SQLException("session settings: " + kind + " " + p + " line " + no + ": a section header must end with ']'");
                String sec = line.substring(1, line.length() - 1).trim();
                current = new ArrayList<>();
                current.add(new String[]{sec});   // header row: the section name
                if (sec.equalsIgnoreCase("default")) defaults.add(current);
                else if (sectionMatches(sec, host, port, database, kind, p, no)) {
                    // 9.5: two section headers that both match the target are an error.
                    if (targetLine > 0)
                        throw new SQLException("session settings: " + kind + " " + p + ": the sections at line "
                            + targetLine + " and line " + no + " both match " + host + ":" + port + "/" + database);
                    targetLine = no;
                    target.add(current);
                }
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
        for (List<List<String[]>> group : java.util.Arrays.asList(defaults, target))
            for (List<String[]> sec : group) {
                Map<String, String> seen = new HashMap<>();
                String name = "the " + kind + " " + p + " section [" + sec.get(0)[0] + "]";
                for (String[] kv : sec.subList(1, sec.size()))
                    put(cat, chosen, seen, name, kv[0], kv[1], kind + " " + p + " line " + kv[2]);
            }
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
     *  come from the path again. On POSIX, canonical() (#110) makes sure
     *  that no lower-trust user can change a name in the path. */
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

    /** The owner and permission checks of 4.1, 9.1.1 and 9.5. uid is the
     *  POSIX owner the file must have. */
    static void trust(Sources src, Path p, String kind, long uid) throws SQLException {
        if (Files.getFileAttributeView(p, PosixFileAttributeView.class) != null) checkPosix(p, kind, uid);
        else if (src.windows) checkWindows(p, kind, src.env);
        else throw new SQLException("session settings: refusing the " + kind + " " + p
            + ": this file system has neither POSIX nor Windows ACL attributes");
    }

    /** POSIX: the numeric owner must be uid (9.5) and the file must not be
     *  group- or world-writable (section 4.1). */
    static void checkPosix(Path p, String kind, long uid) throws SQLException {
        PosixFileAttributes a;
        long actual;
        try {
            a = Files.readAttributes(p, PosixFileAttributes.class, java.nio.file.LinkOption.NOFOLLOW_LINKS);
            actual = ((Number) Files.getAttribute(p, "unix:uid", java.nio.file.LinkOption.NOFOLLOW_LINKS)).longValue();
        } catch (IOException | UnsupportedOperationException | IllegalArgumentException e) {
            throw new SQLException("session settings: cannot read the owner of the " + kind + " " + p + ": " + e, e);
        }
        Set<PosixFilePermission> perms = a.permissions();
        if (perms.contains(PosixFilePermission.GROUP_WRITE) || perms.contains(PosixFilePermission.OTHERS_WRITE))
            throw new SQLException("session settings: refusing the " + kind + " " + p
                + ": it is group-writable or world-writable");
        // 9.5: a POSIX user file may also be owned by root.
        if (actual != uid && !(kind.equals("user file") && actual == 0))
            throw new SQLException("session settings: refusing the " + kind + " " + p
                + ": it is owned by uid " + actual + " (" + a.owner().getName() + "), not by uid " + uid);
    }

    /** (#110) POSIX: the path that every later step uses. Java cannot read
     *  the attributes of an open channel, so the check and the read both use
     *  a path. The driver resolves the folder once to its canonical path (no
     *  symbolic link, no "." or "..") and requires every folder of that path,
     *  up to "/", to be owned by root or uid and not group- or world-writable
     *  unless it has the sticky bit. Then no lower-trust user can rename or
     *  exchange any name in the path, so the file that the check sees is the
     *  file that the read gets. Other systems: p unchanged. */
    static Path canonical(Sources src, Path p, String kind, long uid) throws SQLException {
        if (Files.getFileAttributeView(p, PosixFileAttributeView.class) == null) return p;
        Path abs = p.toAbsolutePath();
        // The configured path itself must also be safe, so a link on it
        // cannot choose which file the driver reads: no "." or "..", and
        // each lexical ancestor passes the folder rule without following
        // links (a symbolic link must be owned by root or uid).
        for (Path n : abs)
            if (n.toString().equals(".") || n.toString().equals(".."))
                throw new SQLException("session settings: refusing the " + kind + " " + p + ": the path holds '.' or '..'");
        for (Path x = abs.getParent(); x != null; x = x.getParent()) {
            String why = posixDirRefusal(x, uid);
            if (why != null)
                throw new SQLException("session settings: refusing the " + kind + " " + p + ": the directory "
                    + x + " " + why + ", so another user could replace the file between the check and the read");
        }
        Path real;
        try {
            real = abs.getParent().toRealPath().resolve(abs.getFileName().toString());
        } catch (IOException | NullPointerException e) {
            throw new SQLException("session settings: refusing the " + kind + " " + p
                + ": cannot resolve its directory: " + e, e);
        }
        for (Path x = real.getParent(); x != null; x = x.getParent()) {
            String why = posixDirRefusal(x, uid);
            if (why != null)
                throw new SQLException("session settings: refusing the " + kind + " " + p + ": the directory "
                    + x + " " + why + ", so another user could replace the file between the check and the read");
        }
        checkNotLink(real, kind);
        return real;
    }

    static String posixDirRefusal(Path x, long uid) throws SQLException {
        long owner;
        int mode;
        try {
            owner = ((Number) Files.getAttribute(x, "unix:uid", java.nio.file.LinkOption.NOFOLLOW_LINKS)).longValue();
            mode = ((Number) Files.getAttribute(x, "unix:mode", java.nio.file.LinkOption.NOFOLLOW_LINKS)).intValue();
        } catch (IOException | UnsupportedOperationException | IllegalArgumentException e) {
            throw new SQLException("session settings: cannot read the owner and mode of the directory " + x + ": " + e, e);
        }
        if ((mode & 0170000) == 0120000)   // a symbolic link: only its owner can change it
            return owner == 0 || owner == uid ? null : "is a symbolic link owned by uid " + owner + ", not by root or uid " + uid;
        return posixDirVerdict(owner, mode, uid);
    }

    /** Pure: null when a directory with this owner and mode is safe. */
    static String posixDirVerdict(long owner, int mode, long uid) {
        if (owner != 0 && owner != uid) return "is owned by uid " + owner + ", not by root or uid " + uid;
        boolean sticky = (mode & 01000) != 0;
        if ((mode & 022) != 0 && !sticky) return "is group-writable or world-writable without the sticky bit";
        return null;
    }

    /** The real uid of this process: the unix:uid of a file it creates. This
     *  does not depend on -Duser.name. Cached once per process. */
    private static long processUid = -1;
    static synchronized long processUid() throws SQLException {
        if (processUid >= 0) return processUid;
        Path t = null;
        try {
            t = Files.createTempFile("smartwire-uid-", ".tmp");
            processUid = ((Number) Files.getAttribute(t, "unix:uid")).longValue();
            return processUid;
        } catch (IOException | UnsupportedOperationException | IllegalArgumentException e) {
            throw new SQLException("session settings: cannot find the uid of this process: " + e, e);
        } finally {
            if (t != null) try { Files.deleteIfExists(t); } catch (IOException e) {
                SmartWireConnection.LOG.warning("session settings: cannot delete " + t + ": " + e);
            }
        }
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
            if (!kind.equals("user file")) {
                Path dir = p.toAbsolutePath().getParent();
                for (Path x : dir == null ? java.util.Arrays.asList(p) : java.util.Arrays.asList(p, dir)) {
                    java.nio.file.attribute.AclFileAttributeView v =
                        Files.getFileAttributeView(x, java.nio.file.attribute.AclFileAttributeView.class);
                    if (v == null) throw new SQLException("session settings: refusing the " + kind + " " + p
                        + ": cannot read the owner and ACL of " + x);
                    String why = windowsRefusal(v.getOwner().getName(), v.getAcl(), null, null);
                    if (why != null) throw new SQLException("session settings: refusing the " + kind + " " + p
                        + ": " + (x == p ? "the file" : "its directory " + x) + " " + why);
                }
            } else {
                java.nio.file.attribute.AclFileAttributeView v =
                    Files.getFileAttributeView(p, java.nio.file.attribute.AclFileAttributeView.class);
                if (v == null) throw new SQLException("session settings: refusing the " + kind + " " + p
                    + ": cannot read its owner and ACL");
                String why = windowsRefusal(v.getOwner().getName(), v.getAcl(),
                    env.getOrDefault("USERNAME", System.getProperty("user.name")), env.get("USERDOMAIN"));
                if (why != null) throw new SQLException("session settings: refusing the " + kind + " " + p + ": the file " + why);
            }
        } catch (IOException e) {
            throw new SQLException("session settings: cannot read the owner or ACL of the " + kind + " " + p + ": " + e, e);
        }
    }

    /** Machine file and site catalog: user == null. */
    static String windowsMachineRefusal(String owner, List<java.nio.file.attribute.AclEntry> acl) {
        return windowsRefusal(owner, acl, null, null);
    }

    /** Pure check: null when the owner and the ACL are safe, else the reason.
     *  user == null: machine rules (owner SYSTEM, Administrators or
     *  TrustedInstaller). Otherwise user-file rules (9.5): the owner may also
     *  be that user, and that user may also hold write rights. */
    static String windowsRefusal(String owner, List<java.nio.file.attribute.AclEntry> acl, String user, String domain) {
        boolean ownerOk = WINDOWS_TRUSTED.contains(owner) || (user != null && windowsIsCurrentUser(owner, user, domain));
        if (!ownerOk)
            return "is owned by '" + owner + "', not by " + (user == null ? "" : "the current user, ")
                + "SYSTEM, Administrators or TrustedInstaller";
        // (#111) Java gives an empty list for a NULL DACL (every user may
        // write) and for an empty DACL (nobody may). It cannot tell the two
        // apart, so it refuses both (fail closed), as the Python driver does.
        if (acl == null || acl.isEmpty())
            return "has no ACL entries (a NULL DACL lets every user write it)";
        for (java.nio.file.attribute.AclEntry e : acl) {
            if (e.type() != java.nio.file.attribute.AclEntryType.ALLOW) continue;
            String who = e.principal().getName();
            if (WINDOWS_TRUSTED.contains(who)) continue;
            if (user != null && windowsIsCurrentUser(who, user, domain)) continue;
            // (#111) Java decodes only the specific rights. An ALLOW entry
            // with none of them holds only GENERIC_* bits (GENERIC_WRITE or
            // GENERIC_ALL among them), which Java cannot see: refuse it.
            // An inherit-only entry gives no right on this object. Measured
            // on Windows: every new folder under C:\ProgramData inherits
            // CREATOR OWNER (OI)(CI)(IO) GENERIC_ALL, which Java decodes to
            // no rights; Windows stores an effective GENERIC_* entry expanded.
            if (e.permissions().isEmpty()
                    && !e.flags().contains(java.nio.file.attribute.AclEntryFlag.INHERIT_ONLY))
                return "gives '" + who + "' an entry with only generic rights, which may include GENERIC_WRITE or GENERIC_ALL";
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
