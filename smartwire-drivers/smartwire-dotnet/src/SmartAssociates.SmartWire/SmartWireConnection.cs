using System.Data;
using System.Data.Common;
using SmartAssociates.SmartWire.Protocol;

namespace SmartAssociates.SmartWire;

/// <summary>
/// ADO.NET connection to an IBM Netezza (NPS) appliance, pure .NET — no
/// ODBC, no native libraries.
///
/// Connection string keys (case-insensitive):
/// <c>Host</c>, <c>Port</c> (default 5480), <c>Database</c>,
/// <c>Username</c>/<c>User</c>, <c>Password</c>,
/// <c>SecurityLevel</c> (0 prefer unsecured [default], 1 only unsecured,
/// 2 prefer TLS, 3 only TLS).
///
/// Kerberos: triggers automatically the moment the appliance's hba rule asks
/// for it (auth code KRB5=2 or GSS=7 — see WireProtocol.DoGssApiAuth) — no
/// connection-string flag needed. Default is the ambient credential (OS
/// ticket cache on Linux via kinit, the logged-in user's SSPI credentials on
/// Windows) — the "log in as your Windows user" experience, zero config.
/// For unattended/service-account use, supply an explicit principal via
/// <c>KerberosUsername</c>/<c>KerberosPassword</c> (optionally
/// <c>KerberosDomain</c> = the realm, if not implied by the username).
/// Set <c>Kerberos=true</c> to require Kerberos: the connection then fails
/// if the server answers AUTH_OK without a completed, mutually authenticated
/// Kerberos exchange, and also if the server sends no AP-REP (#42, #96).
/// Only <c>Kerberos=true</c> refuses an AUTH_OK without an AP-REP. NPS 7.2
/// and 11.2 never send an AP-REP to .NET, so <c>Kerberos=true</c> makes those
/// connections fail. <c>KerberosUsername</c> alone does not refuse an AUTH_OK
/// without an AP-REP: the driver writes a warning to stderr and continues, and
/// the server identity is then not verified. <c>KerberosUsername</c> alone
/// does refuse a password auth code and a bare AUTH_OK with no Kerberos
/// exchange at all.
/// The SPN (<c>netezza/&lt;host&gt;@&lt;REALM&gt;</c>) is always derived from
/// <c>Host</c> — never a separate connection-string property.
///
/// Session settings (#102, docs/session-settings.md): keys
/// <c>Session.&lt;name&gt;</c> (for example <c>Session.time_zone=Europe/Warsaw</c>)
/// win over the environment (<c>SMARTWIRE_SESSION_&lt;NAME&gt;</c>), the user
/// file and the machine file. The names and their checks come from the
/// catalog session-settings.json. A value cannot contain ';', because ';'
/// separates the connection string keys. <c>Session.query_timeout</c> is
/// enforced by the client (see <see cref="SmartWireCommand.CommandTimeout"/>).
///
/// Example:
/// <code>
/// using var conn = new SmartWireConnection(
///     "Host=nps-host;Database=DEVELOPMENT;Username=admin;Password=secret");
/// conn.Open();
/// using var cmd = conn.CreateCommand();
/// cmd.CommandText = "SELECT id, name FROM customers WHERE name = @name";
/// cmd.Parameters.Add(new SmartWireParameter("@name", "O'Brien"));
/// using var rdr = cmd.ExecuteReader();
/// while (rdr.Read()) Console.WriteLine($"{rdr.GetInt32(0)} {rdr.GetString(1)}");
/// </code>
///
/// Transactions (#155): outside a transaction each statement commits on
/// its own (auto-commit). <see cref="DbConnection.BeginTransaction()"/> opens
/// a real transaction (BEGIN); Commit and Rollback end it, and the
/// connection can run any number of transactions, one at a time. Explicit
/// BEGIN / COMMIT / ROLLBACK SQL works too. NPS sends no transaction status,
/// so the connection follows the command tags. After a failed statement in a
/// transaction, every statement except ROLLBACK fails with SQLSTATE 25P02
/// and is not sent, and a COMMIT (API or SQL) sends ROLLBACK and fails with
/// SQLSTATE 40000. NPS runs every transaction as SERIALIZABLE.
///
/// Notices (#155): the server's NOTICE messages of the last statement (the
/// EXPLAIN plan, a SHOW answer, GROOM progress) are in <see cref="Notices"/>
/// and <see cref="SmartWireCommand.Notices"/>, and each statement that has
/// notices raises <see cref="InfoMessage"/>.
/// </summary>
public sealed class SmartWireConnection : DbConnection
{
    internal WireProtocol Wire { get; } = new();

