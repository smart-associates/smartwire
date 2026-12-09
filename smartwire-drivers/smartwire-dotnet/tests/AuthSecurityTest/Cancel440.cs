using System.Data;
using SmartAssociates.SmartWire;

// (#440) On NPS 11.2 a cancelled statement ends with "Transaction rolled
// back by client". The driver did not know this text, so a CommandTimeout
// and a Cancel() read as a plain rollback. And a Transaction of another
// connection was ignored: the command ran outside it.
internal static class Cancel440
{
    public static void Run()
    {
        const string Nps11 = "ERROR:  Transaction rolled back by client";
        // CommandTimeout
        {
            using var f = new Wire155.Nps { LateCancelMs = 0, CancelText = Nps11 };
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "LONG";
            cmd.CommandTimeout = 1;
            string e = Wire155.Err(() => cmd.ExecuteNonQuery());
            T.Check(e.Contains("query timeout expired") && e.Contains("Transaction rolled back by client"), "#440 an 11.2 timeout says the timeout expired: " + e);
            T.Check(c.State == ConnectionState.Open && Wire155.Scalar(c, "SELECT 42") == "42", "#440 the connection stays usable after the timeout");
        }
        // Cancel()
        {
            using var f = new Wire155.Nps { LateCancelMs = 0, CancelText = Nps11 };
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "LONG";
            var run = Task.Run(() => Wire155.Err(() => cmd.ExecuteNonQuery()));
            Thread.Sleep(500);
            cmd.Cancel();
            string e = run.Wait(10000) ? run.Result : "BAD hang";
            T.Check(e.Contains("statement cancelled") && e.Contains("Cancel()"), "#440 an 11.2 Cancel() says the statement was cancelled: " + e);
        }
        // Control: the same text without a cancel stays itself (a failed load).
        {
            using var f = new Wire155.Nps();
            using var c = Wire155.Open(f);
            using var cmd = c.CreateCommand();
            cmd.CommandText = "LOADFAIL";
            cmd.CommandTimeout = 30;
            string e = Wire155.Err(() => cmd.ExecuteNonQuery());
            T.Check(e.Contains("Transaction rolled back by client") && !e.Contains("timeout") && !e.Contains("cancelled"), "#440 control: a rollback with no cancel is not a timeout: " + e);
        }
        // A transaction of another connection.
        {
            using var f1 = new Wire155.Nps();
            using var f2 = new Wire155.Nps();
            using var c1 = Wire155.Open(f1);
            using var c2 = Wire155.Open(f2);
            var tx = c2.BeginTransaction();
            using var cmd = c1.CreateCommand();
            cmd.CommandText = "SELECT 1";
            cmd.Transaction = tx;
            int before = f1.Count;
            string e = Wire155.Err(() => cmd.ExecuteScalar());
            T.Check(e.StartsWith("IOE") && e.Contains("another connection"), "#440 a foreign transaction is refused: " + e);
            T.Check(f1.Count == before, "#440 the refused command sent nothing");
            using var ok = c2.CreateCommand();
            ok.CommandText = "SELECT 1";
            ok.Transaction = tx;
            T.Check(Wire155.Err(() => ok.ExecuteScalar()) == "OK", "#440 the own transaction works");
            tx.Rollback();
        }
    }
}
