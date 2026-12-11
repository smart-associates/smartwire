using System.Data;
using System.Text;
using SmartAssociates.SmartWire;
using SmartAssociates.SmartWire.Protocol;
using static Wire155;

// #995: NCHAR, NVARCHAR, JSON and text-format ('D') values are UTF-8. The
// decoder put U+FFFD in place of invalid bytes and gave no error, so a wrong
// value read as data. Now an invalid value fails the statement with SQLSTATE
// 22021 and the column name, after the answer is read to its end, so the
// connection stays in step (the rule of #949 and of the Rust driver, PR #993).
internal static class Utf995
{
    private const int NZ_NCHAR = 25, NZ_NVARCHAR = 26, NZ_JSON = 30, NZ_JSONB = 31;
    private static readonly byte[] BadUtf8 = { 0x61, 0xC3, 0x28, 0x62 };

    private static byte[] Be32(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };

    /// <summary>An 'X' body with one varying field (as Enc949).</summary>
    private static byte[] Desc(int type, int size)
    {
        var l = new[] { 1, 0, 0, 0, 0, 1, 4, 64, 1, type, size, size, 0, 0, 0, 0, 0, 0 };
        return l.SelectMany(Be32).ToArray();
    }

    /// <summary>A 'Y' body with one varying value.</summary>
    private static byte[] Tuple(byte[] value)
    {
        var rec = new List<byte>(new byte[4]);
        int n = value.Length + 2;
        rec.Add((byte)n); rec.Add((byte)(n >> 8)); rec.AddRange(value);
        if (n % 2 == 1) rec.Add(0);
        return Be32(rec.Count).Concat(rec).ToArray();
    }

    private static string Decode(int type, int size, byte[] value)
    {
        try { return DbosDesc.Parse(Desc(type, size), CharVarcharEncoding.Latin9).DecodeTuple(Tuple(value), 1)[0] ?? "<NULL>"; }
        catch (Exception e) { return "ERR " + e.GetType().Name + ": " + e.Message; }
    }

    /// <summary>A one-column table scan of the given type, one 'Y' per value.</summary>
    private static byte[] Scan(int type, int oid, params byte[][] values) => Cat(
        new[] { RowDesc("N", oid), Frame('X', Desc(type, 16)) }
        .Concat(values.Select(v => Frame('Y', Tuple(v))))
        .Append(Tag("SELECT")).ToArray());

    /// <summary>A text-format answer: one 'D' row per value.</summary>
    private static byte[] TextRows(params byte[][] values) => Cat(
        new[] { RowDesc("T", 25) }
        .Concat(values.Select(v => Frame('D', Cat(new byte[] { 0x80 }, BE(v.Length + 4), v))))
        .Append(Tag("SELECT")).ToArray());

    private static (List<string?> Rows, string Error) ReadAll(SmartWireConnection c, string sql)
    {
        var rows = new List<string?>();
        string err = "OK";
        try
        {
            using var cmd = c.CreateCommand();
            cmd.CommandText = sql;
            using var r = cmd.ExecuteReader();
            while (r.Read()) rows.Add(r.IsDBNull(0) ? null : r.GetString(0));
        }
        catch (SmartWireException e) { err = (e.SqlState is null ? "" : $"[{e.SqlState}] ") + e.Message; }
        catch (Exception e) { err = $"BAD {e.GetType().Name}: {e.Message}"; }
        return (rows, err);
    }

