using System.Data;
using SmartAssociates.SmartWire;
using static Wire155;

// (#355 item 1) A failed external-table load inside a transaction. The client
// closes the session after the refused load, so the server rolls back. A later
// tx.Commit must fail and send no COMMIT. This is a guard: it passes on the
// current code. The issue asks for 25P02 instead of 40000; that choice needs an
// owner decision, so the code is unchanged.
internal static class Load355
{
    public static void Run()
    {
        using var f = new Nps();
        using var c = Open(f);
        var tx = c.BeginTransaction();
        T.Check(NonQuery(c, "INSERT INTO T VALUES (31)") == "1", "#355 1: insert in the transaction");
        string load = NonQuery(c, "LOADFAIL");
        T.Check(load.Contains("No such file") || load.Contains(Wire155.MissingLoadPath), $"#355 1: the failed load is an error: {load}");
        string commit = Err(tx.Commit);
        T.Check(commit.StartsWith("[40000]") && (commit.Contains("nothing was committed") || commit.Contains("not committed")), $"#355 1: Commit after a failed load fails and commits nothing: {commit}");
        T.Check(!f.Sql.Any(s => Nps.IsCommitText(s)), "#355 1: no COMMIT was sent after a failed load");
        T.Check(!f.Table.Contains(31), "#355 1: the insert is not committed");
    }
}
