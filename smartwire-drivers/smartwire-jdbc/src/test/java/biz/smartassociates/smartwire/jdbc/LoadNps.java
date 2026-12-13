package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.Charset;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The scripted NPS session of the load tests (batch B2), a Java port of
 * LoadNps in smartwire-python/test/bulk_load_test.py. A loopback server plays
 * one session: it answers the catalog queries, CREATE TABLE, DROP TABLE,
 * BEGIN, COMMIT and ROLLBACK, and for the load INSERT it sends the 'l'
 * request, reads the file bytes that the driver sends, parses them with the
 * escape rules, checks each value against its column type as NPS does,
 * writes the .nzlog of the bad rows ('e' frame), and answers MAXERRORS as NPS
 * 7.2 and 11.2 do: when the bad rows REACH the limit, 'x' (parser abort),
 * 'e', 'E' and 'Z'; MAXERRORS 0 is no limit. Every client byte after a 'Z'
 * must be a new query: a stray byte is recorded, as NPS would end the
 * session.
 */
final class LoadNps implements AutoCloseable {
    static final String LIT = "'((?:[^']|'')*)'";
    static final String IDENT = "\"((?:[^\"]|\"\")*)\"";

    String version = "Release 11.2.1.10 [Build 300]";
    String identifierCase = "UPPERCASE";
    final Map<String, List<String[]>> tables = new LinkedHashMap<>();
    final Map<String, List<List<Object>>> data = new LinkedHashMap<>();
    final Map<String, String> kinds = new LinkedHashMap<>();
    /** Ask for another file than the SQL names. */
    volatile String askPath;
    volatile boolean honourMaxErrors = true;
    /** false: answer the INSERT with no 'l'. */
    volatile boolean readFile = true;
    /** Added to the count of the INSERT tag. */
    volatile int extraCount;
    /** Write the .nzlog to another directory. */
    volatile String logDirOverride;
    /** The name of the .nzlog file the server sends. */
    volatile String logName = "T.ADMIN.DB1";
    /** Answer the INSERT with an unload request of this file (and no 'l'). */
    volatile String unloadPath;
    /** After the file: send this server error (with its bad rows logged), not a tag. */
    volatile String errorAfterFile;
    /**
     * After the file: wait for a cancel request, then send the log ('e'), the
     * cancel error and 'Z', as NPS does after a cancel during a load.
     */
    volatile boolean waitCancel;
    /** After the file: ask for the same file a second time. */
    volatile boolean askTwice;
    /** True when the client sent the file a second time. */
    volatile boolean servedTwice;
    /** Counted down at each cancel request. */
    final java.util.concurrent.CountDownLatch cancelled = new java.util.concurrent.CountDownLatch(1);
    /** Whether the LOGDIR of the load existed when the cancel request came. */
    volatile Boolean workDirAtCancel;
    /** Send this error for the next statement that starts with the prefix (lower case). */
    volatile String failPrefix, failText;

    final List<String> sent = Collections.synchronizedList(new ArrayList<>());
    final List<String> createdSql = Collections.synchronizedList(new ArrayList<>());
    final List<String> inserts = Collections.synchronizedList(new ArrayList<>());
    final List<byte[]> files = Collections.synchronizedList(new ArrayList<>());
    volatile String stray;

    private boolean inTx, aborted;
    private Map<String, List<String[]>> snapTables;
    private Map<String, List<List<Object>>> snapData;

    private final ServerSocket srv = new ServerSocket(0, 50, java.net.InetAddress.getLoopbackAddress());
    private volatile Socket session;
    private DataInputStream in;
    private DataOutputStream out;

    LoadNps() throws IOException {
        Thread t = new Thread(() -> {
            try {
                while (true) {
                    Socket s = srv.accept();
                    if (session == null) { session = s; daemon(() -> serve(s)); }
                    else daemon(() -> {   // a cancel request: 16 bytes
                        try (Socket x = s) {
                            byte[] req = new DataInputStream(x.getInputStream()).readNBytes(16);
                            if (req.length == 16) cancelled.countDown();
                        } catch (IOException ignore) { }
                    });
                }
            } catch (IOException closed) { /* done */ }
        });
        t.setDaemon(true);
        t.start();
    }

    static void daemon(Runnable r) { Thread t = new Thread(r); t.setDaemon(true); t.start(); }

    static String key(String schema, String table) { return schema + "." + table; }

