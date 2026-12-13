using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using SmartAssociates.SmartWire;
using static Wire155;

// Batch B2: a scripted NPS for the bulk load. It answers the login, the
// identifier_case, CURRENT_SCHEMA and catalog 'columns' queries, CREATE and
// DROP TABLE, BEGIN, COMMIT and ROLLBACK, and the load INSERT. For the INSERT
// it sends the 'l' frame, reads the file bytes that the driver sends, parses
// them with the escape rules as NPS does ('\' escapes the next byte, an
// unescaped '|' ends a field, an unescaped LF ends a record, the unescaped
// field \N is NULL), checks each value against its column type, writes the
// .nzlog of the bad rows ('e' frame) and answers MAXERRORS as NPS 7.2 and
// 11.2 do (an error when the bad rows REACH the limit; 0 = no limit).
internal sealed class LoadNps : IDisposable
{
    internal sealed class Table
    {
        public string RelType = "TABLE";
        public List<(string Name, string Type)> Cols = new();
        public List<string?[]> Rows = new();
        public Table Copy() => new() { RelType = RelType, Cols = new(Cols), Rows = Rows.Select(r => (string?[])r.Clone()).ToList() };
    }

    private readonly TcpListener _l;
    public int Port => ((IPEndPoint)_l.LocalEndpoint).Port;
    public readonly List<string> Sql = new();
    public Dictionary<(string, string), Table> Tables = new();
    private Dictionary<(string, string), Table>? _snapshot;
    private bool _inTx, _failed;
    public string IdentifierCase = "UPPERCASE";
    public string Schema = "ADMIN";

    // ---- hooks --------------------------------------------------------------
    /// <summary>Ask for this path in the 'l' frame instead of the file of the SQL.</summary>
    public string? AskPath;
    /// <summary>Send no 'l' frame: the server "loads" without the file.</summary>
    public bool SkipLoadRequest;
    /// <summary>After the file, ask the client to write this unload path.</summary>
    public string? AskUnload;
    /// <summary>Send the log files to this directory instead of LOGDIR.</summary>
    public string? LogDirOverride;
    /// <summary>The count of the INSERT tag instead of the true count.</summary>
    public long? InsertedOverride;
    /// <summary>After the file: send this server error (with the log of the bad rows).</summary>
    public string? ErrorAfterLoad;
    /// <summary>Called when the file arrives, with the path that the SQL names (the file still exists).</summary>
    public Action<string>? OnFile;
    /// <summary>Called after the file is read and before the log frames.</summary>
    public Action? BeforeLog;
    /// <summary>After the file: wait for a cancel request (at most 10 s),
    /// then send the log frame and the cancel error, as NPS does.</summary>
    public bool WaitCancel;
    /// <summary>A statement with this text waits for a cancel request (at
    /// most 10 s), then fails with the cancel error, as NPS does.</summary>
    public string? StallSql;
    private readonly ManualResetEventSlim _cancel = new();
    public volatile int Cancels;

    // ---- what the fake saw -------------------------------------------------
    public byte[] LastFile = Array.Empty<byte>();
    public byte[] LastFrame = Array.Empty<byte>();
    public string? LastInsert, LastCreate;
    public int Committed;

    public LoadNps()
    {
        _l = new TcpListener(IPAddress.Loopback, 0);
        _l.Start();
        new Thread(Session) { IsBackground = true }.Start();
    }

    public void Dispose() => _l.Stop();

    public int Count { get { lock (Sql) return Sql.Count; } }
    public List<string> SeenAfter(int n) { lock (Sql) return Sql.Skip(n).ToList(); }

    public SmartWireConnection Open(string extra = "")
    {
        var c = new SmartWireConnection($"Host=127.0.0.1;Port={Port};Database=DB;Username=u;Password=p{extra}");
        c.Open();
        return c;
    }

    private static byte[] Rd(Stream s, int n)
    {
        var b = new byte[n];
        for (int o = 0; o < n;) { int r = s.Read(b, o, n - o); if (r <= 0) throw new EndOfStreamException(); o += r; }
        return b;
    }

    private static int I32(byte[] b) => (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];

