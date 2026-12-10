// Differential runner for smartwire-jdbc (the shipped dist/smartwirejdbc.jar).
//
// usage: java -cp smartwirejdbc.jar RunJdbc.java TARGET_JSON CORPUS_JSON
//
// It converts each value that the driver returns to the canonical text form
// (README.md, "Canonical values"). It reads temporal columns with the JDBC
// 4.2 java.time getters, as a current application does. It never looks at the
// expected values and never repairs a driver value.
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.*;
import java.time.*;
import java.util.*;

public class RunJdbc {
    // ---- minimal JSON reader (objects, arrays, strings, numbers, true/false/null)
    static int pos; static String src;
    static Object parse(String s) { src = s; pos = 0; return val(); }
    static void ws() { while (pos < src.length() && Character.isWhitespace(src.charAt(pos))) pos++; }
    static Object val() {
        ws(); char c = src.charAt(pos);
        if (c == '{') { pos++; Map<String,Object> m = new LinkedHashMap<>(); ws();
            if (src.charAt(pos) == '}') { pos++; return m; }
            while (true) { ws(); String k = (String) val(); ws(); pos++; m.put(k, val()); ws();
                if (src.charAt(pos++) == '}') return m; } }
        if (c == '[') { pos++; List<Object> l = new ArrayList<>(); ws();
            if (src.charAt(pos) == ']') { pos++; return l; }
            while (true) { l.add(val()); ws(); if (src.charAt(pos++) == ']') return l; } }
        if (c == '"') { pos++; StringBuilder b = new StringBuilder();
            while (true) { char ch = src.charAt(pos++);
                if (ch == '"') return b.toString();
                if (ch == '\\') { char e = src.charAt(pos++);
                    switch (e) { case 'n': b.append('\n'); break; case 't': b.append('\t'); break;
                        case 'r': b.append('\r'); break; case 'b': b.append('\b'); break;
                        case 'f': b.append('\f'); break;
                        case 'u': b.append((char) Integer.parseInt(src.substring(pos, pos + 4), 16)); pos += 4; break;
                        default: b.append(e); } }
                else b.append(ch); } }
        if (src.startsWith("true", pos)) { pos += 4; return Boolean.TRUE; }
        if (src.startsWith("false", pos)) { pos += 5; return Boolean.FALSE; }
        if (src.startsWith("null", pos)) { pos += 4; return null; }
        int st = pos; while (pos < src.length() && "+-0123456789.eE".indexOf(src.charAt(pos)) >= 0) pos++;
        return src.substring(st, pos);
    }
    // ---- JSON writer
    static String q(String s) {
        if (s == null) return "null";
        StringBuilder b = new StringBuilder("\"");
        for (char c : s.toCharArray()) {
            if (c == '"' || c == '\\') b.append('\\').append(c);
            else if (c < 0x20) b.append(String.format(Locale.ROOT, "\\u%04x", (int) c));
            else b.append(c);
        }
        return b.append('"').toString();
    }

    static String pad2(int n) { return String.format(Locale.ROOT, "%02d", n); }
    static String date(LocalDate d) {
        int y = d.getYear();
        return y <= 0 ? String.format(Locale.ROOT, "%04d-%02d-%02d BC", 1 - y, d.getMonthValue(), d.getDayOfMonth())
                      : String.format(Locale.ROOT, "%04d-%02d-%02d", y, d.getMonthValue(), d.getDayOfMonth());
    }
    static String time(LocalTime t) {
        String s = pad2(t.getHour()) + ":" + pad2(t.getMinute()) + ":" + pad2(t.getSecond());
        return t.getNano() == 0 ? s : s + String.format(Locale.ROOT, ".%09d", t.getNano());
    }
    static String off(ZoneOffset z) {
        int sec = z.getTotalSeconds(); String sign = sec < 0 ? "-" : "+"; sec = Math.abs(sec);
        return sign + pad2(sec / 3600) + ":" + pad2(sec % 3600 / 60);
    }