    synchronized void addTable(String schema, String table, String kind, String... nameType) {
        List<String[]> defs = new ArrayList<>();
        for (int i = 0; i < nameType.length; i += 2) defs.add(new String[]{nameType[i], nameType[i + 1]});
        tables.put(key(schema, table), defs);
        data.put(key(schema, table), new ArrayList<>());
        kinds.put(key(schema, table), kind);
    }

    synchronized List<List<Object>> rows(String schema, String table) {
        List<List<Object>> r = data.get(key(schema, table));
        return r == null ? null : new ArrayList<>(r);
    }

    synchronized boolean has(String schema, String table) { return tables.containsKey(key(schema, table)); }

    /** A SmartWireConnection over a socket to this server, auto-commit on. */
    SmartWireConnection connection() throws Exception {
        Socket c = new Socket(srv.getInetAddress(), srv.getLocalPort());
        WireConnection w = new WireConnection();
        set(w, "sock", c);
        set(w, "in", new BufferedInputStream(c.getInputStream()));
        set(w, "out", new BufferedOutputStream(c.getOutputStream()));
        set(w, "backendPid", 4711);
        set(w, "backendKey", 0x47114711);
        set(w, "haveBackendKey", true);
        set(w, "peerAddr", c.getInetAddress());
        set(w, "peerPort", c.getPort());
        return new SmartWireConnection(SmartWireConnection.wireSender(w), w);
    }

    static void set(Object o, String f, Object v) throws Exception {
        java.lang.reflect.Field x = WireConnection.class.getDeclaredField(f);
        x.setAccessible(true);
        x.set(o, v);
    }

    /** The first words of each SQL text the client sent, in lower case. */
    List<String> words() {
        List<String> w = new ArrayList<>();
        synchronized (sent) { for (String s : sent) w.add(s.trim().split("\\s+")[0].toLowerCase(java.util.Locale.ROOT)); }
        return w;
    }

    // ---- wire --------------------------------------------------------------

    private void serve(Socket s) {
        try (Socket so = s) {
            in = new DataInputStream(new BufferedInputStream(so.getInputStream()));
            out = new DataOutputStream(new BufferedOutputStream(so.getOutputStream()));
            while (true) {
                int b = in.read();
                if (b < 0) return;
                if (b != 'P') {
                    stray = "Socket command type " + (char) b + " unknown";
                    msg('E', "FATAL 1:  " + stray + "\0");
                    out.flush();
                    return;
                }
                in.readNBytes(4);
                ByteArrayOutputStream q = new ByteArrayOutputStream();
                int c;
                while ((c = in.read()) > 0) q.write(c);
                String sql = q.toString(StandardCharsets.UTF_8);
                sent.add(sql);
                synchronized (this) { run(sql.trim()); }
                out.flush();
            }
        } catch (IOException e) {
            /* the client closed */
        }
    }

    private void msg(char type, String body) throws IOException { msg(type, body.getBytes(StandardCharsets.UTF_8)); }

    private void msg(char type, byte[] b) throws IOException {
        out.write(type); out.writeInt(-1); out.writeInt(b.length); out.write(b);
    }

    /** "e", "x" or "l": a frame that follows the 'E' frame and comes before 'Z' (7.5 rules 14, 16, 19). */
    volatile String lateFrame;
    /** True when the client answered a late 'l' with the 12-byte error frame. */
    volatile boolean lateLoadRefused;

    private void failWithLateFrames(String text) throws IOException {
        fail(text);
        if ("e".equals(lateFrame)) {
            byte[] d = "/tmp\0".getBytes(StandardCharsets.UTF_8), body = "late log\n".getBytes(StandardCharsets.UTF_8);
            out.write('e'); out.writeInt(-1); out.writeInt(d.length); out.write(d);
            out.write("T.late.nzlog".getBytes(StandardCharsets.UTF_8)); out.write(0);
            out.writeInt(1);
            out.writeInt(body.length); out.write(body); out.writeInt(0);
        } else if ("x".equals(lateFrame)) {
            out.write(new byte[]{'x', -1, -1, -1, -1, 0, 0, 0, 7});   // a non-zero field: it is no length
        } else if ("l".equals(lateFrame)) {
            out.write('l'); out.writeInt(-1); out.writeInt(0);
            out.write("/nowhere/late.dat".getBytes(StandardCharsets.UTF_8)); out.write(0);
            out.writeInt(1); out.writeInt(0); out.writeInt(65536);
            out.flush();
            in.readInt();                                    // client version
            byte[] frame = in.readNBytes(12);
            lateLoadRefused = frame.length == 12 && frame[3] == 2;   // EXTAB_SOCK_ERROR
        }
        z();
    }