    internal static byte[] RowDescN(params string[] names) =>
        Frame('T', Cat(new[] { new byte[] { (byte)(names.Length >> 8), (byte)names.Length } }
            .Concat(names.Select(n => Cat(Encoding.UTF8.GetBytes(n + "\0"), BE(25), new byte[] { 0, 0xFF }, BE(-1), new byte[] { 0 }))).ToArray()));

    internal static byte[] RowN(params string?[] values)
    {
        var bitmap = new byte[(values.Length + 7) / 8];
        var parts = new List<byte[]>();
        for (int i = 0; i < values.Length; i++)
        {
            if (values[i] is null) continue;
            bitmap[i / 8] |= (byte)(0x80 >> (i % 8));
            var b = Encoding.UTF8.GetBytes(values[i]!);
            parts.Add(Cat(BE(b.Length + 4), b));
        }
        return Frame('D', Cat(new[] { bitmap }.Concat(parts).ToArray()));
    }

    private static byte[] Err(string text) => Frame('E', Encoding.UTF8.GetBytes(text + "\n\0"));

    private void Session()
    {
        try
        {
            using var s = _l.AcceptSocket();
            using var ns = new NetworkStream(s, true);
            while (true)
            {
                var hdr = Rd(ns, 4);
                var body = Rd(ns, I32(hdr) - 4);
                if (((body[0] << 8) | body[1]) == 1000) break;
                ns.WriteByte((byte)'N');
            }
            ns.Write(Cat(new[] { (byte)'R' }, BE(0)));
            ns.Write(Cat(new[] { (byte)'K' }, new byte[8], BE(1), BE(2)));
            ns.Write(Cat(new[] { (byte)'Z' }, new byte[8]));
            ns.Flush();
            new Thread(CancelLoop) { IsBackground = true }.Start();
            while (true)
            {
                int t = ns.ReadByte();
                if (t < 0) return;
                Rd(ns, 4);
                var q = new List<byte>();
                int c;
                while ((c = ns.ReadByte()) > 0) q.Add((byte)c);
                if (c < 0) return;
                string sql = Encoding.UTF8.GetString(q.ToArray());
                lock (Sql) Sql.Add(sql);
                Answer(ns, sql);
                ns.Flush();
            }
        }
        catch (Exception) { /* the client closed */ }
    }

    private void CancelLoop()
    {
        try
        {
            while (true)
            {
                using var cs = _l.AcceptSocket();
                using var cns = new NetworkStream(cs, true);
                Rd(cns, 16);
                Cancels++;
                _cancel.Set();
            }
        }
        catch (Exception) { /* listener stopped */ }
    }

    private static string Unlit(string t) => t.Replace("''", "'");
    private static string Unident(string t) => t.Replace("\"\"", "\"");
    private static readonly Regex QName = new("^\"((?:[^\"]|\"\")*)\"\\.\"((?:[^\"]|\"\")*)\"");
    private static readonly Regex Defs = new("\"((?:[^\"]|\"\")*)\" ([A-Z][A-Z ]*(?:\\([0-9, ]+\\))?)");

    private void Fail(Stream ns, string text)
    {
        if (_inTx) _failed = true;
        ns.Write(Cat(Err(text), Z));
    }