    // String.format must use Locale.ROOT. The default locale can change the
    // digits (ar-SA, fa-IR give Arabic-Indic digits) and the output then
    // differs from the canonical text. Issue #693.
    static final Set<String> notes = new TreeSet<>();
    static <T> Object typed(ResultSet rs, int i, Class<T> cls) throws SQLException {
        try { return rs.getObject(i, cls); }
        catch (SQLFeatureNotSupportedException e) {
            // Record the missing JDBC 4.2 getter once, then read as JDBC 4.1 code does.
            notes.add("getObject(int, " + cls.getSimpleName() + ".class) not supported: " + e.getMessage());
            return rs.getObject(i);
        }
    }

    static String canon(ResultSet rs, int i, int sqlType) throws SQLException {
        Object v;
        switch (sqlType) {
            case Types.DATE: v = typed(rs, i, LocalDate.class); break;
            case Types.TIME: v = typed(rs, i, LocalTime.class); break;
            case Types.TIMESTAMP: v = typed(rs, i, LocalDateTime.class); break;
            case Types.TIME_WITH_TIMEZONE: v = typed(rs, i, OffsetTime.class); break;
            default: v = rs.getObject(i);
        }
        if (v == null) return null;
        if (v instanceof Boolean) return ((Boolean) v) ? "true" : "false";
        if (v instanceof Byte || v instanceof Short || v instanceof Integer || v instanceof Long
                || v instanceof java.math.BigInteger) return v.toString();
        if (v instanceof BigDecimal) return ((BigDecimal) v).toPlainString();
        if (v instanceof Float || v instanceof Double) return v.toString();
        if (v instanceof LocalDate) return date((LocalDate) v);
        if (v instanceof LocalTime) return time((LocalTime) v);
        if (v instanceof LocalDateTime) { LocalDateTime t = (LocalDateTime) v;
            return date(t.toLocalDate()).replace(" BC", "") + " " + time(t.toLocalTime())
                    + (t.getYear() <= 0 ? " BC" : ""); }
        if (v instanceof OffsetTime) { OffsetTime t = (OffsetTime) v;
            return time(t.toLocalTime()) + off(t.getOffset()); }
        if (v instanceof byte[]) { StringBuilder b = new StringBuilder();
            for (byte x : (byte[]) v) b.append(String.format(Locale.ROOT, "%02x", x & 0xff)); return b.toString(); }
        if (v instanceof String) return (String) v;
        if (v instanceof java.sql.Date) return date(((java.sql.Date) v).toLocalDate());
        if (v instanceof Timestamp) return canonTs(((Timestamp) v).toLocalDateTime());
        if (v instanceof Time) return time(((Time) v).toLocalTime());
        return v.toString(); // e.g. an interval object: its text form
    }
    static String canonTs(LocalDateTime t) {
        return date(t.toLocalDate()).replace(" BC", "") + " " + time(t.toLocalTime()) + (t.getYear() <= 0 ? " BC" : "");
    }

    static String rows(ResultSet rs) throws SQLException {
        ResultSetMetaData md = rs.getMetaData(); int n = md.getColumnCount();
        int[] types = new int[n]; for (int i = 0; i < n; i++) types[i] = md.getColumnType(i + 1);
        StringBuilder b = new StringBuilder("["); boolean first = true;
        while (rs.next()) {
            if (!first) b.append(','); first = false; b.append('[');
            for (int i = 1; i <= n; i++) { if (i > 1) b.append(','); b.append(q(canon(rs, i, types[i - 1]))); }
            b.append(']');
        }
        return b.append(']').toString();
    }