    /// <summary>Which Kerberos auth code the appliance negotiated on this
    /// connection (2 = legacy KRB5 sendauth, 7 = GSS-API), or null if the
    /// connection authenticated via password/MD5/SHA-256 instead. Exposed
    /// mainly for diagnostics/tests — normal callers never need to check it,
    /// since Kerberos triggers automatically either way.</summary>
    public int? LastKerberosAuthCode => Wire.LastKerberosAuthCode;
    private string _connectionString = "";
    private ConnectionState _state = ConnectionState.Closed;

    public SmartWireConnection() { }
    public SmartWireConnection(string connectionString) => ConnectionString = connectionString;

    [System.Diagnostics.CodeAnalysis.AllowNull]
    public override string ConnectionString
    {
        get => _connectionString;
        set => _connectionString = value ?? "";
    }

    public override string Database => Wire.Database;
    public override string DataSource => Wire.Host;
    /// <summary>The server's version() text, read once at Open (#155: so it
    /// works also in a failed transaction).</summary>
    public override string ServerVersion
    {
        get
        {
            if (_serverVersion is not null) return _serverVersion;
            var r = Tracked("SELECT version()", Wire.Query);
            if (r is not { Rows.Count: > 0 }) throw new SmartWireException("version() returned nothing");
            return _serverVersion = r.Rows[0][0] ?? "";
        }
    }
    private string? _serverVersion;
    // (#29) the server can end the session (a load error), so ask the wire too
    public override ConnectionState State => _state == ConnectionState.Open && !Wire.IsOpen ? ConnectionState.Closed : _state;