    private void Answer(Stream ns, string sql)
    {
        string u = sql.Trim().ToUpperInvariant();
        if (u.StartsWith("SET ")) { ns.Write(Cat(Tag("SET VARIABLE"), Z)); return; }
        if (u == "SELECT VERSION()") { ns.Write(Cat(RowDescN("VERSION"), RowN("Release 11.2.1.10 [Build 1]"), Tag("SELECT"), Z)); return; }
        if (_failed && u is not ("ROLLBACK" or "COMMIT"))
        {
            ns.Write(Cat(Notice("NOTICE:  current transaction is aborted, queries ignored until end of transaction block"), Tag("*ABORT STATE*"), Z));
            return;
        }
        if (StallSql is not null && sql == StallSql)
        {
            _cancel.Wait(10000);
            _cancel.Reset();
            if (_inTx) _failed = true;
            ns.Write(Cat(Err("ERROR:  Query was cancelled."), Z));
            return;
        }
        if (u == "BEGIN") { _inTx = true; _snapshot = Tables.ToDictionary(kv => kv.Key, kv => kv.Value.Copy()); ns.Write(Cat(Tag("BEGIN"), Z)); return; }
        if (u == "COMMIT")
        {
            if (_failed && _snapshot is not null) Tables = _snapshot; else Committed++;
            _inTx = _failed = false; _snapshot = null;
            ns.Write(Cat(Tag("COMMIT"), Z));
            return;
        }
        if (u == "ROLLBACK")
        {
            if (_snapshot is not null) Tables = _snapshot;
            _inTx = _failed = false; _snapshot = null;
            ns.Write(Cat(Tag("ROLLBACK"), Z));
            return;
        }
        if (u == "SELECT IDENTIFIER_CASE") { ns.Write(Cat(RowDescN("IDENTIFIER_CASE"), RowN(IdentifierCase), Tag("SELECT"), Z)); return; }
        if (u == "SELECT CURRENT_SCHEMA") { ns.Write(Cat(RowDescN("CURRENT_SCHEMA"), RowN(Schema), Tag("SELECT"), Z)); return; }
        if (sql.Contains("_v_relation_column", StringComparison.OrdinalIgnoreCase))
        {
            var m = Regex.Match(sql, "schema = '((?:[^']|'')*)' AND name = '((?:[^']|'')*)'");
            var o = new List<byte[]> { RowDescN("DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME", "FORMAT_TYPE", "ATTNOTNULL", "COLDEFAULT", "DESCRIPTION", "ATTTYPID", "ATTCOLLENG") };
            var key = (Unlit(m.Groups[1].Value), Unlit(m.Groups[2].Value));
            if (Tables.TryGetValue(key, out var tb))
                for (int i = 0; i < tb.Cols.Count; i++)
                    o.Add(RowN("DB", key.Item1, key.Item2, tb.RelType, (i + 1).ToString(CultureInfo.InvariantCulture), tb.Cols[i].Name, tb.Cols[i].Type.ToLowerInvariant(), "f", null, null, "1", "0"));
            o.Add(Tag("SELECT"));
            o.Add(Z);
            ns.Write(Cat(o.ToArray()));
            return;
        }
        if (u.StartsWith("CREATE TABLE "))
        {
            LastCreate = sql;
            var m = QName.Match(sql["CREATE TABLE ".Length..]);
            var key = (Unident(m.Groups[1].Value), Unident(m.Groups[2].Value));
            if (Tables.ContainsKey(key)) { Fail(ns, $"ERROR:  CREATE TABLE: object \"{key.Item2}\" already exists."); return; }
            var tb = new Table();
            foreach (Match d in Defs.Matches(sql[(sql.IndexOf('(') + 1)..sql.LastIndexOf(')')]))
                tb.Cols.Add((Unident(d.Groups[1].Value), d.Groups[2].Value.Trim()));
            Tables[key] = tb;
            ns.Write(Cat(Tag("CREATE TABLE"), Z));
            return;
        }
        if (u.StartsWith("DROP TABLE "))
        {
            var m = QName.Match(sql["DROP TABLE ".Length..]);
            Tables.Remove((Unident(m.Groups[1].Value), Unident(m.Groups[2].Value)));
            ns.Write(Cat(Tag("DROP TABLE"), Z));
            return;
        }
        if (u.StartsWith("INSERT INTO ") && u.Contains(" FROM EXTERNAL "))
        {
            Insert(ns, sql);
            return;
        }
        ns.Write(Cat(Tag("OK"), Z));
    }