    public static void Run()
    {
        // 1. The decoder: valid UTF-8 reads unchanged; invalid UTF-8 is an
        // error, never U+FFFD.
        const string valid = "€uro Š ž œ Ÿ café ż";
        foreach (var type in new[] { NZ_NVARCHAR, NZ_JSON, NZ_JSONB })
        {
            string ok = Decode(type, 64, Encoding.UTF8.GetBytes(valid));
            T.Check(ok == valid, $"#995 valid UTF-8 (type {type}) reads unchanged: [{ok}]");
            string bad = Decode(type, 64, BadUtf8);
            T.Check(bad.StartsWith("ERR CharDecodeException") && bad.Contains("not valid UTF-8") && !bad.Contains('�'),
                $"#995 invalid UTF-8 (type {type}) is an error: [{bad}]");
        }
        string nc = Decode(NZ_NCHAR, 6, BadUtf8);
        T.Check(nc.StartsWith("ERR CharDecodeException") && nc.Contains("not valid UTF-8"), $"#995 invalid UTF-8 in NCHAR is an error: [{nc}]");
        string ncOk = Decode(NZ_NCHAR, 6, Encoding.UTF8.GetBytes("ż€"));
        T.Check(ncOk == "ż€    ", $"#995 valid NCHAR(6) keeps its padding: [{ncOk}]");

        // 2. Through the wire: a dbos scan and a text-format row. The error
        // has SQLSTATE 22021 and the column; the connection stays in step.
        using var f = new Nps();
        var good = Encoding.UTF8.GetBytes("ok");
        f.Extra = st => st switch
        {
            "NVARCHAR" => Scan(NZ_NVARCHAR, 2530, good, BadUtf8, good),
            "NCHAR" => Scan(NZ_NCHAR, 2522, BadUtf8),
            "JSON" => Scan(NZ_JSON, 25, good, BadUtf8),
            "TEXTROW" => TextRows(good, BadUtf8, good),
            "TEXTOK" => TextRows(Encoding.UTF8.GetBytes(valid)),
            _ => null,
        };
        using var c = Open(f);
        foreach (var (sql, col) in new[] { ("NVARCHAR", "column 1 (N)"), ("NCHAR", "column 1 (N)"), ("JSON", "column 1 (N)"), ("TEXTROW", "column 1 (T)") })
        {
            var (rows, err) = ReadAll(c, sql);
            T.Check(err.StartsWith("[22021]") && err.Contains(col) && err.Contains("not valid UTF-8"), $"#995 {sql}: a clear error with the column: {err}");
            T.Check(rows.All(r => r == "ok"), $"#995 {sql}: no row holds a replacement character: [{string.Join("|", rows)}]");
            T.Check(c.State == ConnectionState.Open, $"#995 {sql}: the connection stays open: {c.State}");
            T.Check(Scalar(c, "SELECT 42") == "42", $"#995 {sql}: the next statement reads its own answer");
        }
        // The buffered path (no data reader) and ExecuteScalar.
        string q = Err(() => c.Wire.Query("TEXTROW"));
        T.Check(q.StartsWith("[22021]") && q.Contains("not valid UTF-8"), $"#995 buffered text row: {q}");
        string sc = Scalar(c, "NVARCHAR");
        T.Check(sc.Contains("not valid UTF-8") && !sc.Contains('�'), $"#995 ExecuteScalar: {sc}");
        T.Check(Scalar(c, "SELECT 43") == "43", "#995 after the buffered error the connection is in step");
        var (okRows, okErr) = ReadAll(c, "TEXTOK");
        T.Check(okErr == "OK" && okRows.Count == 1 && okRows[0] == valid, $"#995 a valid text row reads unchanged: {okErr} [{string.Join("|", okRows)}]");
        T.Check(!f.SawEof, "#995 the driver never closed the socket");
        Transactions();
        Unread();
    }

    /// <summary>Coordinator rule: a decode error is a client-side read
    /// error. It does not mark the transaction failed: the next command and
    /// Commit work. A server error that comes with it is kept.</summary>
    private static void Transactions()
    {
        using var f = new Nps();
        var good = Encoding.UTF8.GetBytes("ok");
        f.Extra = st => st switch
        {
            "NVARCHAR" => Scan(NZ_NVARCHAR, 2530, good, BadUtf8),
            "TEXTROW" => TextRows(BadUtf8),
            "BADTHENERR" => Cat(RowDesc("T", 25), Frame('D', Cat(new byte[] { 0x80 }, BE(BadUtf8.Length + 4), BadUtf8)),
                Frame('E', Encoding.UTF8.GetBytes("ERROR:  later failure\n\0"))),
            _ => null,
        };
        using var c = Open(f);
        foreach (var sql in new[] { "NVARCHAR", "TEXTROW" })
        {
            int before = f.Table.Count;
            using (var tx = c.BeginTransaction())
            {
                var (_, err) = ReadAll(c, sql);
                T.Check(err.StartsWith("[22021]"), $"#995 {sql} in a transaction: {err}");
                string sc = Scalar(c, sql);
                T.Check(sc.Contains("not valid UTF-8"), $"#995 {sql} ExecuteScalar in a transaction: {sc}");
                T.Check(c.InTransaction, $"#995 {sql}: the transaction stays open");
                string ins = Err(() => { using var cmd = c.CreateCommand(); cmd.CommandText = "INSERT INTO T VALUES (1)"; cmd.ExecuteNonQuery(); });
                T.Check(ins == "OK", $"#995 {sql}: the next command in the transaction works (no 25P02): {ins}");
                string commit = Err(tx.Commit);
                T.Check(commit == "OK", $"#995 {sql}: Commit works after the decode error: {commit}");
            }
            T.Check(f.Table.Count == before + 1, $"#995 {sql}: the transaction committed its row: {f.Table.Count - before}");
        }
        // A server error after the decode error: the server error is kept,
        // and the transaction is failed, as for any server error.
        using (var tx = c.BeginTransaction())
        {
            var (_, both) = ReadAll(c, "BADTHENERR");
            T.Check(both.Contains("later failure") && both.Contains("not valid UTF-8"), $"#995 the server error is kept: {both}");
            string next = Err(() => { using var cmd = c.CreateCommand(); cmd.CommandText = "INSERT INTO T VALUES (1)"; cmd.ExecuteNonQuery(); });
            T.Check(next.StartsWith("[25P02]"), $"#995 after a server error the transaction is failed: {next}");
            tx.Rollback();
        }
        T.Check(Scalar(c, "SELECT 45") == "45", "#995 after the rollback the connection is in step");
    }

