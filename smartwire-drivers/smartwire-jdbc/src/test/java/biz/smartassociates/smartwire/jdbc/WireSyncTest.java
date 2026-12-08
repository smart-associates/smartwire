package biz.smartassociates.smartwire.jdbc;

import biz.smartassociates.smartwire.jdbc.proto.WireConnection;

import java.io.IOException;
import java.sql.*;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * Offline checks for coordinator rule F (#160, #151): after the SQL is sent,
 * an error before the 'Z' of that query closes the connection, unless the
 * driver read to 'Z' first ('E' is drained). Two threads on one Connection
 * never interleave a send and a read. Notices are capped by count and by
 * bytes.
 */
public class WireSyncTest {
    static int checks;

    public static void main(String[] args) throws Exception {
        // 1. An unknown message type mid-stream: IOException, the wire is closed.
        FakeWire a = new FakeWire();
        a.P().T("A").msg('!', new byte[0]).Z();
        WireConnection wa = a.wire();
        try { wa.query("SELECT 1"); fail("unknown type: no exception"); } catch (IOException e) { /* expected */ }
        expect("unknown message type: the wire is closed", !wa.isOpen(), "");

        // 2. Parser abort 'x' mid-stream: #184 reads on to 'Z' (a close there
        // can restart NPS 7.2), fails the statement and stays in step.
        FakeWire b = new FakeWire();
        b.msg('x', new byte[0]).Z().select("A", "5").Z();
        WireConnection wb = b.wire();
        try { wb.query("SELECT 1 FROM EXTERNAL 'f'"); fail("parser abort: no exception"); } catch (IOException e) { /* expected */ }
        expect("parser abort: the wire stays open and in step", wb.isOpen() && "5".equals(wb.query("SELECT 5").rows.get(0)[0]), "");

        // 3. End of stream before 'Z': closed.
        FakeWire c = new FakeWire();
        c.P().T("A").D("1");
        WireConnection wc = c.wire();
        try { wc.query("SELECT 1"); fail("EOF: no exception"); } catch (IOException e) { /* expected */ }
        expect("EOF before 'Z': the wire is closed", !wc.isOpen(), "");

        // 4. A server error 'E' is drained to 'Z': the wire stays open and in step.
        FakeWire d = new FakeWire();
        d.E("boom").Z().select("A", "42").Z();
        WireConnection wd = d.wire();
        try { wd.query("BAD"); fail("E: no exception"); } catch (IOException e) { /* expected */ }
        expect("server error: the wire stays open", wd.isOpen(), "");
        expect("server error: the next query reads its own answer", "42".equals(wd.query("SELECT 42").rows.get(0)[0]), "");

        // 5. Through a Statement: SQLSTATE 08006, the connection reports closed, the transaction flags are clear.
        FakeWire e = new FakeWire();
        e.C("BEGIN").Z().P().T("A").msg('!', new byte[0]).Z();
        SmartWireConnection ec = e.connection();
        ec.setAutoCommit(false);
        try (Statement st = ec.createStatement()) {
            st.executeQuery("SELECT 1");
            fail("statement: no exception");
        } catch (SQLException x) {
            expect("statement: SQLSTATE 08006", "08006".equals(x.getSQLState()), x.getSQLState() + " " + x.getMessage());
        }
        expect("statement: the connection is closed", ec.isClosed(), "");
        expect("statement: no transaction is left open", !ec.inTransaction(), "");

        // 6. Notices: at most MAX_NOTICE_BYTES in all; one big notice is cut; the stream stays in step.
        int cap = WireConnection.MAX_NOTICE_BYTES;
        String big = "x".repeat(cap / 2 + 10);
        FakeWire f = new FakeWire();
        f.N(big + "1").N(big + "2").N(big + "3").C("SHOW").Z()
         .N("y".repeat(3 * cap)).C("EXPLAIN").Z()
         .select("A", "42").Z();
        WireConnection wf = f.wire();
        wf.query("SHOW X");
        long bytes = 0; for (String n : wf.lastNotices) bytes += n.length();
        expect("notice bytes: the total stays within the cap", bytes <= cap, String.valueOf(bytes));
        expect("notice bytes: the newest notice is kept", !wf.lastNotices.isEmpty() && wf.lastNotices.get(wf.lastNotices.size() - 1).endsWith("3"), "");
        wf.query("EXPLAIN X");
        expect("notice bytes: one 3x-cap notice is cut to the cap",
            wf.lastNotices.size() == 1 && wf.lastNotices.get(0).length() <= cap && wf.lastNotices.get(0).contains("cut by the driver"),
            wf.lastNotices.isEmpty() ? "none" : String.valueOf(wf.lastNotices.get(0).length()));
        expect("notice bytes: the next query reads its own answer", "42".equals(wf.query("SELECT 42").rows.get(0)[0]), "");

        // 7. Two threads on one Connection: the second waits; its SQL is not sent while the first reads.
        FakeWire g = new FakeWire();
        g.P().T("A");
        int gateAt = g.size();
        g.D("1").C("SELECT").Z().select("B", "2").Z();
        CountDownLatch reached = new CountDownLatch(1), open = new CountDownLatch(1);
        g.gate(gateAt, reached, open);
        SmartWireConnection gc = g.connection();
        final int[] got = new int[2];
        final Throwable[] err = new Throwable[2];
        Thread t1 = new Thread(() -> {
            try (Statement st = gc.createStatement(); ResultSet r = st.executeQuery("SELECT 1")) { r.next(); got[0] = r.getInt(1); }
            catch (Throwable x) { err[0] = x; }
        });
        t1.start();
        expect("thread 1 is inside its read", reached.await(10, TimeUnit.SECONDS), "");
        Thread t2 = new Thread(() -> {
            try (Statement st = gc.createStatement(); ResultSet r = st.executeQuery("SELECT 2")) { r.next(); got[1] = r.getInt(1); }
            catch (Throwable x) { err[1] = x; }
        });
        t2.start();
        t2.join(500);
        expect("thread 2 has not sent while thread 1 reads", g.queries().equals(List.of("SELECT 1")), g.queries().toString());
        open.countDown();
        t1.join(10000); t2.join(10000);
        expect("both threads read their own answers", err[0] == null && err[1] == null && got[0] == 1 && got[1] == 2,
            got[0] + " " + got[1] + " " + err[0] + " " + err[1]);
        System.out.println("WireSyncTest: " + checks + " checks passed");
    }

    static void expect(String what, boolean ok, String detail) {
        if (!ok) fail(what + ": " + detail);
        checks++;
        System.out.println("[ok] " + what);
    }
    static void fail(String what) { System.out.println("[FAIL] " + what); System.exit(1); }
}