    private static List<List<byte[]?>> Parse(byte[] data)
    {
        var recs = new List<List<byte[]?>>();
        var fields = new List<byte[]?>();
        var buf = new List<byte>();
        var raw = new List<byte>();
        for (int i = 0; i < data.Length; i++)
        {
            byte b = data[i];
            if (b == (byte)'\\' && i + 1 < data.Length) { buf.Add(data[i + 1]); raw.Add(b); raw.Add(data[i + 1]); i++; continue; }
            if (b == (byte)'|' || b == (byte)'\n')
            {
                fields.Add(raw.Count == 2 && raw[0] == '\\' && raw[1] == 'N' ? null : buf.ToArray());
                buf.Clear(); raw.Clear();
                if (b == (byte)'\n') { recs.Add(fields); fields = new(); }
                continue;
            }
            buf.Add(b); raw.Add(b);
        }
        return recs;
    }

    private static string Decode(byte[] b, string type) =>
        type.StartsWith("VARCHAR") || type.StartsWith("CHAR") ? SmartAssociates.SmartWire.Protocol.Latin9.Decode(b)
        : type.StartsWith("VARBINARY") ? "0x" + Convert.ToHexString(b)
        : Encoding.UTF8.GetString(b);

    private static string? Check(string v, string type)
    {
        if (type is "BIGINT" or "INTEGER") return long.TryParse(v, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out _) ? null : $"bad integer, \"{v}\"";
        if (type.StartsWith("NUMERIC")) return decimal.TryParse(v, NumberStyles.Number, CultureInfo.InvariantCulture, out _) ? null : $"bad numeric, \"{v}\"";
        if (type == "DATE") return DateOnly.TryParseExact(v, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out _) ? null : $"bad date, \"{v}\"";
        if (type == "BOOLEAN") return v is "1" or "0" ? null : $"bad boolean, \"{v}\"";
        var len = Regex.Match(type, @"^N?VARCHAR\((\d+)\)$");
        if (len.Success && v.Length > int.Parse(len.Groups[1].Value, CultureInfo.InvariantCulture)) return "value too long";
        return null;
    }

    private void Insert(Stream ns, string sql)
    {
        LastInsert = sql;
        var q = QName.Match(sql["INSERT INTO ".Length..]);
        var key = (Unident(q.Groups[1].Value), Unident(q.Groups[2].Value));
        string file = Unlit(Regex.Match(sql, "FROM EXTERNAL '((?:[^']|'')*)'").Groups[1].Value);
        var me = Regex.Match(sql, @"MAXERRORS (\d+)");
        int maxErrors = me.Success ? int.Parse(me.Groups[1].Value, CultureInfo.InvariantCulture) : 0;
        string logDir = LogDirOverride ?? Unlit(Regex.Match(sql, "LOGDIR '((?:[^']|'')*)'").Groups[1].Value);
        int ext = sql.IndexOf(" FROM EXTERNAL ", StringComparison.Ordinal);
        int open = sql.IndexOf('(', ext);
        int close = sql.IndexOf(") USING (", ext, StringComparison.Ordinal);
        var types = Defs.Matches(sql[(open + 1)..close]).Select(d => d.Groups[2].Value.Trim()).ToList();
        if (!Tables.TryGetValue(key, out var tb)) { Fail(ns, $"ERROR:  relation does not exist {key.Item1}.{key.Item2}"); return; }
        if (SkipLoadRequest)
        {
            ns.Write(Cat(Tag($"INSERT 0 {InsertedOverride ?? 0}"), Z));
            return;
        }
        OnFile?.Invoke(file);
        ns.Write(LoadRequest(AskPath ?? file));
        ns.Flush();
        Rd(ns, 4); // the client version
        var data = new List<byte>();
        while (true)
        {
            int st = I32(Rd(ns, 4));
            if (st == 1) { int n = I32(Rd(ns, 4)); data.AddRange(Rd(ns, n)); }
            else if (st == 3) break;
            else
            {
                // EXTAB_SOCK_ERROR: NPS reads exactly 8 more bytes, then
                // answers 'x', 'E' and 'Z' (#292).
                LastFrame = Cat(BE(st), Rd(ns, 8));
                if (_inTx) _failed = true;
                ns.Write(Cat(ParserAbortB2.ParserAbort, Err("ERROR:  Transaction rolled back by client"), Z));
                return;
            }
        }
        LastFile = data.ToArray();
        if (AskUnload is not null)
        {
            ns.Write(UnloadFrames(AskUnload, "secret"));
            ns.Flush();
            Rd(ns, 4); // the client acks 'u'
        }
        var recs = Parse(LastFile);
        var good = new List<string?[]>();
        var log = new StringBuilder("Found bad records\n\n");
        int bad = 0;
        for (int r = 0; r < recs.Count; r++)
        {
            var vals = recs[r].Select((f, i) => f is null ? null : Decode(f, i < types.Count ? types[i] : "TEXT")).ToArray();
            string? why = null;
            int col = 0;
            for (int i = 0; i < vals.Length && why is null; i++)
            {
                col = i + 1;
                if (vals[i] is { } v) why = Check(v, i < types.Count ? types[i] : "TEXT");
            }
            if (why is null) { good.Add(vals); continue; }
            bad++;
            log.Append(CultureInfo.InvariantCulture, $"{bad}: {r + 1}(0) [{col}, {types[col - 1]}] {why}\n");
        }
        string logName = key.Item2;
        BeforeLog?.Invoke();
        if (WaitCancel)
        {
            _cancel.Wait(10000);
            if (_inTx) _failed = true;
            ns.Write(Cat(ParserAbortB2.LogFrames(logDir, logName, 1, log.ToString()), Err("ERROR:  Query was cancelled."), Z));
            return;
        }
        if (ErrorAfterLoad is not null)
        {
            if (_inTx) _failed = true;
            ns.Write(Cat(ParserAbortB2.LogFrames(logDir, logName, 1, log.ToString()), Err(ErrorAfterLoad), Z));
            return;
        }
        if (maxErrors > 0 && bad >= maxErrors)
        {
            if (_inTx) _failed = true;
            ns.Write(Cat(ParserAbortB2.ParserAbort, ParserAbortB2.LogFrames(logDir, logName, 1, log.ToString()),
                Err("ERROR:  External Table : count of bad input rows reached maxerrors limit"), Z));
            return;
        }
        tb.Rows.AddRange(good);
        if (!_inTx) Committed++;
        var o = new List<byte[]>();
        if (bad > 0 || LogDirOverride is not null) o.Add(ParserAbortB2.LogFrames(logDir, logName, 1, log.ToString()));
        o.Add(Tag($"INSERT 0 {InsertedOverride ?? good.Count}"));
        o.Add(Z);
        ns.Write(Cat(o.ToArray()));
    }
}