    public override void Open()
    {
        if (State == ConnectionState.Open) return;
        var p = Parse(_connectionString);
        try
        {
            // #42: explicit Kerberos requirement for ticket-cache-only callers.
            var krb = p.GetValueOrDefault("kerberos");
            Wire.RequireKerberos = krb switch
            {
                null or "" => false,
                _ when krb.Equals("true", StringComparison.OrdinalIgnoreCase) => true,
                _ when krb.Equals("false", StringComparison.OrdinalIgnoreCase) => false,
                _ => throw new SmartWireException($"connection string: Kerberos must be true or false, got '{krb}'"),
            };
            // #107: REMOTESOURCE 'jdbc'/'dotnet' -> 'odbc' (default true), because
            // the driver announces ODBC. false sends the SQL as written.
            var rsr = p.GetValueOrDefault("remotesourcerewrite");
            Wire.RemoteSourceRewrite = rsr switch
            {
                null or "" => true,
                _ when rsr.Equals("true", StringComparison.OrdinalIgnoreCase) => true,
                _ when rsr.Equals("false", StringComparison.OrdinalIgnoreCase) => false,
                _ => throw new SmartWireException($"connection string: RemoteSourceRewrite must be true or false, got '{rsr}'"),
            };
            // #134: refuse a TLS session without forward secrecy, and refuse
            // a cleartext session too (the key demands TLS).
            var rfs = p.GetValueOrDefault("requireforwardsecrecy");
            Wire.RequireForwardSecrecy = rfs switch
            {
                null or "" => false,
                _ when rfs.Equals("true", StringComparison.OrdinalIgnoreCase) => true,
                _ when rfs.Equals("false", StringComparison.OrdinalIgnoreCase) => false,
                _ => throw new SmartWireException($"connection string: RequireForwardSecrecy must be true or false, got '{rfs}'"),
            };
            string host = p.GetValueOrDefault("host") ?? throw new SmartWireException("connection string: Host is required");
            int port = int.Parse(p.GetValueOrDefault("port") ?? "5480");
            string database = p.GetValueOrDefault("database") ?? throw new SmartWireException("connection string: Database is required");
            // #102: resolve and check every session setting BEFORE the socket
            // opens, so a configuration error costs no connection.
            var session = SessionSettings.Resolve(host, port, database, p);
            Wire.Connect(
                host,
                port,
                database,
                p.GetValueOrDefault("username") ?? p.GetValueOrDefault("user")
                    ?? throw new SmartWireException("connection string: Username is required"),
                p.GetValueOrDefault("password"),   // #119: null when absent, refused if the server asks for one
                int.Parse(p.GetValueOrDefault("securitylevel") ?? "0"),
                p.GetValueOrDefault("kerberosusername"),
                p.GetValueOrDefault("kerberospassword"),
                p.GetValueOrDefault("kerberosdomain"),
                p.GetValueOrDefault("sslverify"),
                p.GetValueOrDefault("sslrootcert"));
            // GH #5: external-table local path allowlist. Unset = unchanged.
            Wire.LocalDataDir = p.GetValueOrDefault("localdatadir");
            ApplySession(session);
            // #155: read once here, so ServerVersion works in a failed transaction.
            // A reply with no row leaves it null; ServerVersion then asks again.
            // The connection is Open only after this succeeds.
            try
            {
                var v = Tracked("SELECT version()", Wire.Query);
                _serverVersion = v is { Rows.Count: > 0 } ? v.Rows[0][0] ?? "" : null;
            }
            catch
            {
                Close();
                throw;
            }
            _state = ConnectionState.Open;
        }
        catch (Exception e) when (e is not SmartWireException)
        {
            throw new SmartWireException($"connect failed: {e.Message}", e);
        }
    }

    /// <summary>The session query_timeout in seconds (0 = no limit): the
    /// default <see cref="SmartWireCommand.CommandTimeout"/> of every command
    /// on this connection (#102).</summary>
    public int SessionQueryTimeout { get; private set; }
    internal string? SessionQueryTimeoutSource { get; private set; }

    /// <summary>Optional debug sink. When set, the driver writes one line per
    /// applied session setting, with its source and value (#102).</summary>
    public static Action<string>? DebugLog
    {
        get => SessionSettings.Debug;
        set => SessionSettings.Debug = value;
    }

    /// <summary>#102: run the active SET rows in rule_order, one statement
    /// each. A failure closes the connection; a failed statement is never
    /// skipped. No setting = no extra round trip.</summary>
    private void ApplySession(ResolvedSession session)
    {
        SessionQueryTimeout = session.QueryTimeout;
        SessionQueryTimeoutSource = session.QueryTimeoutSource;
        if (session.QueryTimeoutSource is not null)
            SessionSettings.Debug?.Invoke($"session setting query_timeout = {session.QueryTimeout} (client side, from {session.QueryTimeoutSource})");
        foreach (var v in session.SetRows)
        {
            try { Wire.Query(v.Sql!); }
            catch (SmartWireException e)
            {
                Close();
                throw new SmartWireException(
                    $"session setting '{v.Row.Name}' failed: {e.Message} (from {v.Source}); the connection is closed", e);
            }
            SessionSettings.Debug?.Invoke($"session setting {v.Row.Name} = {v.Literal} (from {v.Source})");
        }
    }