    /// <summary>Coordinator rule: a row that the caller never read (the
    /// reader was closed first, or NextResult skipped it) does not throw.</summary>
    private static void Unread()
    {
        using var f = new Nps();
        var good = Encoding.UTF8.GetBytes("ok");
        var goods = Enumerable.Repeat(good, 3).ToArray();
        f.Extra = st => st switch
        {
            "SCANLATE" => Scan(NZ_NVARCHAR, 2530, goods.Append(BadUtf8).Append(good).ToArray()),
            "TEXTLATE" => TextRows(goods.Append(BadUtf8).ToArray()),
            "TWOSETS" => Cat(TextRows(BadUtf8)[..^Tag("SELECT").Length], Tag("SELECT"), RowDesc("S", 23), Row("7"), Tag("SELECT")),
            "LATEERR" => Cat(RowDesc("T", 25), Frame('D', Cat(new byte[] { 0x80 }, BE(2 + 4), good)),
                Frame('D', Cat(new byte[] { 0x80 }, BE(BadUtf8.Length + 4), BadUtf8)),
                Frame('E', Encoding.UTF8.GetBytes("ERROR:  later failure\n\0"))),
            _ => null,
        };
        using var c = Open(f);
        using (var tx = c.BeginTransaction())
        {
            foreach (var sql in new[] { "SCANLATE", "TEXTLATE" })
            {
                // Close after the first row: the bad row is never read.
                string close = Err(() =>
                {
                    using var cmd = c.CreateCommand();
                    cmd.CommandText = sql;
                    var r = cmd.ExecuteReader();
                    T.Check(r.Read() && r.GetString(0) == "ok", $"#995 {sql}: the first row reads");
                    Thread.Sleep(200); // the producer decodes the bad row ahead
                    r.Close();
                });
                T.Check(close == "OK", $"#995 {sql}: Close before the bad row does not throw: {close}");
                // Dispose before the bad row: no throw and no WARNING.
                var oldErr = Console.Error;
                var sw = new StringWriter();
                Console.SetError(sw);
                string disp;
                try
                {
                    disp = Err(() =>
                    {
                        using var cmd = c.CreateCommand();
                        cmd.CommandText = sql;
                        using var r = cmd.ExecuteReader();
                        r.Read();
                        Thread.Sleep(200);
                    });
                }
                finally { Console.SetError(oldErr); }
                T.Check(disp == "OK" && !sw.ToString().Contains("UTF-8"), $"#995 {sql}: Dispose before the bad row is quiet: {disp} [{sw}]");
            }
            // NextResult skips the set with the bad row; the next set reads.
            string skip = Err(() =>
            {
                using var cmd = c.CreateCommand();
                cmd.CommandText = "TWOSETS";
                using var r = cmd.ExecuteReader();
                T.Check(r.NextResult() && r.Read() && r.GetInt32(0) == 7, "#995 TWOSETS: the second set reads");
                T.Check(!r.Read() && !r.NextResult(), "#995 TWOSETS: the end");
            });
            T.Check(skip == "OK", $"#995 TWOSETS: a skipped bad row does not throw: {skip}");
            // A server error in the unread rest is still thrown at Close.
            string late = Err(() =>
            {
                using var cmd = c.CreateCommand();
                cmd.CommandText = "LATEERR";
                var r = cmd.ExecuteReader();
                r.Read();
                Thread.Sleep(200);
                r.Close();
            });
            T.Check(late.Contains("later failure"), $"#995 LATEERR: a server error is thrown at Close: {late}");
            tx.Rollback();
        }
        // Outside the transaction, the connection still works and the reads
        // that end at the bad row still fail.
        var (_, err) = ReadAll(c, "TEXTLATE");
        T.Check(err.StartsWith("[22021]"), $"#995 TEXTLATE read to the end: {err}");
        T.Check(Scalar(c, "SELECT 46") == "46", "#995 the connection is in step");
    }
}