/// <summary>A private temporary root for the load tests. The driver makes
/// its work directories with Path.GetTempPath(); the tests of other drivers
/// look for leftover smartwire-load-* directories in the shared temporary
/// directory at the same time. This class points TMPDIR (Unix) or TMP and
/// TEMP (Windows) at a new private directory, and at the end checks that
/// the load left nothing in it, then puts the old values back.</summary>
internal sealed class PrivateTemp : IDisposable
{
    private static readonly string[] Vars = OperatingSystem.IsWindows() ? new[] { "TMP", "TEMP" } : new[] { "TMPDIR" };
    private readonly string?[] _old;
    private readonly string _group;
    public readonly string Root;

    public PrivateTemp(string group)
    {
        _group = group;
        Root = Path.GetFullPath(Directory.CreateTempSubdirectory("dnb2-tmp-").FullName);
        _old = Vars.Select(Environment.GetEnvironmentVariable).ToArray();
        foreach (var v in Vars) Environment.SetEnvironmentVariable(v, Root);
        T.Check(Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar) == Root.TrimEnd(Path.DirectorySeparatorChar),
            $"{group}: the private temporary root is in use: {Path.GetTempPath()}");
    }

    public void Dispose()
    {
        for (int i = 0; i < Vars.Length; i++) Environment.SetEnvironmentVariable(Vars[i], _old[i]);
        var left = Directory.EnumerateFileSystemEntries(Root).Select(Path.GetFileName).ToList();
        T.Check(left.Count == 0, $"{_group}: the tests leave nothing in the private temporary root: {string.Join(", ", left)}");
        try { Directory.Delete(Root, true); }
        catch (Exception e) { Console.Error.WriteLine($"{_group}: WARNING - cannot remove {Root}: {e.Message}"); }
    }
}