    private void z() throws IOException { out.write('Z'); out.writeInt(-1); out.writeInt(0); }

    private void tag(String t) throws IOException { msg('C', t + "\0"); }

    private void fail(String text) throws IOException {
        if (inTx) aborted = true;
        msg('E', "ERROR:  " + text + "\n\0");
    }

    private void rowSet(String[] names, List<Object[]> rows) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        DataOutputStream d = new DataOutputStream(b);
        d.writeShort(names.length);
        for (String n : names) { d.write(n.getBytes(StandardCharsets.UTF_8)); d.write(0); d.writeInt(25); d.writeShort(-1); d.writeInt(-1); d.write(0); }
        msg('T', b.toByteArray());
        for (Object[] row : rows) {
            ByteArrayOutputStream r = new ByteArrayOutputStream();
            DataOutputStream rd = new DataOutputStream(r);
            byte[] bm = new byte[(row.length + 7) / 8];
            for (int i = 0; i < row.length; i++) if (row[i] != null) bm[i / 8] |= (byte) (0x80 >> (i % 8));
            rd.write(bm);
            for (Object v : row) {
                if (v == null) continue;
                byte[] vb = v.toString().getBytes(StandardCharsets.UTF_8);
                rd.writeInt(vb.length + 4); rd.write(vb);
            }
            msg('D', r.toByteArray());
        }
        tag("SELECT " + rows.size());
    }

    static String unlit(String t) { return t.replace("''", "'"); }
    static String unident(String t) { return t.replace("\"\"", "\""); }

    static final Pattern DEF = Pattern.compile("\"((?:[^\"]|\"\")*)\" ([A-Z][A-Z ]*(?:\\([0-9, ]+\\))?)");

    static List<String[]> splitDefs(String text) {
        List<String[]> out = new ArrayList<>();
        Matcher m = DEF.matcher(text);
        while (m.find()) out.add(new String[]{unident(m.group(1)), m.group(2).trim()});
        return out;
    }

    private static final Pattern COLUMNS = Pattern.compile("(?is)select database, schema, name as relation.*from _v_relation_column"
        + " where schema = \\s*" + LIT + " and name = \\s*" + LIT + " order by attnum");
    private static final Pattern CREATE = Pattern.compile("(?s)CREATE TABLE " + IDENT + "\\." + IDENT + " \\((.*)\\) DISTRIBUTE ON RANDOM");
    private static final Pattern DROP = Pattern.compile("DROP TABLE " + IDENT + "\\." + IDENT);
    private static final Pattern INSERT = Pattern.compile("(?s)INSERT INTO " + IDENT + "\\." + IDENT + " \\((.*?)\\) SELECT \\* FROM EXTERNAL "
        + LIT + " \\((.*)\\) USING \\((.*)\\)");

    @SuppressWarnings("unchecked")
    private void run(String stmt) throws IOException {
        String low = stmt.toLowerCase(java.util.Locale.ROOT);
        String head = low.split("\\s+")[0];
        if (failPrefix != null && low.startsWith(failPrefix)) {
            failPrefix = null;
            fail(failText);
            z();
            return;
        }
        if (head.equals("begin")) {
            if (!inTx) { snapTables = deep(tables); snapData = deepData(data); inTx = true; aborted = false; }
            tag("BEGIN"); z(); return;
        }
        if (head.equals("rollback")) {
            if (inTx && snapTables != null) { tables.clear(); tables.putAll(snapTables); data.clear(); data.putAll(snapData); }
            inTx = false; aborted = false; tag("ROLLBACK"); z(); return;
        }
        if (head.equals("commit")) {
            boolean ab = aborted;
            if (inTx && ab && snapTables != null) { tables.clear(); tables.putAll(snapTables); data.clear(); data.putAll(snapData); }
            inTx = false; aborted = false; tag(ab ? "ROLLBACK" : "COMMIT"); z(); return;
        }
        if (inTx && aborted) {
            msg('E', "ERROR:  current transaction is aborted, commands ignored until end of transaction block\n\0");
            z(); return;
        }
        if (low.equals("select version() as version")) { rowSet(new String[]{"VERSION"}, List.<Object[]>of(new Object[]{version})); z(); return; }
        if (low.equals("select identifier_case")) { rowSet(new String[]{"IDENTIFIER_CASE"}, List.<Object[]>of(new Object[]{identifierCase})); z(); return; }
        if (low.equals("select current_schema")) { rowSet(new String[]{"CURRENT_SCHEMA"}, List.<Object[]>of(new Object[]{"ADMIN"})); z(); return; }
        Matcher m = COLUMNS.matcher(stmt);
        if (m.matches()) {
            String k = key(unlit(m.group(1)), unlit(m.group(2)));
            List<Object[]> rows = new ArrayList<>();
            List<String[]> defs = tables.get(k);
            if (defs != null) {
                int n = 0;
                for (String[] d : defs) rows.add(new Object[]{"DB1", unlit(m.group(1)), unlit(m.group(2)), kinds.get(k), ++n, d[0], d[1], "f", null, null, 0, 0});
            }
            rowSet(new String[]{"DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME", "FORMAT_TYPE", "ATTNOTNULL",
                "COLDEFAULT", "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"}, rows);
            z(); return;
        }
        m = CREATE.matcher(stmt);
        if (m.matches()) {
            String sch = unident(m.group(1)), tab = unident(m.group(2));
            if (tables.containsKey(key(sch, tab))) { fail("table " + tab + " exists"); z(); return; }
            createdSql.add(stmt);
            List<String[]> defs = splitDefs(m.group(3));
            tables.put(key(sch, tab), defs);
            data.put(key(sch, tab), new ArrayList<>());
            kinds.put(key(sch, tab), "TABLE");
            tag("CREATE TABLE"); z(); return;
        }
        m = DROP.matcher(stmt);
        if (m.matches()) {
            String k = key(unident(m.group(1)), unident(m.group(2)));
            tables.remove(k); data.remove(k); kinds.remove(k);
            tag("DROP TABLE"); z(); return;
        }
        m = INSERT.matcher(stmt);
        if (m.matches()) {
            inserts.add(stmt);
            String k = key(unident(m.group(1)), unident(m.group(2)));
            String path = unlit(m.group(4));
            List<String[]> defs = splitDefs(m.group(5));
            String opts = m.group(6);
            if (!opts.contains("REMOTESOURCE 'odbc'")) throw new IOException("no REMOTESOURCE 'odbc': " + opts);
            Matcher me = Pattern.compile("MAXERRORS (\\d+)").matcher(opts);
            Matcher ml = Pattern.compile("LOGDIR " + LIT).matcher(opts);
            if (!me.find() || !ml.find()) throw new IOException("no MAXERRORS or LOGDIR: " + opts);
            int maxerr = Integer.parseInt(me.group(1));
            String logdir = unlit(ml.group(1));
            if (unloadPath != null) { unload(unloadPath); return; }
            if (!readFile) { tag("INSERT 0 1"); z(); return; }
            load(k, defs, maxerr, logdir, askPath != null ? askPath : path);
            return;
        }
        fail("the fake server does not know: " + stmt);
        z();
    }

    private void unload(String target) throws IOException {
        out.write('u'); out.writeInt(-1);
        out.write(new byte[10]); out.write(new byte[16]);
        byte[] n = target.getBytes(StandardCharsets.UTF_8);
        out.writeInt(n.length); out.write(n);
        out.flush();
        in.readNBytes(4);   // the ack
        out.write('U'); out.writeInt(-1); out.writeInt(0);
        byte[] evil = "EVIL\n".getBytes(StandardCharsets.US_ASCII);
        out.writeInt(1); out.writeInt(evil.length); out.write(evil);
        out.writeInt(3);
        tag("INSERT 0 0");
        z();
    }

    private void load(String k, List<String[]> defs, int maxerr, String logdir, String asked) throws IOException {
        out.write('l'); out.writeInt(-1); out.writeInt(0);
        out.write(asked.getBytes(StandardCharsets.UTF_8)); out.write(0);
        out.writeInt(1);                 // host version
        out.writeInt(0);                 // format
        out.writeInt(65536);             // block size
        out.flush();
        in.readInt();                    // client version
        ByteArrayOutputStream file = new ByteArrayOutputStream();
        while (true) {
            int st = in.readInt();
            if (st == 1) { int n = in.readInt(); file.write(in.readNBytes(n)); continue; }
            if (st == 3) break;
            in.readNBytes(8);            // the rest of the 12-byte ERROR frame
            // As NPS: 'x', the log, 'E' and 'Z'.
            out.write(new byte[]{'x', -1, -1, -1, -1, 0, 0, 0, 0});
            fail("Transaction rolled back by client");
            z();
            return;
        }
        if (askTwice) {
            // The same name again: the client must refuse with the ERROR frame.
            out.write('l'); out.writeInt(-1); out.writeInt(0);
            out.write(asked.getBytes(StandardCharsets.UTF_8)); out.write(0);
            out.writeInt(1); out.writeInt(0); out.writeInt(65536);
            out.flush();
            in.readInt();
            int st = in.readInt();
            if (st == 1 || st == 3) {
                servedTwice = true;
                while (st == 1) { in.readNBytes(in.readInt()); st = in.readInt(); }
            } else {
                in.readNBytes(8);
                out.write(new byte[]{'x', -1, -1, -1, -1, 0, 0, 0, 0});
                fail("Transaction rolled back by client");
                z();
                return;
            }
        }
        byte[] bytes = file.toByteArray();
        files.add(bytes);
        List<List<Object>> good = new ArrayList<>();
        List<Object[]> bad = new ArrayList<>();   // {row, col, type, why}
        List<List<byte[]>> recs = parseFile(bytes);
        for (int r = 0; r < recs.size(); r++) {
            List<byte[]> rec = recs.get(r);
            if (rec.size() != defs.size()) throw new IOException("record " + (r + 1) + " has " + rec.size() + " fields");
            List<Object> row = new ArrayList<>();
            String why = null;
            for (int c = 0; c < defs.size(); c++) {
                Object[] cv = checkValue(defs.get(c)[1], rec.get(c));
                if (cv[1] != null) { why = (String) cv[1]; bad.add(new Object[]{r + 1, c + 1, defs.get(c)[1], why, rec.get(c) == null ? "" : new String(rec.get(c), StandardCharsets.UTF_8)}); break; }
                row.add(cv[0]);
            }
            if (why == null) good.add(row);
        }
        boolean cancel = waitCancel;
        if (cancel) {
            try {
                if (!cancelled.await(30, java.util.concurrent.TimeUnit.SECONDS)) throw new IOException("no cancel request came");
            } catch (InterruptedException e) { throw new IOException(e); }
            workDirAtCancel = java.nio.file.Files.isDirectory(java.nio.file.Path.of(logdir));
        }
        boolean abort = !cancel && !bad.isEmpty() && honourMaxErrors && maxerr > 0 && bad.size() >= maxerr;
        if (abort) out.write(new byte[]{'x', -1, -1, -1, -1, 0, 0, 0, 0});   // parser abort, as NPS
        if (!bad.isEmpty()) {
            StringBuilder log = new StringBuilder("Found bad records\n\nbad #: input row #(byte offset)\n----\n");
            int n = 0;
            for (Object[] b : bad) log.append(++n).append(": ").append(b[0]).append("(1) [").append(b[1]).append(", ").append(b[2])
                .append("] ").append(b[3]).append(", \"").append(b[4]).append("\"[|]\n");   // NPS quotes the field, as here
            byte[] d = ((logDirOverride != null ? logDirOverride : logdir) + "\0").getBytes(StandardCharsets.UTF_8);
            byte[] body = log.toString().getBytes(StandardCharsets.UTF_8);
            out.write('e'); out.writeInt(-1); out.writeInt(d.length); out.write(d);
            out.write(logName.getBytes(StandardCharsets.UTF_8)); out.write(0);
            out.writeInt(1);
            out.writeInt(body.length); out.write(body); out.writeInt(0);
        }
        if (cancel) { failWithLateFrames("Query was cancelled."); return; }
        if (errorAfterFile != null) { failWithLateFrames(errorAfterFile); return; }
        if (abort) fail("External Table : count of bad input rows reached maxerrors limit");
        else {
            data.get(k).addAll(good);
            tag("INSERT 0 " + (good.size() + extraCount));
        }
        z();
    }

    /** The records of the load file, read with the escape rules of NPS. */
    static List<List<byte[]>> parseFile(byte[] d) throws IOException {
        List<List<byte[]>> recs = new ArrayList<>();
        List<byte[]> fields = new ArrayList<>();
        ByteArrayOutputStream buf = new ByteArrayOutputStream(), raw = new ByteArrayOutputStream();
        int i = 0;
        while (i < d.length) {
            byte b = d[i];
            if (b == '\\' && i + 1 < d.length) { buf.write(d[i + 1]); raw.write(d, i, 2); i += 2; continue; }
            i++;
            if (b == '|' || b == '\n') {
                fields.add(Arrays.equals(raw.toByteArray(), new byte[]{'\\', 'N'}) ? null : buf.toByteArray());
                buf.reset(); raw.reset();
                if (b == '\n') { recs.add(fields); fields = new ArrayList<>(); }
                continue;
            }
            buf.write(b); raw.write(b);
        }
        if (!fields.isEmpty() || buf.size() > 0) throw new IOException("the file does not end with a record end");
        return recs;
    }

    private static String decode(byte[] raw, Charset cs) throws CharacterCodingException {
        return cs.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(raw)).toString();
    }

    /** {value, null} or {null, reason}, as the NPS external-table reader. */
    static Object[] checkValue(String sqlType, byte[] raw) {
        if (raw == null) return new Object[]{null, null};
        String t = sqlType.toUpperCase(java.util.Locale.ROOT);
        try {
            String a = new String(raw, StandardCharsets.ISO_8859_1);
            if (t.equals("BIGINT") || t.equals("INTEGER")) {
                if (!a.matches("-?[0-9]+")) return new Object[]{null, "bad integer"};
                return new Object[]{new BigInteger(a), null};
            }
            Matcher n = Pattern.compile("NUMERIC\\((\\d+),(\\d+)\\)").matcher(t);
            if (n.matches()) {
                Matcher v = Pattern.compile("-?([0-9]+)(?:\\.([0-9]+))?").matcher(a);
                if (!v.matches() || (v.group(2) == null ? 0 : v.group(2).length()) > Integer.parseInt(n.group(2)))
                    return new Object[]{null, "bad numeric"};
                return new Object[]{new BigDecimal(a), null};
            }
            if (t.equals("DOUBLE PRECISION") || t.equals("REAL")) {
                double v = a.equals("inf") ? Double.POSITIVE_INFINITY : a.equals("-inf") ? Double.NEGATIVE_INFINITY : Double.parseDouble(a);
                if (Double.isNaN(v) || a.contains("NaN") || a.contains("Infinity")) return new Object[]{null, "bad float"};
                return new Object[]{t.equals("REAL") && Double.isInfinite(v) ? 0.0 : v, null};
            }
            if (t.equals("BOOLEAN")) {
                if (a.equals("1")) return new Object[]{true, null};
                if (a.equals("0")) return new Object[]{false, null};
                return new Object[]{null, "bad boolean"};
            }
            Object v;
            if (t.startsWith("VARCHAR") || t.startsWith("CHARACTER VARYING") || t.startsWith("CHAR")) v = decode(raw, Charset.forName("ISO-8859-15"));
            else if (t.startsWith("NVARCHAR") || t.startsWith("NATIONAL") || t.equals("JSON") || t.equals("JSONB") || t.equals("JSONPATH"))
                v = decode(raw, StandardCharsets.UTF_8);
            else if (t.startsWith("VARBINARY") || t.startsWith("BINARY")) v = raw;
            else v = decode(raw, StandardCharsets.US_ASCII);
            Matcher len = Pattern.compile("\\((\\d+)\\)$").matcher(t);
            if (len.find()) {
                int have = v instanceof String ? ((String) v).codePointCount(0, ((String) v).length()) : ((byte[]) v).length;
                if (have > Integer.parseInt(len.group(1))) return new Object[]{null, "value too long"};
            }
            return new Object[]{v, null};
        } catch (RuntimeException | CharacterCodingException e) {
            return new Object[]{null, "bad value"};
        }
    }

    private static Map<String, List<String[]>> deep(Map<String, List<String[]>> m) {
        Map<String, List<String[]>> c = new LinkedHashMap<>();
        for (Map.Entry<String, List<String[]>> e : m.entrySet()) c.put(e.getKey(), new ArrayList<>(e.getValue()));
        return c;
    }

    private static Map<String, List<List<Object>>> deepData(Map<String, List<List<Object>>> m) {
        Map<String, List<List<Object>>> c = new LinkedHashMap<>();
        for (Map.Entry<String, List<List<Object>>> e : m.entrySet()) c.put(e.getKey(), new ArrayList<>(e.getValue()));
        return c;
    }

    @Override public void close() throws IOException {
        srv.close();
        Socket s = session;
        if (s != null) s.close();
    }
}