    static void bind(PreparedStatement ps, int i, Map<String,Object> p) throws SQLException {
        String t = (String) p.get("type"); String v = (String) p.get("value");
        if (v == null) { ps.setNull(i, Types.VARCHAR); return; }
        switch (t) {
            case "int1": case "int2": case "int4": ps.setInt(i, Integer.parseInt(v)); break;
            case "int8": ps.setLong(i, Long.parseLong(v)); break;
            case "numeric": ps.setBigDecimal(i, new BigDecimal(v)); break;
            case "float4": ps.setFloat(i, Float.parseFloat(v)); break;
            case "float8": ps.setDouble(i, Double.parseDouble(v)); break;
            case "bool": ps.setBoolean(i, v.equals("true")); break;
            case "date": ps.setObject(i, LocalDate.parse(v)); break;
            case "timestamp": ps.setObject(i, LocalDateTime.parse(v.replace(' ', 'T'))); break;
            default: ps.setString(i, v);
        }
    }

    static String err(Throwable e) {
        String st = e instanceof SQLException ? ((SQLException) e).getSQLState() : null;
        return "{\"error\":{\"type\":" + q(e.getClass().getSimpleName()) + ",\"sqlstate\":" + q(st)
                + ",\"message\":" + q(String.valueOf(e.getMessage())) + "}}";
    }

    @SuppressWarnings("unchecked")
    public static void main(String[] a) throws Exception {
        // The result JSON must be the only text on stdout: send any driver
        // console output to stderr.
        java.io.PrintStream stdout = new java.io.PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), true, "UTF-8");
        System.setOut(System.err);
        Map<String,Object> tgt = (Map<String,Object>) parse(Files.readString(Path.of(a[0])));
        Map<String,Object> corpus = (Map<String,Object>) parse(Files.readString(Path.of(a[1]), StandardCharsets.UTF_8));
        StringBuilder out = new StringBuilder("{\"driver\":\"jdbc\",\"cases\":{");
        Properties pr = new Properties();
        pr.setProperty("user", (String) tgt.get("user")); pr.setProperty("password", (String) tgt.get("password"));
        String url = "jdbc:smartwire://" + tgt.get("host") + ":" + tgt.get("port") + "/" + tgt.get("database");
        Connection c;
        try { c = DriverManager.getConnection(url, pr); c.setAutoCommit(true); }
        catch (Throwable e) {
            stdout.println("{\"driver\":\"jdbc\",\"cases\":{},\"connect_error\":" + err(e).substring(9, err(e).length() - 1) + "}");
            return;
        }
        boolean firstCase = true;
        for (Object co : (List<Object>) corpus.get("cases")) {
            Map<String,Object> cs = (Map<String,Object>) co;
            String id = (String) cs.get("id"), kind = (String) cs.get("kind"), sql = (String) cs.get("sql");
            String res;
            try {
                if (kind.equals("bind")) {
                    try (PreparedStatement ps = c.prepareStatement(sql)) {
                        int i = 1; for (Object p : (List<Object>) cs.get("params")) bind(ps, i++, (Map<String,Object>) p);
                        try (ResultSet rs = ps.executeQuery()) { res = "{\"rows\":" + rows(rs) + "}"; }
                    }
                } else if (kind.equals("multi")) {
                    try (Statement st = c.createStatement()) {
                        boolean isRs = st.execute(sql); List<String> sets = new ArrayList<>();
                        while (true) {
                            if (isRs) { try (ResultSet rs = st.getResultSet()) { sets.add(rows(rs)); } }
                            else if (st.getUpdateCount() == -1) break;
                            isRs = st.getMoreResults();
                        }
                        res = "{\"resultsets\":[" + String.join(",", sets) + "]}";
                    }
                } else {
                    try (Statement st = c.createStatement(); ResultSet rs = st.executeQuery(sql)) {
                        res = "{\"rows\":" + rows(rs) + "}";
                    }
                }
            } catch (Throwable e) { res = err(e); }
            if (!firstCase) out.append(','); firstCase = false;
            out.append(q(id)).append(':').append(res);
        }
        c.close();
        out.append("},\"notes\":[");
        boolean fn = true; for (String n : notes) { if (!fn) out.append(','); fn = false; out.append(q(n)); }
        stdout.println(out.append("]}"));
    }
}