    public override void Close()
    {
        // F2 addendum 4: a statement on another thread is cancelled and
        // drained first; the socket is never closed under it at once.
        Wire.CloseAfterDrain();
        _state = ConnectionState.Closed;
        // The server rolls back an open transaction when the session ends.
        WireClosed();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) Close();
        base.Dispose(disposing);
    }

    protected override DbCommand CreateDbCommand() => new SmartWireCommand(this);

    /// <summary>A command on this connection, typed, so that
    /// <see cref="SmartWireCommand.Notices"/> is in reach (#155).</summary>
    public new SmartWireCommand CreateCommand() => new SmartWireCommand(this);

    /// <summary>Parse "Key=Value;Key=Value" into a case-insensitive map.</summary>
    private static Dictionary<string, string> Parse(string cs)
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var part in cs.Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = part.IndexOf('=');
            if (eq <= 0) continue;
            string key = part[..eq].Trim().ToLowerInvariant();
            // #102 9.2: a session setting given twice is an error, never last-wins
            if (key.StartsWith("session.", StringComparison.Ordinal) && map.ContainsKey(key))
                throw new SmartWireException(
                    $"session setting '{part[..eq].Trim()["session.".Length..]}' is given twice in the connection string (as '{key}' and '{key}')");
            map[key] = part[(eq + 1)..].Trim();
        }
        return map;
    }

    // ---- not supported in this increment (honest throws) -------------------
    public override void ChangeDatabase(string databaseName)
        => throw new NotSupportedException("netezza: ChangeDatabase not supported — open a new connection");

    // ---- #155: notices --------------------------------------------------------

    private IReadOnlyList<string> _notices = Array.Empty<string>();

    /// <summary>The NOTICE texts of the last statement on this connection
    /// (at most 100; the oldest are dropped).</summary>
    public IReadOnlyList<string> Notices => _notices;

    /// <summary>Raised after each statement that got NOTICE messages, also
    /// when the statement then failed.</summary>
    public event EventHandler<SmartWireNoticeEventArgs>? InfoMessage;

    // ---- #155: transactions ---------------------------------------------------

    /// <summary>A transaction is open on the server (BEGIN seen, no COMMIT
    /// or ROLLBACK after it).</summary>
    private bool _inTx;
    /// <summary>A statement of the open transaction failed: the server
    /// ignores every statement until ROLLBACK.</summary>
    private bool _txFailed;
    /// <summary>The transaction that BeginTransaction opened, while open.</summary>
    private SmartWireTransaction? _apiTx;

    /// <summary>True while a transaction is open on this connection.</summary>
    public bool InTransaction => _inTx;

    internal const string AbortedText =
        "the transaction is aborted because an earlier statement failed; roll back";

    /// <summary>
    /// Run one SQL text and follow the transaction state from its command
    /// tags. Every SQL path of the connection goes through here. NPS sends
    /// no transaction status in 'Z', and after an error in a transaction it
    /// answers each later statement with the tag "*ABORT STATE*" and no
    /// error (and COMMIT with the tag COMMIT, but it rolls back). Without
    /// this check those statements read as success.
    /// </summary>
    internal T Tracked<T>(string sql, Func<string, T> send)
    {
        // #155 rule F: one statement at a time, refused before any state change.
        if (!Monitor.TryEnter(Wire.IoLock)) throw new SmartWireException(WireProtocol.BusyError);
        try
        {
            _notices = Array.Empty<string>();
            if (_txFailed)
            {
                string kw = FirstKeyword(sql);
                if (kw == "COMMIT")
                {
                    // A COMMIT of a failed transaction rolls back on the server.
                    // Say so: send ROLLBACK and fail, so nothing reads as committed.
                    Tracked("ROLLBACK", TxSend);
                    throw new SmartWireException(
                        "the transaction was rolled back, not committed: a statement in it failed", "40000");
                }
                if (kw != "ROLLBACK") throw new SmartWireException(AbortedText, "25P02");
            }
            T r;
            try
            {
                r = send(sql);
            }
            catch (Exception) when (Wire.LastSent)
            {
                // #155 rule G: the state first, then the user's handler.
                if (Wire.IsClosed) WireClosed();
                // A client-side refusal at 'Z': the server statement ran, so
                // follow its tags, but the transaction did not fail.
                else if (Wire.LastRefusedInStep) Track();
                else
                {
                    // "BEGIN; bad" ends with the BEGIN applied, and then failed.
                    if (_inTx) _txFailed = true;
                    Track();
                    if (_inTx) _txFailed = true;
                }
                PublishNotices();
                RollbackAfterCancel(sql);
                throw;
            }
            bool ignored = Track();
            if (ignored) { _inTx = true; _txFailed = true; }
            PublishNotices();
            if (ignored)
                throw new SmartWireException("the server ignored the statement: " + AbortedText, "25P02");
            return r;
        }
        finally { Monitor.Exit(Wire.IoLock); }
    }

    /// <summary>F2 addendum 2: the ROLLBACK after a cancelled BEGIN or
    /// COMMIT must end within this time (then it is cancelled, drained and,
    /// at worst, the connection is closed). Settable for tests.</summary>
    internal static TimeSpan CancelRollbackDeadline = TimeSpan.FromSeconds(5);

    /// <summary>
    /// F2 addendum 2: a cancel that lands during BEGIN or COMMIT leaves the
    /// server transaction state unknown (a cancelled BEGIN can be applied, a
    /// cancelled COMMIT leaves the transaction open). Roll back, with a
    /// deadline, so the connection is in autocommit again.
    /// </summary>
    private void RollbackAfterCancel(string sql)
    {
        // PR #194 review: a pending Close ends the session, and the server
        // rolls back then; a ROLLBACK here would only delay the close.
        if (!Wire.LastCancelled || Wire.IsClosed || Wire.ClosePending) return;
        string kw = FirstKeyword(sql);
        bool begin = kw is "BEGIN" or "START";
        if (!begin && !(kw is "COMMIT" or "END" && _inTx)) return;
        string w = $"smartwire: WARNING - a cancel landed during {kw}; the driver sends ROLLBACK, so no transaction stays open";
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
        try { Tracked("ROLLBACK", s => Wire.QueryWithDeadline(s, CancelRollbackDeadline)); }
        catch (Exception e)
        {
            string w2 = $"smartwire: WARNING - the ROLLBACK after the cancelled {kw} failed: {e.Message}";
            Console.Error.WriteLine(w2);
            SessionSettings.Debug?.Invoke(w2);
        }
    }

    /// <summary>The wire closed the session (rule F, or the server ended
    /// it): the server rolled back any open transaction.</summary>
    private void WireClosed()
    {
        _apiTx?.Ended("CLOSED");
        _apiTx = null;
        _inTx = _txFailed = false;
        _state = ConnectionState.Closed;
    }

    /// <summary>Follow the command tags of the last query text in order;
    /// true when the server ignored a statement (*ABORT STATE*).</summary>
    private bool Track()
    {
        foreach (var tag in Wire.LastTags)
        {
            if (tag == "BEGIN")
            {
                // A nested BEGIN only gets a NOTICE: the transaction stays.
                _inTx = true;
                _txFailed = false;
            }
            else if (tag == "COMMIT" || tag == "ROLLBACK")
            {
                if (_inTx) { _apiTx?.Ended(tag); _apiTx = null; }
                _inTx = false;
                _txFailed = false;
            }
        }
        return Wire.SawAbortState;
    }

    /// <summary>Raise InfoMessage. #155 rule G: it runs after the state
    /// update, and an exception from the user's handler is logged, never
    /// thrown, so it cannot hide the server error or skip the state.</summary>
    private void PublishNotices()
    {
        _notices = Wire.LastNotices.ToArray();
        if (_notices.Count == 0 || InfoMessage is null) return;
        try { InfoMessage(this, new SmartWireNoticeEventArgs(_notices)); }
        catch (Exception e)
        {
            string w = $"smartwire: WARNING - an InfoMessage handler threw {e.GetType().Name}: {e.Message}";
            Console.Error.WriteLine(w);
            SessionSettings.Debug?.Invoke(w);
        }
    }

    /// <summary>The first keyword after blanks and comments, upper case.</summary>
    internal static string FirstKeyword(string sql)
    {
        int i = 0, n = sql.Length;
        while (i < n)
        {
            if (char.IsWhiteSpace(sql[i])) i++;
            else if (string.CompareOrdinal(sql, i, "--", 0, 2) == 0)
            {
                int e = sql.IndexOf('\n', i);
                i = e < 0 ? n : e + 1;
            }
            else if (string.CompareOrdinal(sql, i, "/*", 0, 2) == 0)
            {
                int e = sql.IndexOf("*/", i + 2, StringComparison.Ordinal);
                if (e < 0) return "";
                i = e + 2;
            }
            else break;
        }
        int j = i;
        while (j < n && char.IsLetter(sql[j])) j++;
        return sql[i..j].ToUpperInvariant();
    }

    /// <summary>
    /// Open a transaction (BEGIN). NPS runs every transaction as
    /// SERIALIZABLE and has no other level, so every level is accepted and
    /// the transaction reports Serializable (a stricter level than asked for
    /// is allowed). Chaos is refused: NPS cannot give it.
    /// </summary>
    protected override DbTransaction BeginDbTransaction(IsolationLevel il)
    {
        if (State != ConnectionState.Open)
            throw new InvalidOperationException("BeginTransaction: the connection is not open");
        if (il == IsolationLevel.Chaos)
            throw new NotSupportedException("netezza: isolation level Chaos is not supported; NPS runs every transaction as Serializable");
        if (_inTx)
            throw new InvalidOperationException(
                "BeginTransaction: a transaction is already in progress on this connection, and NPS has no nested transactions; commit or roll it back first");
        Tracked("BEGIN", TxSend);
        if (!_inTx)
            throw new SmartWireException($"BEGIN did not open a transaction (tags: {string.Join(", ", Wire.LastTags)})");
        return _apiTx = new SmartWireTransaction(this);
    }

    /// <summary>Test seam: runs before each BEGIN, COMMIT or ROLLBACK that
    /// the transaction code sends; a test throws from it.</summary>
    internal Action<string>? TxSendHook;

    private NpsResult? TxSend(string sql)
    {
        TxSendHook?.Invoke(sql);
        return Wire.Query(sql);
    }

    internal void CommitTransaction()
    {
        if (!_inTx)
            throw new SmartWireException("Commit: no transaction is open on the server; nothing was committed", "40000");
        if (_txFailed)
        {
            Tracked("ROLLBACK", TxSend);
            throw new SmartWireException(
                "the transaction was rolled back, not committed: a statement in it failed", "40000");
        }
        try
        {
            Tracked("COMMIT", TxSend);
        }
        catch (SmartWireException e) when (e.Message == WireProtocol.BusyError)
        {
            throw; // refused before the send: no state changed
        }
        catch (Exception e)
        {
            // The outcome is not known: end the transaction, so the next
            // statement starts clean, and never report a commit.
            if (_inTx && !Wire.IsClosed)
            {
                try { Tracked("ROLLBACK", TxSend); }
                catch (Exception re)
                {
                    string w = $"smartwire: WARNING - ROLLBACK after a failed COMMIT failed: {re.Message}";
                    Console.Error.WriteLine(w);
                    SessionSettings.Debug?.Invoke(w);
                }
            }
            throw new SmartWireException("COMMIT failed, the transaction is rolled back: " + e.Message, "40000", e);
        }
        if (_inTx)
            throw new SmartWireException(
                $"COMMIT did not end the transaction (tags: {string.Join(", ", Wire.LastTags)})", "40000");
    }

    internal void RollbackTransaction()
    {
        if (!_inTx) return;
        Tracked("ROLLBACK", TxSend);
        if (_inTx)
            throw new SmartWireException($"ROLLBACK did not end the transaction (tags: {string.Join(", ", Wire.LastTags)})");
    }
}

/// <summary>The NOTICE messages of one statement (#155).</summary>
public sealed class SmartWireNoticeEventArgs : EventArgs
{
    internal SmartWireNoticeEventArgs(IReadOnlyList<string> notices) => Notices = notices;

    /// <summary>The NOTICE texts, in server order.</summary>
    public IReadOnlyList<string> Notices { get; }

    /// <summary>The NOTICE texts joined by new lines.</summary>
    public string Message => string.Join("\n", Notices);
}
