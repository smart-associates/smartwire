package biz.smartassociates.smartwire.jdbc.proto;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.util.ArrayList;
import java.util.List;
import java.util.logging.Handler;
import java.util.logging.LogRecord;

/**
 * #352: a library must not write to System.out or System.err. An application
 * that writes data to stdout (a CSV export, a pipe) got "  negotiated
 * CP_VERSION=5" and "  auth=MD5" in the data. The unverified-TLS warning went
 * to System.err, where the application could not route or silence it.
 */
public class Quiet352Test {
    static int checks;

    public static void main(String[] args) throws Exception {
        PrintStream realOut = System.out, realErr = System.err;
        ByteArrayOutputStream o = new ByteArrayOutputStream(), e = new ByteArrayOutputStream();
        List<String> logged = new ArrayList<>();
        Handler h = new Handler() {
            @Override public void publish(LogRecord r) { logged.add(r.getLevel() + " " + r.getMessage()); }
            @Override public void flush() {}
            @Override public void close() {}
        };
        h.setLevel(java.util.logging.Level.ALL);
        java.util.logging.Logger log = WireConnection.LOG;
        boolean parent = log.getUseParentHandlers();
        java.util.logging.Level old = log.getLevel();
        log.setUseParentHandlers(false);
        log.setLevel(java.util.logging.Level.ALL);
        log.addHandler(h);
        System.setOut(new PrintStream(o, true));
        System.setErr(new PrintStream(e, true));
        try {
            // Auth code 5 = MD5: the login prints the CP_VERSION and auth lines.
            try (FakeNps nps = new FakeNps(5, true)) {
                WireConnection w = new WireConnection();
                try { w.connect("127.0.0.1", nps.port(), "db", "u", "pw", 0); }
                catch (Exception expected) { /* the fake server closes after the auth frame */ }
                nps.captured();
            }
            WireConnection.warnUnverifiedTlsOnce();
        } finally {
            System.setOut(realOut);
            System.setErr(realErr);
            log.removeHandler(h);
            log.setUseParentHandlers(parent);
            log.setLevel(old);
        }
        expect("a connect writes nothing to System.out", o.size() == 0, o.toString());
        expect("a connect and the TLS warning write nothing to System.err", e.size() == 0, e.toString());
        expect("the TLS warning goes to java.util.logging at WARNING",
            logged.stream().anyMatch(s -> s.startsWith("WARNING") && s.contains("NOT verifying")), String.valueOf(logged));
        expect("the connect progress goes to java.util.logging", 
            logged.stream().anyMatch(s -> s.contains("CP_VERSION")), String.valueOf(logged));
        System.out.println("[OK] Quiet352Test: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String got) {
        checks++;
        if (!ok) { System.out.println("FAIL " + what + ": " + got); System.exit(1); }
        System.out.println("  ok  " + what);
    }
}
