using System.Data;
using SmartAssociates.SmartWire;
using static Wire155;

// (#248) The outcome of a COMMIT, through the public API and as SQL text,
// against the loopback fake appliance of Wire155.
//   A. A COMMIT answered with the tag ROLLBACK (a server-side abort) is an
//      error 40000 "rolled back, not committed", never a success.
//   B. A connection lost during the COMMIT round trip is an error 08007
//      "commit outcome unknown", never "rolled back" (40000): the COMMIT can
//      have landed. The driver sends no ROLLBACK on the dead socket.
internal static class Commit248
{
    public static void Run()
    {
        // A. Commit() answered with ROLLBACK.
        {
            using var f = new Nps { CommitMode = "rollback-tag" };
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (1)");
            string e = Err(tx.Commit);
            T.Check(e.StartsWith("[40000]") && e.Contains("rolled back, not committed"),
                $"#248 A: Commit() answered with ROLLBACK gives 40000 'rolled back, not committed': {e}");
            T.Check(!c.InTransaction && !f.Table.Contains(1), "#248 A: no transaction, nothing committed");
            T.Check(Scalar(c, "SELECT 5") == "5", "#248 A: the connection works after the error");
        }
        // A. COMMIT, COMMIT WORK and END as SQL text, answered with ROLLBACK.
        foreach (var sql in new[] { "COMMIT", "commit work", "END" })
        {
            using var f = new Nps { CommitMode = "rollback-tag" };
            using var c = Open(f);
            NonQuery(c, "BEGIN");
            NonQuery(c, "INSERT INTO T VALUES (2)");
            string e = NonQuery(c, sql);
            T.Check(e.StartsWith("[40000]") && e.Contains("rolled back, not committed"),
                $"#248 A: SQL '{sql}' answered with ROLLBACK gives 40000: {e}");
            T.Check(!c.InTransaction && !f.Table.Contains(2), $"#248 A: SQL '{sql}': no transaction, nothing committed");
        }
        // #282: the COMMIT answer carries the NPS NOTICE "COMMIT ignored"
        // (the tag is COMMIT, but the server rolled back). The driver did
        // not see the failure, so only the notice tells.
        foreach (var how in new[] { "Commit()", "COMMIT", "commit work" })
        {
            using var f = new Nps { CommitMode = "ignored-notice" };
            using var c = Open(f);
            System.Data.Common.DbTransaction? tx = null;
            if (how == "Commit()") tx = c.BeginTransaction(); else NonQuery(c, "BEGIN");
            NonQuery(c, "INSERT INTO T VALUES (8)");
            string e = how == "Commit()" ? Err(tx!.Commit) : NonQuery(c, how);
            T.Check(e.StartsWith("[40000] the transaction was rolled back, not committed")
                    && e.Contains("transaction is aborted, COMMIT ignored; now accepting queries"),
                $"#282 {how} answered with the NOTICE 'COMMIT ignored' gives 40000 with the notice text: {e}");
            T.Check(!c.InTransaction && !f.Table.Contains(8), $"#282 {how}: no transaction, nothing committed");
            T.Check(c.Notices.Any(n => n.Contains("COMMIT ignored")), $"#282 {how}: the notice is in conn.Notices");
            T.Check(Scalar(c, "SELECT 5") == "5", $"#282 {how}: the connection works after the error");
        }
        // Review of PR #279 (blocker): after COMMIT SQL text that got the
        // notice, the API transaction is rolled back: tx.Commit() must not
        // return OK, and tx.Rollback() must not say "already committed".
        foreach (var op in new[] { "Commit", "Rollback" })
        {
            using var f = new Nps { CommitMode = "ignored-notice" };
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (11)");
            string e = NonQuery(c, "COMMIT");
            T.Check(e.StartsWith("[40000]"), $"#282 COMMIT text in an API transaction gives 40000: {e}");
            string after = Err(op == "Commit" ? tx.Commit : tx.Rollback);
            T.Check(op == "Commit" ? after.StartsWith("[40000]") && after.Contains("rolled the transaction back") : after == "OK",
                $"#282 tx.{op}() after the ignored COMMIT text: {after}");
            T.Check(!f.Table.Contains(11), $"#282 tx.{op}(): nothing committed");
        }
        // Review of PR #279 (S2): a COMMIT that is not the first statement.
        foreach (var mode in new[] { "ignored-notice", "rollback-tag" })
        {
            using var f = new Nps { CommitMode = mode };
            using var c = Open(f);
            var tx = c.BeginTransaction();
            string e = NonQuery(c, "INSERT INTO T VALUES (12); COMMIT");
            T.Check(e.StartsWith("[40000]") && e.Contains("rolled back, not committed"),
                $"#248/#282 ({mode}): 'INSERT; COMMIT' gives 40000: {e}");
            T.Check(!c.InTransaction && !f.Table.Contains(12), $"#248/#282 ({mode}): 'INSERT; COMMIT': nothing committed");
            string after = Err(tx.Commit);
            T.Check(after.StartsWith("[40000]"), $"#248/#282 ({mode}): tx.Commit() after it is not OK: {after}");
        }
        {
            // A ROLLBACK statement after a good COMMIT is no rolled-back COMMIT.
            using var f = new Nps();
            using var c = Open(f);
            string e = NonQuery(c, "BEGIN; INSERT INTO T VALUES (13); COMMIT; ROLLBACK");
            T.Check(!e.StartsWith("["), $"#248: 'BEGIN; INSERT; COMMIT; ROLLBACK' is no error: {e}");
            T.Check(f.Table.Contains(13), "#248: the good COMMIT committed");
        }
        // Control: a COMMIT answered with COMMIT still succeeds.
        {
            using var f = new Nps();
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (3)");
            T.Check(Err(tx.Commit) == "OK" && f.Table.Contains(3), "#248 control: Commit() answered with COMMIT succeeds");
            NonQuery(c, "BEGIN");
            NonQuery(c, "INSERT INTO T VALUES (4)");
            string end = NonQuery(c, "END");
            T.Check(!end.StartsWith("[") && f.Table.Contains(4) && !c.InTransaction,
                $"#248 control: END answered with COMMIT succeeds: {end}");
        }
        // B. The server reads COMMIT and closes the socket: outcome unknown.
        foreach (var mode in new[] { "drop", "commit-then-drop" })
        {
            using var f = new Nps { CommitMode = mode };
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (5)");
            string e = Time(() => Err(tx.Commit));
            T.Check(e.StartsWith("[08007]") && e.Contains("commit outcome unknown") && !e.Contains("rolled back,"),
                $"#248 B ({mode}): a lost connection during Commit() gives 08007 'commit outcome unknown': {e}");
            T.Check(f.Seen().Last() == "COMMIT", $"#248 B ({mode}): no ROLLBACK is sent on the dead socket: {string.Join("|", f.Seen())}");
            T.Check(c.State == ConnectionState.Closed && !c.InTransaction, $"#248 B ({mode}): the connection is closed: {c.State}");
            T.Check(Err(tx.Dispose) == "OK", $"#248 B ({mode}): Dispose() after it does not throw");
        }
        // B. The same for COMMIT and END as SQL text.
        foreach (var sql in new[] { "COMMIT", "END" })
        {
            using var f = new Nps { CommitMode = "commit-then-drop" };
            using var c = Open(f);
            NonQuery(c, "BEGIN");
            NonQuery(c, "INSERT INTO T VALUES (6)");
            string e = Time(() => NonQuery(c, sql));
            T.Check(e.StartsWith("[08007]") && e.Contains("commit outcome unknown"),
                $"#248 B: a lost connection during SQL '{sql}' gives 08007: {e}");
            T.Check(f.Table.Contains(6), $"#248 B: SQL '{sql}': the fake committed (so 'rolled back' would be false)");
            T.Check(f.Seen().Last() == sql, $"#248 B: SQL '{sql}': no ROLLBACK is sent on the dead socket");
        }
        // B. COMMIT SQL text inside a BeginTransaction() transaction loses the
        // connection: a later Commit() or Rollback() also says "outcome
        // unknown", never "the server rolled the transaction back".
        foreach (var op in new[] { "Commit", "Rollback" })
        {
            using var f = new Nps { CommitMode = "commit-then-drop" };
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (7)");
            string e = Time(() => NonQuery(c, "COMMIT"));
            T.Check(e.StartsWith("[08007]"), $"#248 B: COMMIT SQL in an API transaction gives 08007: {e}");
            string after = Err(op == "Commit" ? tx.Commit : tx.Rollback);
            T.Check(after.StartsWith("[08007]") && after.Contains("commit outcome unknown"),
                $"#248 B: {op}() after the lost COMMIT SQL gives 08007: {after}");
            T.Check(Err(tx.Dispose) == "OK", $"#248 B: Dispose() after the lost COMMIT SQL does not throw");
        }
        // Review of PR #279 (S2): a lost connection during "INSERT; COMMIT"
        // is 08007, and a later tx.Commit() does not claim a rollback.
        {
            using var f = new Nps { CommitMode = "drop" };
            using var c = Open(f);
            var tx = c.BeginTransaction();
            string e = Time(() => NonQuery(c, "INSERT INTO T VALUES (14); COMMIT"));
            T.Check(e.StartsWith("[08007]"), $"#248: a lost connection during 'INSERT; COMMIT' gives 08007: {e}");
            string after = Err(tx.Commit);
            T.Check(after.StartsWith("[08007]") && !after.Contains("rolled the transaction back"),
                $"#248: tx.Commit() after it gives 08007: {after}");
        }
        // Review of PR #279 (N5): a COMMIT that was never sent is not
        // "outcome unknown", even when the socket is closed.
        {
            using var f = new Nps();
            using var c = Open(f);
            var tx = c.BeginTransaction();
            NonQuery(c, "INSERT INTO T VALUES (15)");
            c.TxSendHook = sql => { if (sql == "COMMIT") { c.Wire.Dispose(); throw new IOException("closed before the send"); } };
            string e = Err(tx.Commit);
            c.TxSendHook = null;
            T.Check(e.StartsWith("[40000]") && !e.Contains("outcome unknown"), $"#248: a COMMIT never sent gives 40000, not 08007: {e}");
            T.Check(!f.Seen().Contains("COMMIT"), "#248: the COMMIT was not sent");
        }
        // A lost connection during a statement that is not a COMMIT keeps
        // its old error (not 08007).
        {
            using var f = new Nps();
            using var c = Open(f);
            NonQuery(c, "BEGIN");
            string e = Time(() => NonQuery(c, "DROPCONN"));
            T.Check(e.Contains("closed") && !e.StartsWith("[08007]"), $"#248: a lost connection outside COMMIT is not 08007: {e}");
        }
    }
}
