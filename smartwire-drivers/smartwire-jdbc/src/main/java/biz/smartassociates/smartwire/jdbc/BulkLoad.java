package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.BufferedOutputStream;
import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.channels.Channels;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.Charset;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CharsetEncoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.OpenOption;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.FileAttribute;
import java.nio.file.attribute.PosixFilePermissions;
import java.sql.SQLDataException;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.LocalTime;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * CATALOG-AND-LOAD.md section 7: the bulk load of {@link SmartWireLoad}. A
 * port of the Python reference (smartwire/load.py). Every rule comes from
 * the shipped bulk-load.json; the only list in this class is the map from a
 * Java value to a kind ({@link #kindOf}).
 */
final class BulkLoad {
    private BulkLoad() { }

    static final String RESOURCE = "/biz/smartassociates/smartwire/jdbc/bulk-load.json";
    /** The 'version' of the file layout that this reader knows. */
    static final int SUPPORTED_FILE_VERSION = 1;

    // SQLSTATEs of the load's own errors.
    static final String ARG = "HY024", NAME = "42602", ROW = "22000", RULES = "XX000", FILE = "58030", STATE = "HY000";

    /** A column type of the caller goes into the SQL text: words, and an optional (n) or (n,m). */
    private static final Pattern SQL_TYPE = Pattern.compile(
        "\\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\\(\\s*[0-9]+\\s*(?:,\\s*[0-9]+\\s*)?\\))?\\z");
    private static final Pattern TAG = Pattern.compile("\\AINSERT [0-9]+ ([0-9]+)\\z");
    private static final Pattern PLACEHOLDER = Pattern.compile("\\{([a-z_]+)\\}");
    /** A line of the "Found bad records" list of an .nzlog file: {@code 1: 6(16) [3, DATE] month greater than 12, ...}. */
    static final Pattern BAD_LINE = Pattern.compile("^\\s*\\d+:\\s+(\\d+)\\(\\d+\\)\\s+\\[(\\d+),\\s*([^\\]]*)\\]\\s*(.*)$");

    /** Tests: a parsed document that replaces the shipped file (null = the shipped file). */
    static volatile Map<String, Object> docForTests;

    // ---------------------------------------------------------------- the file

    private static Map<String, Object> shipped;

    @SuppressWarnings("unchecked")
    static synchronized Map<String, Object> document() throws SQLException {
        Map<String, Object> t = docForTests;
        if (t != null) return t;
        if (shipped != null) return shipped;
        try (InputStream in = BulkLoad.class.getResourceAsStream(RESOURCE)) {
            if (in == null) throw new SQLException("the driver jar has no bulk-load.json", RULES);
            Object root = new SessionSettings.Json(new String(in.readAllBytes(), StandardCharsets.UTF_8)).parseDocument();
            shipped = check(root);
            return shipped;
        } catch (IOException | RuntimeException e) {
            throw new SQLException("bulk-load.json cannot be read: " + e.getMessage(), RULES, e);
        }
    }

    /** The structure that this reader relies on: a damaged or newer file is an error at load time. */
    @SuppressWarnings("unchecked")
    static Map<String, Object> check(Object root) throws SQLException {
        if (!(root instanceof Map)) throw new SQLException("bulk-load.json is not an object", RULES);
        Map<String, Object> doc = (Map<String, Object>) root;
        Object v = doc.get("version");
        if (!(v instanceof Number) || ((Number) v).intValue() != SUPPORTED_FILE_VERSION)
            throw new SQLException("bulk-load.json: file version " + v + " is not supported (this driver reads version "
                + SUPPORTED_FILE_VERSION + ")", RULES);
        for (String n : new String[]{"statements", "using_options", "kind_merge", "type_rules", "text_rules",
                "column_encodings", "float_text_rules", "value_refusals", "target_relation_types"})
            if (!(doc.get(n) instanceof List)) throw new SQLException("bulk-load.json: '" + n + "' must be a list", RULES);
        for (String n : new String[]{"escape_rules", "csv_rules"})
            if (!(doc.get(n) instanceof Map)) throw new SQLException("bulk-load.json: '" + n + "' must be an object", RULES);
        checkRuleKeys(doc);
        return doc;
    }

    /** The column encodings that the Writer implements. */
    static final Set<String> ENCODINGS = Set.of("latin9", "utf-8", "ascii", "binary");
    /** The float text forms that valueText implements. */
    static final Set<String> FLOAT_FORMS = Set.of("positional", "shortest");
    private static final Set<String> STATS = Set.of("min_value", "max_value", "precision", "scale", "max_chars", "max_bytes");
    private static final Set<String> OPTION_PLACEHOLDERS = Set.of("maxerrors", "logdir");
    private static final Set<String> CSV_KEYS = Set.of("encoding", "strip_bom", "unquoted_empty", "quoted_empty", "record_ends",
        "skip_empty_lines", "conflict_kind", "about");
    private static final Set<String> ESCAPE_KEYS = Set.of("delimiter", "escape", "null_marker", "record_end", "escaped_characters",
        "refused_characters", "about", "proof");

    private static SQLException unknownRule(String what) {
        return new SQLException("bulk-load.json: " + what + "; this driver does not implement it", RULES);
    }

    private static boolean ascii(Object v) {
        return v instanceof String && !((String) v).isEmpty() && ((String) v).chars().allMatch(c -> c < 0x80);
    }

    /**
     * RULE KEYS (review of #1117, N4): every key of csv_rules and
     * escape_rules, and every encoding, form and kind value, is one that this
     * reader implements. CsvReader reads an unquoted empty field as NULL, a
     * quoted empty field as the empty string, and CR LF, LF and CR as record
     * ends; a file that asks for another behaviour is refused, never read
     * with the hard-coded one. An unknown encoding was read as ASCII.
     */
    @SuppressWarnings("unchecked")
    static void checkRuleKeys(Map<String, Object> doc) throws SQLException {
        Map<String, Object> csv = map(doc, "csv_rules");
        for (String k : csv.keySet()) if (!CSV_KEYS.contains(k)) throw unknownRule("csv_rules has the key '" + k + "'");
        if (!"utf-8".equals(csv.get("encoding"))) throw unknownRule("csv_rules.encoding is '" + csv.get("encoding") + "' (only utf-8 is known)");
        if (!"null".equals(csv.get("unquoted_empty")))
            throw unknownRule("csv_rules.unquoted_empty is '" + csv.get("unquoted_empty") + "' (only null is known)");
        if (!"empty_string".equals(csv.get("quoted_empty")))
            throw unknownRule("csv_rules.quoted_empty is '" + csv.get("quoted_empty") + "' (only empty_string is known)");
        for (String k : new String[]{"strip_bom", "skip_empty_lines"})
            if (!(csv.get(k) instanceof Boolean)) throw unknownRule("csv_rules." + k + " is not true or false");
        Object ends = csv.get("record_ends");
        if (!(ends instanceof List) || ((List<?>) ends).size() != 3 || !new HashSet<>((List<?>) ends).equals(Set.of("\r\n", "\n", "\r")))
            throw unknownRule("csv_rules.record_ends is not [CR LF, LF, CR] (the only record ends that the reader knows)");
        Set<Object> kinds = new HashSet<>();
        if (doc.get("value_kinds") instanceof List)
            for (Object r : (List<?>) doc.get("value_kinds")) if (r instanceof Map) kinds.add(((Map<?, ?>) r).get("kind"));
        if (!kinds.contains(csv.get("conflict_kind")))
            throw unknownRule("csv_rules.conflict_kind is '" + csv.get("conflict_kind") + "', not a value kind");

        Map<String, Object> esc = map(doc, "escape_rules");
        for (String k : esc.keySet()) if (!ESCAPE_KEYS.contains(k)) throw unknownRule("escape_rules has the key '" + k + "'");
        for (String k : new String[]{"delimiter", "escape", "null_marker", "record_end"})
            if (!ascii(esc.get(k))) throw unknownRule("escape_rules." + k + " is not an ASCII text");
        if (((String) esc.get("escape")).length() != 1) throw unknownRule("escape_rules.escape is not one character");
        for (String k : new String[]{"escaped_characters", "refused_characters"}) {
            Object l = esc.get(k);
            boolean ok = l instanceof List;
            if (ok) for (Object c : (List<?>) l) ok &= c instanceof String && ((String) c).length() == 1;
            if (!ok) throw unknownRule("escape_rules." + k + " is not a list of single characters");
        }

        for (Map<String, Object> r : on(list(doc, "column_encodings")))
            if (!ENCODINGS.contains(r.get("encoding")))
                throw unknownRule("column_encodings has the encoding '" + r.get("encoding") + "' (known: " + new TreeSet<>(ENCODINGS) + ")");
        for (Map<String, Object> r : on(list(doc, "float_text_rules")))
            if (!FLOAT_FORMS.contains(r.get("form")))
                throw unknownRule("float_text_rules has the form '" + r.get("form") + "' (known: " + new TreeSet<>(FLOAT_FORMS) + ")");
        for (Map<String, Object> r : on(list(doc, "text_rules")))
            if (!TextRules.KNOWN.contains(r.get("kind")))
                throw unknownRule("text_rules has the kind '" + r.get("kind") + "', which cannot come from CSV text");
        for (Map<String, Object> r : on(list(doc, "value_refusals")))
            if (!(r.get("ignore_case") instanceof Boolean)) throw unknownRule("value_refusals.ignore_case is not true or false");
        // (a) a limit names a known stat, with the keys stat, min and max only;
        // (b) a template names known stats. A misspelt name would otherwise
        // fail at the first load that needs the row, or pick the wrong type.
        for (Map<String, Object> r : on(list(doc, "type_rules"))) {
            if (r.get("limits") instanceof List)
                for (Object o : (List<?>) r.get("limits")) {
                    if (!(o instanceof Map) || !STATS.contains(((Map<?, ?>) o).get("stat"))
                            || !Set.of("stat", "min", "max").containsAll(((Map<?, ?>) o).keySet()))
                        throw unknownRule("type_rules has a limit with an unknown stat or key (known stats: " + new TreeSet<>(STATS)
                            + "; keys stat, min, max)");
                }
            Matcher m = PLACEHOLDER.matcher(String.valueOf(r.get("template") == null ? "" : r.get("template")));
            while (m.find())
                if (!STATS.contains(m.group(1))) throw unknownRule("type_rules has the template placeholder {" + m.group(1) + "}");
        }
        // (c) using_options names only maxerrors and logdir.
        for (Map<String, Object> r : on(list(doc, "using_options"))) {
            Matcher m = PLACEHOLDER.matcher(String.valueOf(r.get("value") == null ? "" : r.get("value")));
            while (m.find())
                if (!OPTION_PLACEHOLDERS.contains(m.group(1))) throw unknownRule("using_options has the placeholder {" + m.group(1) + "}");
        }
    }

    /** Active rows only (7.5 rule 11): a row that is switched off may name a value that this driver does not know yet. */
    private static List<Map<String, Object>> on(List<Map<String, Object>> rows) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map<String, Object> r : rows) if (Boolean.TRUE.equals(r.get("is_active"))) out.add(r);
        return out;
    }

    @SuppressWarnings("unchecked")
    private static List<Map<String, Object>> list(Map<String, Object> doc, String key) {
        return (List<Map<String, Object>>) doc.get(key);
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> map(Map<String, Object> doc, String key) {
        return (Map<String, Object>) doc.get(key);
    }

    private static long order(Map<String, Object> r) { return ((Number) r.get("rule_order")).longValue(); }

    /** The active rows in the version range, in rule_order. */
    static List<Map<String, Object>> active(List<Map<String, Object>> rows, int[] version) throws SQLException {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map<String, Object> r : rows)
            if (Boolean.TRUE.equals(r.get("is_active")) && CatalogQueries.inRange(r, version)) out.add(r);
        out.sort(Comparator.comparingLong(BulkLoad::order));
        return out;
    }

    static String statement(Map<String, Object> doc, String key, int[] version, Map<String, String> values) throws SQLException {
        for (Map<String, Object> row : active(list(doc, "statements"), version)) {
            if (!key.equals(row.get("key"))) continue;
            Matcher m = PLACEHOLDER.matcher(String.valueOf(row.get("sql")));
            StringBuilder b = new StringBuilder();
            while (m.find()) {
                String v = values.get(m.group(1));
                if (v == null) throw new SQLException("bulk-load.json statement '" + key + "': unknown placeholder {" + m.group(1) + "}", RULES);
                m.appendReplacement(b, Matcher.quoteReplacement(v));
            }
            m.appendTail(b);
            return b.toString();
        }
        throw new SQLException("bulk-load.json has no active statement '" + key + "' for NPS " + versionText(version), RULES);
    }

    private static String versionText(int[] v) {
        StringBuilder b = new StringBuilder();
        for (int n : v) b.append(b.length() == 0 ? "" : ".").append(n);
        return b.toString();
    }

    /** The first active row whose pattern matches the START of text (Python re.match with re.S). */
    private static Map<String, Object> firstMatch(List<Map<String, Object>> rows, int[] version, String field, String text, String what)
            throws SQLException {
        for (Map<String, Object> row : active(rows, version))
            if (Pattern.compile(String.valueOf(row.get(field)), Pattern.DOTALL).matcher(text).lookingAt()) return row;
        throw new SQLException("bulk-load.json has no active " + what + " row for '" + text + "'", RULES);
    }

    // ---------------------------------------------------------------- names and SQL

    /**
     * The name refusals that need no server. The load calls this for the
     * table and the schema before the version query and before any other
     * statement, and resolveName calls it again for every column name.
     */
    private static void checkName(String what, String name) throws SQLException {
        if (name == null || name.isEmpty() || name.indexOf('\0') >= 0)
            throw new SQLException(what + " must be a non-empty name with no NUL character (got "
                + (name == null ? "null" : "'" + name.replace("\0", "\\0") + "'") + ")", NAME);
        if (name.startsWith("\"")) {
            String inner = name.length() >= 2 && name.endsWith("\"") ? name.substring(1, name.length() - 1) : null;
            if (inner == null || inner.replace("\"\"", "").indexOf('"') >= 0)
                throw new SQLException(what + " '" + name + "': a quoted name must start and end with a double quote, with \"\""
                    + " for a double quote inside", NAME);
            if (inner.isEmpty()) throw new SQLException(what + " '" + name + "': a quoted name must not be empty", NAME);
        } else if (name.indexOf('"') >= 0) {
            throw new SQLException(what + " '" + name + "': a plain name must not hold a double quote; write the name in double"
                + " quotes, with \"\" for a double quote inside", NAME);
        } else if (name.indexOf('.') >= 0) {
            throw new SQLException(what + " '" + name + "': a plain name must not hold a '.'; give the schema in the options,"
                + " or write the name in double quotes", NAME);
        }
    }

    /**
     * The name as NPS stores it. ONE parser: the catalog fold (through the
     * connection) folds a plain name and reads a name in double quotes. The
     * load is stricter than the catalog on four inputs and refuses them
     * BEFORE the call, before any statement: an empty quoted name (""), a
     * plain name with a double quote inside (a"b, abc"), a quoted name that
     * is not complete (a lone quote), and a plain name with a '.' (the
     * catalog would fold sales.orders to one table named SALES.ORDERS; the
     * caller must quote the name or give the schema).
     */
    static String resolveName(String what, String name, SmartWireConnection conn) throws SQLException {
        checkName(what, name);
        return conn.foldName(name);
    }

    static String ident(String name) { return "\"" + name.replace("\"", "\"\"") + "\""; }

    static String literal(String text) { return "'" + text.replace("'", "''") + "'"; }

    /**
     * The path text that goes into the SQL. A Windows path must have no
     * verbatim prefix (\\?\): the server sends the text back in its file
     * request, and the prefix is no path that NPS documents. Java's real
     * path has no prefix; this keeps it so.
     */
    static String sqlPath(String p) {
        return WireConnection.stripVerbatim(p);   // one function for the SQL text and the containment checks
    }

    /** null, or [name, TYPE or null] from the options; the type text is checked. */
    static List<String[]> parseColumns(SmartWireLoad.Options o) throws SQLException {
        if (o.columns.isEmpty()) return null;
        List<String[]> out = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        for (String[] c : o.columns) {
            String name = c[0], type = c[1];
            checkName("a column name", name);
            if (type != null) {
                type = String.join(" ", type.trim().split("\\s+"));
                if (!SQL_TYPE.matcher(type).matches())
                    throw new SQLException("columns: '" + type + "' is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)", ARG);
                type = type.toUpperCase(Locale.ROOT);
            }
            if (!seen.add(name)) throw new SQLException("columns: '" + name + "' is given twice", NAME);
            out.add(new String[]{name, type});
        }
        return out;
    }

    // ---------------------------------------------------------------- value kinds

    /**
     * The kind of a Java value (bulk-load.json value_kinds), or null for
     * null. The only list of types in this class. Another type is an error.
     */
    static String kindOf(Object v) throws SQLException {
        if (v == null) return null;
        if (v instanceof Boolean) return "boolean";
        if (v instanceof Byte || v instanceof Short || v instanceof Integer || v instanceof Long || v instanceof BigInteger) return "integer";
        if (v instanceof BigDecimal) return "decimal";
        if (v instanceof Float || v instanceof Double) return "float";
        if (v instanceof java.sql.Timestamp || v instanceof LocalDateTime) return "timestamp";
        if (v instanceof java.sql.Date || v instanceof LocalDate) return "date";
        if (v instanceof java.sql.Time || v instanceof LocalTime) return "time";
        if (v instanceof String) return "text";
        if (v instanceof byte[]) return "bytes";
        if (v instanceof java.time.OffsetDateTime || v instanceof java.time.ZonedDateTime || v instanceof java.time.Instant
                || v instanceof java.time.OffsetTime)
            throw new SQLException("a " + v.getClass().getSimpleName() + " has a time zone, and NPS TIMESTAMP and TIME have none;"
                + " give a LocalDateTime or LocalTime", ROW);
        throw new SQLException("a " + v.getClass().getName() + " value cannot load; give Boolean, Integer, Long, BigInteger,"
            + " BigDecimal, Double, Float, String, byte[], LocalDate, LocalTime, LocalDateTime or java.sql.Date, Time, Timestamp", ROW);
    }

    /** A row value that cannot load: the message says why. */
    static final class BadValue extends Exception {
        private static final long serialVersionUID = 1L;
        BadValue(String m) { super(m); }
    }

    private static String twoDigits(int n) { return n < 10 ? "0" + n : Integer.toString(n); }

    private static String fraction(int nanos) throws BadValue {
        if (nanos % 1000 != 0) throw new BadValue("a value with nanoseconds: NPS keeps microseconds");
        if (nanos == 0) return "";
        String us = Integer.toString(nanos / 1000);
        return "." + "000000".substring(us.length()) + us;
    }

    private static String dateText(LocalDate d) throws BadValue {
        int y = d.getYear();
        // EXCEPTION PRIVACY: the year is a part of the value, so the message does not give it.
        if (y < 1 || y > 9999) throw new BadValue("the year is outside 1 to 9999");
        String ys = Integer.toString(y);
        return "0000".substring(ys.length()) + ys + "-" + twoDigits(d.getMonthValue()) + "-" + twoDigits(d.getDayOfMonth());
    }

    private static String timeText(LocalTime t) throws BadValue {
        return twoDigits(t.getHour()) + ":" + twoDigits(t.getMinute()) + ":" + twoDigits(t.getSecond()) + fraction(t.getNano());
    }

    /** The shortest text of a double (exponent allowed), inf, -inf or nan. */
    private static String shortest(Object v) {
        double d = ((Number) v).doubleValue();
        if (Double.isNaN(d)) return "nan";
        if (Double.isInfinite(d)) return d > 0 ? "inf" : "-inf";
        // A Float goes as the number text of a bound Float (#268), so both paths store the same value.
        return v instanceof Float ? SmartWirePreparedStatement.floatNumberText((Float) v) : Double.toString(d);
    }

    /**
     * The text of a value (bulk-load.json value_kinds), or the bytes for the
     * kind bytes. BadValue says why a value cannot load.
     */
    static Object valueText(Object v, String kind, String floatForm) throws BadValue {
        switch (kind) {
            case "boolean": return ((Boolean) v) ? "1" : "0";
            case "integer": return v.toString();
            case "decimal": return ((BigDecimal) v).toPlainString();
            case "float": {
                double d = ((Number) v).doubleValue();
                if ("positional".equals(floatForm)) {
                    // The external-table reader refuses an exponent in a NUMERIC column (#842).
                    if (Double.isNaN(d) || Double.isInfinite(d)) throw new BadValue("NaN or infinity cannot load into a NUMERIC column");
                    return new BigDecimal(shortest(v)).toPlainString();
                }
                return shortest(v);
            }
            case "timestamp": {
                LocalDateTime t = v instanceof java.sql.Timestamp ? ((java.sql.Timestamp) v).toLocalDateTime() : (LocalDateTime) v;
                return dateText(t.toLocalDate()) + " " + timeText(t.toLocalTime());
            }
            case "date": return dateText(v instanceof java.sql.Date ? ((java.sql.Date) v).toLocalDate() : (LocalDate) v);
            case "time": return timeText(v instanceof java.sql.Time ? ((java.sql.Time) v).toLocalTime() : (LocalTime) v);
            case "bytes": return v;
            default: return v;   // text
        }
    }

    // CSV: after a text_rules pattern matches, the value must also convert to
    // its kind; otherwise the next rule is tried ("2024-13-45" is text).
    private static final java.time.format.DateTimeFormatter DATE_F = java.time.format.DateTimeFormatter.ofPattern("uuuu-MM-dd")
        .withResolverStyle(java.time.format.ResolverStyle.STRICT);

    static boolean converts(String kind, String text) {
        try {
            switch (kind) {
                case "integer": new BigInteger(text); return true;
                case "decimal": new BigDecimal(text); return true;
                case "float": Double.parseDouble(text); return true;
                case "boolean": return text.equals("1") || text.equals("0");
                case "date": return LocalDate.parse(text, DATE_F).getYear() >= 1;
                case "timestamp": {
                    int sp = text.indexOf(' ');
                    if (sp < 0) return false;
                    return LocalDate.parse(text.substring(0, sp), DATE_F).getYear() >= 1 && time(text.substring(sp + 1));
                }
                case "time": return time(text);
                case "text": return true;
                default: return false;
            }
        } catch (RuntimeException e) {
            return false;
        }
    }

    /** HH:MM:SS with an optional fraction of 1 to 6 digits, as Python strptime %H:%M:%S[.%f] reads it. */
    private static boolean time(String t) {
        String main = t, frac = null;
        int dot = t.indexOf('.');
        if (dot >= 0) { main = t.substring(0, dot); frac = t.substring(dot + 1); }
        if (frac != null && (frac.isEmpty() || frac.length() > 6 || !frac.chars().allMatch(c -> c >= '0' && c <= '9'))) return false;
        LocalTime.parse(main, java.time.format.DateTimeFormatter.ofPattern("HH:mm:ss").withResolverStyle(java.time.format.ResolverStyle.STRICT));
        return true;
    }

    /** The CSV text rules: the first active rule whose pattern matches the WHOLE value and whose kind converts it. */
    static final class TextRules {
        final List<Pattern> patterns = new ArrayList<>();
        final List<String> kinds = new ArrayList<>();
        static final Set<String> KNOWN = Set.of("integer", "decimal", "float", "boolean", "date", "timestamp", "time", "text");

        TextRules(Map<String, Object> doc, int[] version) throws SQLException {
            for (Map<String, Object> r : active(list(doc, "text_rules"), version)) {
                String k = String.valueOf(r.get("kind"));
                if (!KNOWN.contains(k)) throw new SQLException("text_rules: the kind '" + k + "' cannot come from CSV text", RULES);
                patterns.add(Pattern.compile(String.valueOf(r.get("pattern")), Pattern.DOTALL));
                kinds.add(k);
            }
        }

        String kind(String text) throws SQLException {
            for (int i = 0; i < patterns.size(); i++)
                if (patterns.get(i).matcher(text).matches() && converts(kinds.get(i), text)) return kinds.get(i);
            // EXCEPTION PRIVACY: the length, never the value; the caller adds the line and the column.
            throw new SQLException("text_rules: no rule reads a value of " + text.codePointCount(0, text.length()) + " characters", RULES);
        }
    }

    // ---------------------------------------------------------------- columns

    /** One loaded column: its name, its SQL type, how its values are written, and the statistics of a new column. */
    static final class Col {
        final String name;
        /** The name that the caller gave (a key of a mapping row). */
        String key;
        String sqlType;
        final Set<String> kinds = new TreeSet<>();
        BigInteger minValue, maxValue;
        int intDigits, scale, maxChars, maxBytes;
        String encoding, floatForm;
        final List<Pattern> refusals = new ArrayList<>();
        final List<String> refusalReasons = new ArrayList<>();

        Col(String name, String sqlType) { this.name = name; this.key = name; this.sqlType = sqlType; }

        /** Collect the kind and the statistics of one value (pass 1). */
        void observe(String kind, Object value, String csvText) {
            kinds.add(kind);
            // loadCsv: a conflict of kinds makes the column text, so the length of every value counts.
            if (csvText != null) maxChars = Math.max(maxChars, csvText.codePointCount(0, csvText.length()));
            switch (kind) {
                case "integer": {
                    BigInteger v = value instanceof BigInteger ? (BigInteger) value : BigInteger.valueOf(((Number) value).longValue());
                    minValue = minValue == null ? v : minValue.min(v);
                    maxValue = maxValue == null ? v : maxValue.max(v);
                    intDigits = Math.max(intDigits, v.abs().toString().length());
                    break;
                }
                case "decimal": {
                    String p = ((BigDecimal) value).abs().toPlainString();
                    int dot = p.indexOf('.');
                    String whole = dot < 0 ? p : p.substring(0, dot), frac = dot < 0 ? "" : p.substring(dot + 1);
                    int lead = 0;
                    while (lead < whole.length() && whole.charAt(lead) == '0') lead++;
                    intDigits = Math.max(intDigits, whole.length() - lead);
                    scale = Math.max(scale, frac.length());
                    break;
                }
                case "text": { String s = (String) value; maxChars = Math.max(maxChars, s.codePointCount(0, s.length())); break; }
                case "bytes": maxBytes = Math.max(maxBytes, ((byte[]) value).length); break;
                default: break;
            }
        }

        Map<String, Object> stats() {
            Map<String, Object> s = new HashMap<>();
            s.put("min_value", minValue);
            s.put("max_value", maxValue);
            s.put("precision", BigInteger.valueOf(Math.max(1, intDigits + scale)));
            s.put("scale", BigInteger.valueOf(scale));
            s.put("max_chars", BigInteger.valueOf(Math.max(1, maxChars)));
            s.put("max_bytes", BigInteger.valueOf(Math.max(1, maxBytes)));
            return s;
        }

        /** The write rules of the column type (column_encodings, float_text_rules, value_refusals). */
        void bindRules(Map<String, Object> doc, int[] version) throws SQLException {
            String t = sqlType.toUpperCase(Locale.ROOT);
            encoding = String.valueOf(firstMatch(list(doc, "column_encodings"), version, "format_type_pattern", t, "column_encodings").get("encoding"));
            floatForm = String.valueOf(firstMatch(list(doc, "float_text_rules"), version, "format_type_pattern", t, "float_text_rules").get("form"));
            // RULE KEYS: a value that the Writer does not implement is an error
            // here, before the CREATE and the INSERT, also for a document that
            // did not pass check().
            if (!ENCODINGS.contains(encoding)) throw unknownRule("column_encodings has the encoding '" + encoding + "' for " + t);
            if (!FLOAT_FORMS.contains(floatForm)) throw unknownRule("float_text_rules has the form '" + floatForm + "' for " + t);
            for (Map<String, Object> r : active(list(doc, "value_refusals"), version)) {
                if (!Pattern.compile(String.valueOf(r.get("format_type_pattern")), Pattern.DOTALL).matcher(t).lookingAt()) continue;
                int flags = Pattern.DOTALL | (Boolean.TRUE.equals(r.get("ignore_case")) ? Pattern.CASE_INSENSITIVE : 0);
                refusals.add(Pattern.compile(String.valueOf(r.get("text_pattern")), flags));
                refusalReasons.add(String.valueOf(r.get("reason")));
            }
        }
    }

    /** The kind of a new column from the kinds of its values (kind_merge). */
    static String mergeKind(Map<String, Object> doc, int[] version, Col col, String conflictKind, String label) throws SQLException {
        if (col.kinds.isEmpty()) return String.valueOf(doc.get("null_kind"));
        java.util.Iterator<String> it = col.kinds.iterator();
        String kind = it.next();
        while (it.hasNext()) {
            String other = it.next(), merged = null;
            for (Map<String, Object> row : active(list(doc, "kind_merge"), version)) {
                List<?> ks = (List<?>) row.get("kinds");
                if (new HashSet<>(ks).equals(Set.of(kind, other))) { merged = String.valueOf(row.get("result")); break; }
            }
            if (merged == null) {
                if (conflictKind == null)
                    throw new SQLException(label + ": column " + col.name + " holds " + kind + " and " + other
                        + " values; give its type in the options", ARG);
                return conflictKind;
            }
            kind = merged;
        }
        return kind;
    }

    /** The SQL type of a new column of a kind: the first type_rules row whose limits hold. */
    @SuppressWarnings("unchecked")
    static String typeFor(Map<String, Object> doc, int[] version, Col col, String kind, String label) throws SQLException {
        Map<String, Object> stats = col.stats();
        for (Map<String, Object> row : active(list(doc, "type_rules"), version)) {
            if (!kind.equals(row.get("kind"))) continue;
            boolean ok = true;
            for (Object o : (List<?>) row.get("limits")) {
                Map<String, Object> lim = (Map<String, Object>) o;
                Object value = stats.get(String.valueOf(lim.get("stat")));
                if (value == null) { ok = false; break; }
                BigDecimal v = new BigDecimal((BigInteger) value);
                if (lim.get("min") != null && v.compareTo(new BigDecimal(lim.get("min").toString())) < 0) { ok = false; break; }
                if (lim.get("max") != null && v.compareTo(new BigDecimal(lim.get("max").toString())) > 0) { ok = false; break; }
            }
            if (!ok) continue;
            Matcher m = PLACEHOLDER.matcher(String.valueOf(row.get("template")));
            StringBuilder b = new StringBuilder();
            while (m.find()) {
                Object v = stats.get(m.group(1));
                if (v == null) throw new SQLException("type_rules: unknown placeholder {" + m.group(1) + "}", RULES);
                m.appendReplacement(b, Matcher.quoteReplacement(v.toString()));
            }
            m.appendTail(b);
            return b.toString();
        }
        StringBuilder s = new StringBuilder();
        for (Map.Entry<String, Object> e : new java.util.TreeMap<>(stats).entrySet())
            s.append(s.length() == 0 ? "" : ", ").append(e.getKey()).append('=').append(e.getValue());
        throw new SQLException(label + ": no type rule of bulk-load.json fits the " + kind + " values of column " + col.name
            + " (" + s + "); give its type in the options", RULES);
    }

    // ---------------------------------------------------------------- the writer

    /** Escapes and encodes the fields of one record (escape_rules). */
    static final class Writer {
        final byte[] nullMarker, delim, end;
        final char escape;
        final String escaped, refused;

        Writer(Map<String, Object> rules) {
            nullMarker = String.valueOf(rules.get("null_marker")).getBytes(StandardCharsets.US_ASCII);
            delim = String.valueOf(rules.get("delimiter")).getBytes(StandardCharsets.US_ASCII);
            end = String.valueOf(rules.get("record_end")).getBytes(StandardCharsets.US_ASCII);
            escape = String.valueOf(rules.get("escape")).charAt(0);
            StringBuilder e = new StringBuilder(), r = new StringBuilder();
            for (Object c : (List<?>) rules.get("escaped_characters")) e.append(c);
            for (Object c : (List<?>) rules.get("refused_characters")) r.append(c);
            escaped = e.toString();
            refused = r.toString();
        }

        private static Charset charset(String encoding) {
            switch (encoding) {
                case "latin9": return Charset.forName("ISO-8859-15");
                case "utf-8": return StandardCharsets.UTF_8;
                case "ascii": return StandardCharsets.US_ASCII;
                // RULE KEYS: bindRules refuses an unknown encoding first; it is never read as ASCII.
                default: throw new IllegalStateException("unknown column encoding '" + encoding + "'");
            }
        }

        /** The bytes of one field. value is null, a String or a byte[]. */
        byte[] field(Col col, Object value) throws BadValue {
            if (value == null) return nullMarker;
            if ("binary".equals(col.encoding)) {
                if (!(value instanceof byte[])) throw new BadValue("the column type " + col.sqlType + " takes bytes, not text");
                byte[] b = (byte[]) value;
                ByteArrayOutputStream o = new ByteArrayOutputStream(b.length + 8);
                for (byte x : b) {
                    char c = (char) (x & 0xFF);
                    if (refused.indexOf(c) >= 0) throw new BadValue(String.format(Locale.ROOT, "the byte 0x%02x cannot load (the server refuses it)", x & 0xFF));
                    if (escaped.indexOf(c) >= 0) o.write(escape);
                    o.write(x);
                }
                return o.toByteArray();
            }
            if (value instanceof byte[]) throw new BadValue("bytes cannot load into the column type " + col.sqlType);
            String s = (String) value;
            for (int i = 0; i < s.length(); i++)
                if (refused.indexOf(s.charAt(i)) >= 0)
                    throw new BadValue(String.format(Locale.ROOT, "the character U+%04X cannot load (the server refuses it)", (int) s.charAt(i)));
            for (int i = 0; i < col.refusals.size(); i++)
                if (col.refusals.get(i).matcher(s).matches())
                    // EXCEPTION PRIVACY (review of #1117, N5): the rule's reason, never the value.
                    throw new BadValue("the value cannot load into " + col.sqlType + ": " + col.refusalReasons.get(i));
            StringBuilder t = new StringBuilder(s.length() + 8);
            for (int i = 0; i < s.length(); i++) {
                char c = s.charAt(i);
                if (escaped.indexOf(c) >= 0) t.append(escape);
                t.append(c);
            }
            CharsetEncoder enc = charset(col.encoding).newEncoder()
                .onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT);
            try {
                ByteBuffer bb = enc.encode(CharBuffer.wrap(t));
                byte[] out = new byte[bb.remaining()];
                bb.get(out);
                return out;
            } catch (CharacterCodingException e) {
                // Never replace a character. EXCEPTION PRIVACY: the message gives
                // the code point and its place, not the character of the value.
                int[] bad = firstUnencodable(s, col.encoding);
                throw new BadValue(col.encoding.toUpperCase(Locale.ROOT) + " cannot hold the character "
                    + (bad == null ? "of the value" : String.format(Locale.ROOT, "U+%04X at character %d of the value", bad[0], bad[1])));
            }
        }

        /** {code point, 1-based character number} of the first character that the encoding cannot hold, or null. */
        private static int[] firstUnencodable(CharSequence t, String encoding) {
            CharsetEncoder enc = charset(encoding).newEncoder();
            int k = 0;
            for (int i = 0; i < t.length(); ) {
                int cp = Character.codePointAt(t, i);
                k++;
                String one = new String(Character.toChars(cp));
                if (!enc.canEncode(one)) return new int[]{cp, k};
                i += Character.charCount(cp);
            }
            return null;
        }
    }

    // ---------------------------------------------------------------- CSV reader

    /** One CSV record: its first line and its fields (null for an unquoted empty field). */
    static final class Record {
        final long line;
        final List<String> fields;
        Record(long line, List<String> fields) { this.line = line; this.fields = fields; }
    }

    /**
     * The CSV reader of loadCsv (csv_rules). A field that starts with the
     * quote is quoted: a doubled quote inside is one quote, and it may hold
     * the delimiter and record ends. After the closing quote only the
     * delimiter or a record end may follow. A quote inside an unquoted field
     * is data. A line with no characters is skipped. CR LF, LF and CR end a
     * record. The file is UTF-8 (a BOM is removed); another byte is an error.
     */
    static final class CsvReader implements Closeable {
        private static final int START = 0, UNQUOTED = 1, QUOTED = 2, AFTER_QUOTE = 3;
        private final java.io.Reader in;
        private final char delimiter;
        private final Character quote;
        private final boolean stripBom, skipEmpty;
        private long lineNo = 1;
        private int pushed = -2;
        private boolean first = true;

        CsvReader(Path path, char delimiter, Character quote, Map<String, Object> rules) throws SQLException {
            this.delimiter = delimiter;
            this.quote = quote;
            this.stripBom = Boolean.TRUE.equals(rules.get("strip_bom"));
            this.skipEmpty = Boolean.TRUE.equals(rules.get("skip_empty_lines"));
            CharsetDecoder dec = Charset.forName(String.valueOf(rules.get("encoding"))).newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT);
            try {
                this.in = new BufferedReader(new InputStreamReader(Files.newInputStream(path), dec), 1 << 16);
            } catch (IOException | RuntimeException e) {
                throw new SQLException("loadCsv: cannot open '" + path + "': " + e, FILE, e);
            }
        }

        private int read() throws SQLException {
            if (pushed != -2) { int c = pushed; pushed = -2; return c; }
            try {
                return in.read();
            } catch (CharacterCodingException e) {
                throw new SQLDataException("loadCsv: line " + lineNo + " of the file is not UTF-8: " + e, "22021", e);
            } catch (IOException e) {
                throw new SQLException("loadCsv: cannot read the file at line " + lineNo + ": " + e, FILE, e);
            }
        }

        /** After a CR: consume a LF that follows. The line count moves on by one. */
        private void lineEnd(int c) throws SQLException {
            if (c == '\r') {
                int n = read();
                if (n != '\n') pushed = n;
            }
            lineNo++;
        }

        /** The next record, or null at the end of the file. */
        Record next() throws SQLException {
            List<String> fields = new ArrayList<>();
            StringBuilder buf = new StringBuilder();
            int state = START;
            boolean wasQuoted = false;
            long recLine = lineNo;
            boolean atRecordStart = true;
            while (true) {
                int c = read();
                if (first) {
                    first = false;
                    if (stripBom && c == '﻿') c = read();
                }
                if (c < 0) break;
                if (atRecordStart) {
                    recLine = lineNo;
                    if (skipEmpty && (c == '\r' || c == '\n')) { lineEnd(c); continue; }
                    atRecordStart = false;
                }
                if (state == QUOTED) {
                    if (quote != null && c == quote) state = AFTER_QUOTE;
                    else {
                        buf.append((char) c);
                        if (c == '\n') lineNo++;
                        else if (c == '\r') {
                            int n = read();
                            if (n == '\n') buf.append('\n');
                            else pushed = n;
                            lineNo++;
                        }
                    }
                    continue;
                }
                if (state == AFTER_QUOTE && quote != null && c == quote) { buf.append((char) c); state = QUOTED; continue; }
                if (c == delimiter || c == '\r' || c == '\n') {
                    fields.add(buf.length() > 0 || wasQuoted ? buf.toString() : null);
                    buf.setLength(0);
                    wasQuoted = false;
                    state = START;
                    if (c != delimiter) {
                        lineEnd(c);
                        return new Record(recLine, fields);
                    }
                    continue;
                }
                if (state == AFTER_QUOTE)
                    // EXCEPTION PRIVACY: the code point, not the character of the field.
                    throw new SQLException("loadCsv: line " + lineNo + String.format(Locale.ROOT, ": the character U+%04X", c)
                        + " follows a closing quote", ARG);
                if (state == START && quote != null && c == quote) { state = QUOTED; wasQuoted = true; continue; }
                state = UNQUOTED;
                buf.append((char) c);
            }
            if (state == QUOTED)
                throw new SQLException("loadCsv: the quoted field that starts on line " + recLine + " has no closing quote", ARG);
            if (buf.length() > 0 || !fields.isEmpty() || wasQuoted) {
                fields.add(buf.length() > 0 || wasQuoted ? buf.toString() : null);
                return new Record(recLine, fields);
            }
            return null;
        }

        @Override public void close() {
            try { in.close(); } catch (IOException e) { SmartWireConnection.LOG.warning("loadCsv: close of the file failed: " + e); }
        }
    }

    // ---------------------------------------------------------------- the load

    interface Pass1 { long run(List<Col> cols) throws SQLException; }
    interface Pass2 { long run(List<Col> cols, Writer w, OutputStream out) throws SQLException, IOException; }

    private static void checkCommon(String table, SmartWireLoad.Options o) throws SQLException {
        checkName("table", table);
        if (o == null) throw new SQLException("the load options are null", "HY009");
        if (o.schema != null) checkName("schema", o.schema);
        if (o.create == null) throw new SQLException("create must be IF_MISSING or NEVER (got null)", ARG);
        if (o.maxErrors < 0) throw new SQLException("maxErrors must be 0 or more (got " + o.maxErrors + ")", ARG);
        if (o.queryTimeout < -1) throw new SQLException("queryTimeout must be 0 or more seconds (got " + o.queryTimeout + ")", ARG);
    }

    /** {schema, columns [name, FORMAT_TYPE] or null when the table does not exist}. */
    private static Object[] resolveTable(SmartWireConnection conn, Map<String, Object> doc, int[] version, String table, String schema)
            throws SQLException {
        if (schema == null) {
            String sql = statement(doc, "current_schema", version, Map.of());
            WireConnection.Result r;
            try { r = conn.metaQuery(sql); }
            catch (IOException e) { throw SqlStates.exception("load: " + sql + " failed: " + e.getMessage(), e.getMessage(), e); }
            String s = r == null || r.rows.isEmpty() || r.rows.get(0).length < 1 ? null : r.rows.get(0)[0];
            if (s == null || s.isEmpty()) throw new SQLException("load: the server gave no current schema", STATE);
            schema = s;
        }
        List<Map<String, String>> rows = conn.relationColumns(schema, table);
        if (rows.isEmpty()) return new Object[]{schema, null};
        String kind = rows.get(0).get("relation_type");
        if (!((List<?>) doc.get("target_relation_types")).contains(kind))
            throw new SQLException("load: " + schema + "." + table + " is a " + kind + ", not a table", "42809");
        List<String[]> cols = new ArrayList<>();
        for (Map<String, String> r : rows) cols.add(new String[]{r.get("attname"), String.valueOf(r.get("format_type")).toUpperCase(Locale.ROOT)});
        return new Object[]{schema, cols};
    }

    /** The Col list in load order. names is null when only the table or the options can give them. */
    private static List<Col> plan(String label, List<String> names, List<String[]> given, List<String[]> existing,
                                  String schema, String table) throws SQLException {
        Map<String, String> givenTypes = new HashMap<>();
        if (given != null) {
            names = new ArrayList<>();
            for (String[] g : given) { names.add(g[0]); givenTypes.put(g[0], g[1]); }
        }
        // Two names that are one column never reach the server (review of
        // #1110, N3): the CSV header a,a into an existing table gave INSERT ("A","A").
        Set<String> seen = new HashSet<>();
        if (names != null)
            for (String n : names) {
                checkName("a column name", n);
                if (!seen.add(n)) throw new SQLException(label + ": the column '" + n + "' is given twice", NAME);
            }
        if (existing != null) {
            Map<String, String> byName = new LinkedHashMap<>();
            for (String[] e : existing) byName.put(e[0], e[1]);
            if (names == null) names = new ArrayList<>(byName.keySet());
            List<Col> cols = new ArrayList<>();
            for (String n : names) {
                if (!byName.containsKey(n))
                    throw new SQLException(label + ": " + schema + "." + table + " has no column '" + n + "' (a plain name folds to the"
                        + " case of the server; the columns are " + String.join(", ", byName.keySet()) + ")", "42703");
                cols.add(new Col(n, byName.get(n)));   // the type of the table decides, also when the options give one
            }
            return cols;
        }
        if (names == null)
            throw new SQLException(label + ": " + schema + "." + table + " does not exist, and the rows give no column names:"
                + " give the columns in the options", ARG);
        List<Col> cols = new ArrayList<>();
        for (String n : names) cols.add(new Col(n, givenTypes.get(n)));
        return cols;
    }

    /** The end of an error message: where the rows of a failed load are (review of #1110, N4). */
    private static String kept(boolean ownTx) {
        return ownTx ? "; the load is rolled back" : "; the INSERT ran in your open transaction: call rollback()";
    }

    static String describe(List<SmartWireLoad.BadRow> bad) {
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < Math.min(10, bad.size()); i++) s.append(i == 0 ? "" : "; ").append(bad.get(i));
        if (bad.size() > 10) s.append("; and ").append(bad.size() - 10).append(" more");
        return s.toString();
    }

    /**
     * The bad rows for a WARNING or INFO log line and for an exception
     * message: the row, the CSV line, the column and the error class, never
     * the reason text (it can quote the field). LOG and EXCEPTION PRIVACY.
     */
    static String describeForLog(List<SmartWireLoad.BadRow> bad) {
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < Math.min(10, bad.size()); i++) {
            SmartWireLoad.BadRow b = bad.get(i);
            s.append(i == 0 ? "" : "; ").append("row ").append(b.getRow());
            if (b.getLine() > 0) s.append(" line ").append(b.getLine());
            s.append(" (column ").append(b.getColumn()).append(", ").append(b.getType()).append("): ").append(errorClass(b.getReason()));
        }
        if (bad.size() > 10) s.append("; and ").append(bad.size() - 10).append(" more");
        return s.toString();
    }

    /**
     * The error class of a server reason: the words before the first comma,
     * quote, colon or bracket ("text field too long for column, "abc"[d]"
     * gives "text field too long for column"). NPS puts the field after
     * these marks. Only letters, digits, blanks, '_' and '-' stay.
     */
    static String errorClass(String reason) {
        if (reason == null) return "no reason";
        int end = reason.length();
        for (char c : new char[]{',', '"', '\'', ':', '['}) {
            int i = reason.indexOf(c);
            if (i >= 0 && i < end) end = i;
        }
        String k = reason.substring(0, end).replaceAll("[^A-Za-z0-9 _-]", "").trim();
        if (k.length() > 60) k = k.substring(0, 60);
        return k.isEmpty() ? "no reason class" : k;
    }

    /**
     * SPARSE CSV LINE MAP (review of #1117, S2): the file line of each CSV
     * record. A long[] per record took 8 bytes a row (1.6 GB at 200M rows)
     * and an int index overflowed at 2^31 rows. This map keeps an entry only
     * where a record does not start on the line of the last entry plus the
     * record distance: after a skipped empty line or a quoted line break.
     */
    static final class LineMap {
        private long[] recs = new long[8], lines = new long[8];
        private int n;
        private long count;

        void clear() { n = 0; count = 0; }

        /** Record count+1 starts on line. */
        void add(long line) {
            count++;
            if (n > 0 && lines[n - 1] + (count - recs[n - 1]) == line) return;
            if (n == recs.length) {
                recs = java.util.Arrays.copyOf(recs, n * 2);
                lines = java.util.Arrays.copyOf(lines, n * 2);
            }
            recs[n] = count;
            lines[n] = line;
            n++;
        }

        /** The line of the 1-based record, or 0 when it is unknown. */
        long lineOf(long record) {
            if (record < 1 || record > count || n == 0) return 0;
            int lo = 0, hi = n - 1;
            while (lo < hi) {
                int mid = (lo + hi + 1) >>> 1;
                if (recs[mid] <= record) lo = mid; else hi = mid - 1;
            }
            return lines[lo] + (record - recs[lo]);
        }

        /** The number of kept entries (tests). */
        int entries() { return n; }
    }

    /** The bad rows that the server logged in the .nzlog files of the work directory. */
    static List<SmartWireLoad.BadRow> badRows(Path work, List<Col> cols, LineMap lineOf) {
        List<SmartWireLoad.BadRow> bad = new ArrayList<>();
        List<Path> logs = new ArrayList<>();
        try (java.util.stream.Stream<Path> s = Files.list(work)) {
            s.forEach(logs::add);
        } catch (IOException e) {
            SmartWireConnection.LOG.warning("load: cannot list the work directory " + work + " for the bad rows: " + e);
            return bad;
        }
        logs.sort(Comparator.comparing(p -> p.getFileName().toString()));
        for (Path p : logs) {
            String n = p.getFileName().toString();
            if (!n.endsWith(".nzlog") && !n.contains(".nzlog.")) continue;
            String text;
            try { text = new String(Files.readAllBytes(p), StandardCharsets.UTF_8); }
            catch (IOException e) { SmartWireConnection.LOG.warning("load: cannot read the server log " + p + ": " + e); continue; }
            for (String line : text.split("\r?\n")) {
                Matcher m = BAD_LINE.matcher(line);
                if (!m.matches()) continue;
                long row;
                int colNo;
                try { row = Long.parseLong(m.group(1)); colNo = Integer.parseInt(m.group(2)); }
                catch (NumberFormatException e) { continue; }
                String col = colNo > 0 && colNo <= cols.size() ? cols.get(colNo - 1).name : Integer.toString(colNo);
                long line2 = lineOf == null ? 0 : lineOf.lineOf(row);
                bad.add(new SmartWireLoad.BadRow(row, line2, col, m.group(3).trim(), m.group(4).trim()));
            }
        }
        return bad;
    }

    /** A table that the load created in the caller's transaction must not stay after a failed load. */
    private static void dropCreated(SmartWireConnection conn, String sql, String qualified, String label) {
        if (conn.isClosed()) return;   // the server rolls back the transaction of a closed session
        if (conn.txFailedNow()) {
            SmartWireConnection.LOG.warning(label + ": the load failed and the transaction is aborted; rollback() removes the"
                + " table " + qualified + " that the load created (it cannot commit)");
            return;
        }
        if (!conn.inTransaction()) return;
        try (Statement st = conn.createStatement()) {
            st.setEscapeProcessing(false);
            st.execute(sql);
        } catch (SQLException e) {
            SmartWireConnection.LOG.warning(label + ": DROP TABLE " + qualified + " after the failed load failed: " + e.getMessage()
                + "; rollback() removes it");
        }
    }

    private static List<Map<String, Object>> firstPerOption(Map<String, Object> doc, int[] version) throws SQLException {
        Set<Object> seen = new HashSet<>();
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map<String, Object> r : active(list(doc, "using_options"), version))
            if (seen.add(r.get("option"))) out.add(r);
        return out;
    }

    /** Tests: runs with the work directory after the file is written and before the INSERT. */
    static volatile java.util.function.Consumer<Path> afterFileForTests;
    /** Tests: runs with each work directory right after its creation. */
    static volatile java.util.function.Consumer<Path> workCreatedForTests;

    /**
     * The common load. pass1 collects the statistics of every value and gives
     * the number of rows; pass2 writes the records and gives the count.
     */
    static SmartWireLoad.Result load(SmartWireConnection conn, String label, String table, SmartWireLoad.Options o,
                                     List<String[]> given, List<String> names, Pass1 pass1, Pass2 pass2,
                                     String conflictKind, LineMap lineOf) throws SQLException {
        Map<String, Object> doc = document();
        int[] version = conn.loadVersion();
        // Owner rule (review of #1110): names follow the SQL identifier rules.
        // Every name is resolved before any statement of the load.
        table = resolveName("table", table, conn);
        String schema = o.schema == null ? null : resolveName("schema", o.schema, conn);
        Map<String, String> givenBy = new HashMap<>();
        if (given != null) {
            List<String[]> g2 = new ArrayList<>();
            for (String[] g : given) g2.add(new String[]{column(label, g[0], conn, givenBy), g[1]});
            given = g2;
        } else if (names != null) {
            List<String> n2 = new ArrayList<>();
            for (String n : names) n2.add(column(label, n, conn, givenBy));
            names = n2;
        }
        Object[] res = resolveTable(conn, doc, version, table, schema);
        schema = (String) res[0];
        @SuppressWarnings("unchecked") List<String[]> existing = (List<String[]>) res[1];
        if (existing == null && o.create == SmartWireLoad.Create.NEVER)
            throw new SQLException(label + ": the table " + schema + "." + table + " does not exist and create is NEVER", "42704");
        List<Col> cols = plan(label, names, given, existing, schema, table);
        for (Col c : cols) c.key = givenBy.getOrDefault(c.name, c.name);
        String qualified = ident(schema) + "." + ident(table);
        String createSql = null;
        if (existing == null) {
            boolean untyped = false;
            for (Col c : cols) untyped |= c.sqlType == null;
            if (untyped) {
                // Every value of the file or of the rows, never a sample.
                long seen = pass1.run(cols);
                for (Col c : cols)
                    if (c.sqlType == null && seen == 0)
                        // Review of #1110 (N5): with no row no rule can choose the type.
                        throw new SQLException(label + ": the load has no row, so column " + c.name + " has no value to take its"
                            + " type from; give its type in the options, for example column(\"" + c.name + "\", \"INTEGER\")", ARG);
                for (Col c : cols)
                    if (c.sqlType == null) c.sqlType = typeFor(doc, version, c, mergeKind(doc, version, c, conflictKind, label), label);
            }
            StringBuilder defs = new StringBuilder();
            for (Col c : cols) defs.append(defs.length() == 0 ? "" : ", ").append(ident(c.name)).append(' ').append(c.sqlType);
            createSql = statement(doc, "create_table", version, Map.of("table", qualified, "columns", defs.toString()));
        }
        for (Col c : cols) c.bindRules(doc, version);
        Writer writer = new Writer(map(doc, "escape_rules"));

        Path work;
        try {
            // A private directory (0700), inside localDataDir when it is set, so
            // that the containment checks of the driver pass unchanged.
            String root = conn.localDataDir();
            Path parent = root == null ? null : Path.of(root).toRealPath();
            FileAttribute<?>[] attrs = posix() ? new FileAttribute<?>[]{PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rwx------"))}
                : new FileAttribute<?>[0];
            work = (parent == null ? Files.createTempDirectory("smartwire-load-", attrs)
                : Files.createTempDirectory(parent, "smartwire-load-", attrs)).toRealPath();
        } catch (IOException | RuntimeException e) {
            throw new SQLException(label + ": cannot create the temporary directory: " + e, FILE, e);
        }
        java.util.function.Consumer<Path> made = workCreatedForTests;
        if (made != null) made.accept(work);
        try {
            Path data = work.resolve("rows.txt");   // the platform path join
            long sent;
            Set<OpenOption> opts = new HashSet<>(List.of(StandardOpenOption.WRITE, StandardOpenOption.CREATE_NEW, LinkOption.NOFOLLOW_LINKS));
            FileAttribute<?>[] fa = posix() ? new FileAttribute<?>[]{PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------"))}
                : new FileAttribute<?>[0];
            try (OutputStream out = new BufferedOutputStream(Channels.newOutputStream(Files.newByteChannel(data, opts, fa)), 1 << 16)) {
                sent = pass2.run(cols, writer, out);
            } catch (IOException e) {
                throw new SQLException(label + ": cannot write the data file: " + e, FILE, e);
            }
            java.util.function.Consumer<Path> hook = afterFileForTests;
            if (hook != null) hook.accept(work);
            return execute(conn, doc, version, label, qualified, cols, createSql, data, work, sent, o.maxErrors, lineOf, o);
        } finally {
            removeTree(work, label);
        }
    }

    private static boolean posix() {
        return java.nio.file.FileSystems.getDefault().supportedFileAttributeViews().contains("posix");
    }

    /** Delete the work directory and its files in every case; a failure is a WARNING. */
    static void removeTree(Path work, String label) {
        if (!Files.exists(work, LinkOption.NOFOLLOW_LINKS)) return;   // already gone: nothing to remove
        List<Path> all = new ArrayList<>();
        try (java.util.stream.Stream<Path> s = Files.walk(work)) {
            s.forEach(all::add);
        } catch (IOException e) {
            SmartWireConnection.LOG.warning(label + ": cannot remove the temporary directory " + work + ": " + e);
            return;
        }
        all.sort(Comparator.reverseOrder());
        for (Path p : all) {
            try { Files.deleteIfExists(p); }
            catch (IOException e) { SmartWireConnection.LOG.warning(label + ": cannot remove the temporary file " + p + ": " + e); }
        }
    }

    private static String column(String label, String n, SmartWireConnection conn, Map<String, String> givenBy) throws SQLException {
        String r = resolveName("a column name", n, conn);
        String before = givenBy.get(r);
        if (before != null && !before.equals(n))
            throw new SQLException(label + ": the column names '" + before + "' and '" + n + "' are the same name " + ident(r), NAME);
        givenBy.put(r, n);
        return r;
    }

    private static SmartWireLoad.Result execute(SmartWireConnection conn, Map<String, Object> doc, int[] version, String label,
                                                String qualified, List<Col> cols, String createSql, Path data, Path work,
                                                long sent, int maxErrors, LineMap lineOf, SmartWireLoad.Options o) throws SQLException {
        StringBuilder target = new StringBuilder(), ext = new StringBuilder(), options = new StringBuilder();
        for (Col c : cols) {
            target.append(target.length() == 0 ? "" : ", ").append(ident(c.name));
            ext.append(ext.length() == 0 ? "" : ", ").append(ident(c.name)).append(' ').append(c.sqlType);
        }
        Map<String, String> fill = Map.of("maxerrors", Long.toString((long) maxErrors + 1L), "logdir", literal(sqlPath(work.toString())));
        for (Map<String, Object> r : firstPerOption(doc, version)) {
            Matcher m = PLACEHOLDER.matcher(String.valueOf(r.get("value")));
            StringBuilder v = new StringBuilder();
            while (m.find()) {
                String x = fill.get(m.group(1));
                if (x == null) throw new SQLException("using_options: unknown placeholder {" + m.group(1) + "}", RULES);
                m.appendReplacement(v, Matcher.quoteReplacement(x));
            }
            m.appendTail(v);
            options.append(options.length() == 0 ? "" : " ").append(r.get("option")).append(' ').append(v);
        }
        String insertSql = statement(doc, "insert", version, Map.of("table", qualified, "target_columns", target.toString(),
            "file", literal(sqlPath(data.toString())), "external_columns", ext.toString(), "options", options.toString()));
        // Under auto-commit the load owns one transaction for CREATE TABLE and
        // the INSERT, so a failure leaves neither a table nor rows. With
        // auto-commit off it runs in the caller's transaction and never commits.
        boolean ownTx = conn.getAutoCommit();
        boolean[] created = {false};
        long[] inserted = {0};
        boolean[] ran = {false};
        List<SmartWireLoad.BadRow> bad = new ArrayList<>();
        SmartWireSession.Work<Void> work1 = c -> {
            try (Statement st = conn.createStatement()) {
                st.setEscapeProcessing(false);   // a name with '{' is a name, not a JDBC escape
                // Cancel cleanup rule: the statement reads the server's answer
                // to 'Z' after a timeout cancel, and the work directory is
                // removed only after this block returns, so a log frame that
                // the server sends after the cancel still finds the directory.
                if (o.queryTimeout >= 0) st.setQueryTimeout(o.queryTimeout);
                if (createSql != null) {
                    st.execute(createSql);
                    created[0] = true;
                }
                if (sent == 0) return null;   // a 0-row load sends no INSERT
                WireConnection.FileLoad guard;
                try { guard = new WireConnection.FileLoad(data); }
                catch (IOException e) { throw new SQLException(label + ": cannot read back the data file: " + e, FILE, e); }
                conn.wire().setFileLoad(guard);
                // FINE: the SQL (names, paths and options, no row data) and the
                // name that the server asked for, for the diagnosis of a load.
                if (SmartWireConnection.LOG.isLoggable(java.util.logging.Level.FINE))
                    SmartWireConnection.LOG.fine(label + ": " + insertSql);
                try {
                    st.execute(insertSql);
                } catch (SQLException e) {
                    bad.addAll(badRows(work, cols, lineOf));
                    // The bad-rows error only when the server logged more bad
                    // rows than max_errors allows; any other server error (a
                    // cancel, a lost link) keeps its own SQLSTATE, with the bad
                    // rows attached as the next exception.
                    // EXCEPTION PRIVACY (review of #1117, N5): the message names the
                    // row, the line, the column and the error class. The server
                    // reason quotes the field; it stays in getBadRows().
                    if (bad.size() > maxErrors)
                        throw new SmartWireLoad.BadRowsException(label + ": the server refused " + bad.size() + " of " + sent
                            + " rows, and maxErrors is " + maxErrors + ", so nothing is loaded: " + describeForLog(bad), bad, sent, e);
                    if (!bad.isEmpty())
                        e.setNextException(new SmartWireLoad.BadRowsException(label + ": the server logged these bad rows: "
                            + describeForLog(bad), bad, sent, null));
                    throw e;
                } finally {
                    conn.wire().setFileLoad(null);
                    if (SmartWireConnection.LOG.isLoggable(java.util.logging.Level.FINE))
                        SmartWireConnection.LOG.fine(label + ": the server asked for the load file " + guard.asked());
                }
                ran[0] = true;   // the server answered the INSERT: any failure below is the driver's own
                if (!guard.served())
                    // A count from a file that the driver did not send is no proof of a load.
                    throw new SQLException(label + ": the server did not read the client file of the load" + kept(ownTx), STATE);
                String tag = st.unwrap(SmartWireStatus.class).getStatusMessage();
                Matcher m = TAG.matcher(tag == null ? "" : tag);
                if (!m.matches())
                    throw new SQLException(label + ": the INSERT gave the command tag '" + tag + "', not 'INSERT 0 <rows>'" + kept(ownTx), STATE);
                inserted[0] = Long.parseLong(m.group(1));
                if (inserted[0] > sent)
                    throw new SQLException(label + ": the server inserted " + inserted[0] + " rows, but " + sent + " were sent" + kept(ownTx), STATE);
                bad.addAll(badRows(work, cols, lineOf));
                if (sent - inserted[0] > maxErrors)
                    // MAXERRORS should have failed the statement; a load never drops a row in silence.
                    throw new SmartWireLoad.BadRowsException(label + ": the server inserted " + inserted[0] + " of " + sent
                        + " rows, and maxErrors is " + maxErrors + ": " + (bad.isEmpty() ? "no bad row is logged" : describeForLog(bad))
                        + kept(ownTx), bad, sent, null);
                return null;
            }
        };
        try {
            if (ownTx) conn.runTransaction(conn, work1);
            else work1.run(conn);
        } catch (SQLException | RuntimeException e) {
            // 7.5 rule 18: the server's INSERT ran and the driver failed the load (file
            // never read, count above the rows sent, MAXERRORS ignored). Only ROLLBACK
            // may follow: a COMMIT would keep rows of a load that the caller saw fail.
            if (created[0] && !ownTx)
                dropCreated(conn, statement(doc, "drop_table", version, Map.of("table", qualified)), qualified, label);
            if (ran[0] && !ownTx) conn.markTransactionFailed();
            throw e;
        }
        SmartWireLoad.Result result = new SmartWireLoad.Result(qualified, sent, inserted[0], created[0], bad);
        SmartWireConnection.LOG.info(label + ": " + qualified + ": " + sent + " rows sent, " + inserted[0] + " inserted, "
            + result.getRejected() + " rejected");
        if (result.getRejected() > 0) {
            // Log privacy: the server reason can quote the field, and that is
            // row data. WARNING gets the counts and, for each bad row, the row,
            // the column and the error class only; the full reason goes to
            // FINE. The result keeps the full reason for the caller.
            SmartWireConnection.LOG.warning(label + ": " + qualified + ": " + result.getRejected() + " rows rejected (maxErrors "
                + maxErrors + "): " + (bad.isEmpty() ? "no bad row is logged" : describeForLog(bad)));
            if (!bad.isEmpty() && SmartWireConnection.LOG.isLoggable(java.util.logging.Level.FINE))
                SmartWireConnection.LOG.fine(label + ": " + qualified + ": the reasons of the server: " + describe(bad));
        }
        return result;
    }

    private static SQLException rowError(String label, String where, Col col, String why) {
        return new SQLDataException(label + ": " + where + ", column " + col.name + ": " + why, ROW);
    }

    // ---------------------------------------------------------------- loadRows

    static SmartWireLoad.Result loadRows(SmartWireConnection conn, String table, List<?> rows, SmartWireLoad.Options o) throws SQLException {
        String label = "loadRows";
        checkCommon(table, o);
        List<String[]> given = parseColumns(o);
        if (rows == null) throw new SQLException("loadRows: rows must be a list of rows (got null)", "HY009");
        boolean mapping = !rows.isEmpty() && rows.get(0) instanceof Map;
        List<String> names = null;
        if (mapping && given == null) {
            names = new ArrayList<>();
            for (Object k : ((Map<?, ?>) rows.get(0)).keySet()) {
                if (!(k instanceof String)) throw new SQLException("loadRows: row 1 has the key " + k + ", not a column name", ARG);
                names.add((String) k);
            }
        }
        final boolean isMap = mapping;

        class Rows {
            Object[] values(int k, Object row, List<Col> cols) throws SQLException {
                if (isMap) {
                    if (!(row instanceof Map)) throw new SQLException("loadRows: row " + k + " is not a map like row 1", ARG);
                    Map<?, ?> m = (Map<?, ?>) row;
                    Set<Object> keys = new HashSet<>();
                    for (Col c : cols) keys.add(c.key);
                    if (!new HashSet<>(m.keySet()).equals(keys))
                        // An extra key would be a value that the load drops.
                        throw new SQLException("loadRows: row " + k + " has the keys " + new TreeSet<>(
                            m.keySet().stream().map(String::valueOf).collect(java.util.stream.Collectors.toSet()))
                            + ", and the loaded columns are " + keys, ARG);
                    Object[] v = new Object[cols.size()];
                    for (int i = 0; i < v.length; i++) v[i] = m.get(cols.get(i).key);
                    return v;
                }
                Object[] v;
                if (row instanceof Object[]) v = (Object[]) row;
                else if (row instanceof List) v = ((List<?>) row).toArray();
                else throw new SQLException("loadRows: row " + k + " is not an Object[] or a List", ARG);
                if (v.length != cols.size())
                    throw new SQLException("loadRows: row " + k + " has " + v.length + " values, and " + cols.size() + " columns are loaded", ARG);
                return v;
            }

            String kind(int k, Col col, Object value) throws SQLException {
                try { return kindOf(value); }
                catch (SQLException e) { throw rowError(label, "row " + k, col, e.getMessage()); }
            }
        }
        Rows r = new Rows();
        Pass1 pass1 = cols -> {
            int k = 0;
            for (Object row : rows) {
                k++;
                Object[] v = r.values(k, row, cols);
                for (int i = 0; i < v.length; i++) {
                    String kind = r.kind(k, cols.get(i), v[i]);
                    if (kind != null) cols.get(i).observe(kind, v[i], null);
                }
            }
            return k;
        };
        Pass2 pass2 = (cols, w, out) -> {
            int k = 0;
            for (Object row : rows) {
                k++;
                Object[] v = r.values(k, row, cols);
                for (int i = 0; i < v.length; i++) {
                    Col col = cols.get(i);
                    String kind = r.kind(k, col, v[i]);
                    byte[] f;
                    try { f = w.field(col, kind == null ? null : valueText(v[i], kind, col.floatForm)); }
                    catch (BadValue e) { throw rowError(label, "row " + k, col, e.getMessage()); }
                    if (i > 0) out.write(w.delim);
                    out.write(f);
                }
                out.write(w.end);
            }
            return k;
        };
        return load(conn, label, table, o, given, names, pass1, pass2, null, null);
    }

    // ---------------------------------------------------------------- loadCsv

    static SmartWireLoad.Result loadCsv(SmartWireConnection conn, String table, Path path, SmartWireLoad.CsvOptions o) throws SQLException {
        String label = "loadCsv";
        checkCommon(table, o);
        if (path == null) throw new SQLException("loadCsv: the path is null", "HY009");
        List<String[]> given = parseColumns(o);
        char d = o.delimiter;
        if (d == '\r' || d == '\n') throw new SQLException("loadCsv: the delimiter must not be CR or LF", ARG);
        if (o.quote != null && (o.quote == '\r' || o.quote == '\n')) throw new SQLException("loadCsv: the quote must not be CR or LF", ARG);
        if (o.quote != null && o.quote == d) throw new SQLException("loadCsv: the quote and the delimiter must differ", ARG);
        Map<String, Object> doc = document();
        Map<String, Object> rules = map(doc, "csv_rules");
        List<String> names = null;
        if (o.header) {
            try (CsvReader rd = new CsvReader(path, d, o.quote, rules)) {
                Record first = rd.next();
                if (first == null) throw new SQLException("loadCsv: '" + path + "' has no header line", ARG);
                if (given == null) {
                    names = new ArrayList<>();
                    for (String n : first.fields) {
                        if (n == null || n.isEmpty())
                            throw new SQLException("loadCsv: the header on line " + first.line + " has an empty name", NAME);
                        names.add(n);
                    }
                }
            }
        }
        LineMap lineOf = new LineMap();
        TextRules[] textRules = {null};
        int[] version = conn.loadVersion();

        class Csv {
            CsvReader open() throws SQLException {
                CsvReader rd = new CsvReader(path, d, o.quote, rules);
                if (o.header && rd.next() == null) { rd.close(); throw new SQLException("loadCsv: '" + path + "' has no header line", ARG); }
                return rd;
            }
            List<String> checked(Record rec, List<Col> cols) throws SQLException {
                if (rec.fields.size() != cols.size())
                    throw new SQLException("loadCsv: line " + rec.line + " has " + rec.fields.size() + " fields, and " + cols.size()
                        + " columns are loaded", ARG);
                return rec.fields;
            }
        }
        Csv csv = new Csv();
        Pass1 pass1 = cols -> {
            if (textRules[0] == null) textRules[0] = new TextRules(doc, version);
            long n = 0;
            try (CsvReader rd = csv.open()) {
                for (Record rec = rd.next(); rec != null; rec = rd.next()) {
                    n++;
                    List<String> f = csv.checked(rec, cols);
                    for (int i = 0; i < f.size(); i++) {
                        String text = f.get(i);
                        if (text == null) continue;
                        String kind;
                        try { kind = textRules[0].kind(text); }
                        catch (SQLException e) {
                            throw new SQLException(label + ": line " + rec.line + ", column " + cols.get(i).name + ": " + e.getMessage(),
                                e.getSQLState(), e);
                        }
                        Object value = kind.equals("integer") ? new BigInteger(text) : kind.equals("decimal") ? new BigDecimal(text) : text;
                        cols.get(i).observe(kind, value, text);
                    }
                }
            }
            return n;
        };
        Pass2 pass2 = (cols, w, out) -> {
            long n = 0;
            lineOf.clear();
            try (CsvReader rd = csv.open()) {
                for (Record rec = rd.next(); rec != null; rec = rd.next()) {
                    List<String> f = csv.checked(rec, cols);
                    for (int i = 0; i < f.size(); i++) {
                        byte[] b;
                        try { b = w.field(cols.get(i), f.get(i)); }
                        catch (BadValue e) { throw rowError(label, "row " + (n + 1) + " (line " + rec.line + ")", cols.get(i), e.getMessage()); }
                        if (i > 0) out.write(w.delim);
                        out.write(b);
                    }
                    out.write(w.end);
                    lineOf.add(rec.line);
                    n++;
                }
            }
            return n;
        };
        return load(conn, label, table, o, given, names, pass1, pass2, String.valueOf(rules.get("conflict_kind")), lineOf);
    }
}
