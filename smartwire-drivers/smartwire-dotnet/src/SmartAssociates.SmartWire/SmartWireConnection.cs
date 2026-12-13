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
/// Open() refuses an unknown key, a part with no '=', and a bad value of
/// Port, SecurityLevel, SslVerify or RequireForwardSecrecy before any
/// network I/O (#227). The known keys are in <see cref="KnownKeys"/>.
/// <c>char_varchar_encoding</c> (#949): <c>latin9</c> (default),
/// <c>latin1</c> or <c>utf8</c>, the decoder of CHAR and VARCHAR bytes.
/// <c>json_encoding</c> (#1063): <c>auto</c> (default: UTF-8, else LATIN9),
/// <c>utf8</c> or <c>latin9</c>, the decoder of JSON, JSONB and JSONPATH bytes.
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
/// A COMMIT (API or SQL: COMMIT, COMMIT WORK, END) that the server answers
/// with the tag ROLLBACK fails with SQLSTATE 40000 (#248). A connection lost
/// during the COMMIT round trip fails with SQLSTATE 08007 "commit outcome
/// unknown": the COMMIT can have landed, so check the data before you run
/// the transaction again. The driver sends no ROLLBACK on a lost connection.
///
/// Notices (#155): the server's NOTICE messages of the last statement (the
/// EXPLAIN plan, a SHOW answer, GROOM progress) are in <see cref="Notices"/>
/// and <see cref="SmartWireCommand.Notices"/>, and each statement that has
/// notices raises <see cref="InfoMessage"/>.
/// </summary>
public sealed class SmartWireConnection : DbConnection
{
    /// <summary>The session. #982: with Pooling=true, Open takes a session
    /// from the pool and Close gives it back; the connection then holds a
    /// new, unconnected wire, so an old command of this connection can never
    /// reach the session that another connection now uses.</summary>
    internal WireProtocol Wire { get; private set; } = new();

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

    // Review N3: a pooled Close gives the session away and the connection
    // holds a new, unconnected wire. Database and DataSource keep the
    // values of the last Open then, as after an unpooled Close.
    public override string Database => Wire.Database is { Length: > 0 } d ? d : _lastDatabase;
    public override string DataSource => Wire.Host is { Length: > 0 } h ? h : _lastDataSource;
    private string _lastDatabase = "", _lastDataSource = "";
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

    public override void Open() => OpenA(false, default).GetAwaiter().GetResult();

    /// <summary>#1016: Open with real async socket I/O: the pool wait, the
    /// TCP dial, the TLS handshake, the login and the session statements.
    /// The token stops the pool wait, the dial and the TLS handshake. The
    /// Kerberos exchange stays sync (the GSS library call is sync).</summary>
    public override Task OpenAsync(CancellationToken cancellationToken)
        => OpenA(true, cancellationToken).AsTask();

    private async ValueTask OpenA(bool async, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (State == ConnectionState.Open) return;
        // #982: the server ended the pooled session (State shows Closed) and
        // the application calls Open with no Close. The lease of the dead
        // session still holds a pool slot: free it first, else each such
        // Open loses one slot until the pool is exhausted.
        if (_lease is not null) CloseCore(false);
        IdentifierCaseCache = null; // a new session can reach another server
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
                _ => throw new SmartWireException("connection string: Kerberos must be true or false"),
            };
            // #107: REMOTESOURCE 'jdbc'/'dotnet' -> 'odbc' (default true), because
            // the driver announces ODBC. false sends the SQL as written.
            var rsr = p.GetValueOrDefault("remotesourcerewrite");
            Wire.RemoteSourceRewrite = rsr switch
            {
                null or "" => true,
                _ when rsr.Equals("true", StringComparison.OrdinalIgnoreCase) => true,
                _ when rsr.Equals("false", StringComparison.OrdinalIgnoreCase) => false,
                _ => throw new SmartWireException("connection string: RemoteSourceRewrite must be true or false"),
            };
            // #134: refuse a TLS session without forward secrecy, and refuse
            // a cleartext session too (the key demands TLS).
            var rfs = p.GetValueOrDefault("requireforwardsecrecy");
            Wire.RequireForwardSecrecy = rfs switch
            {
                null or "" => false,
                _ when rfs.Equals("true", StringComparison.OrdinalIgnoreCase) => true,
                _ when rfs.Equals("false", StringComparison.OrdinalIgnoreCase) => false,
                _ => throw new SmartWireException("connection string: RequireForwardSecrecy must be true or false"),
            };
            // #257: TCP keepalive (default on; idle 60 s, interval 15 s, count 4).
            // Check the values before any I/O, like the other keys.
            var tka = p.GetValueOrDefault("tcpkeepalive");
            Wire.TcpKeepAlive = tka switch
            {
                null or "" => true,
                // #450: the same words as every driver, in any case.
                _ when tka.Trim().ToLowerInvariant() is "true" or "1" or "yes" or "on" => true,
                _ when tka.Trim().ToLowerInvariant() is "false" or "0" or "no" or "off" => false,
                _ => throw new SmartWireException("connection string: TcpKeepalive must be true or false (true/false/1/0/yes/no/on/off)"),
            };
            // #656: an unload refuses to replace an existing file unless set.
            Wire.UnloadOverwrite = ParseUnloadOverwrite(p.GetValueOrDefault("unloadoverwrite"));
            Wire.UnloadTimestamp = ParseUnloadOverwrite(p.GetValueOrDefault("unloadtimestamp"), "UnloadTimestamp");
            Wire.TcpKeepAliveIdle = ParseIntKey(p, "tcpkeepaliveidle", "TcpKeepaliveIdle", 60, 1, 32767,
                "TcpKeepaliveIdle must be a whole number of seconds from 1 to 32767");
            Wire.TcpKeepAliveInterval = ParseIntKey(p, "tcpkeepaliveinterval", "TcpKeepaliveInterval", 15, 1, 32767,
                "TcpKeepaliveInterval must be a whole number of seconds from 1 to 32767");
            Wire.TcpKeepAliveCount = ParseIntKey(p, "tcpkeepalivecount", "TcpKeepaliveCount", 4, 1, 127,
                "TcpKeepaliveCount must be a whole number from 1 to 127");
            // #816: the no-data limit (seconds) of the drain after an early
            // end of a data reader. Default 60; it starts again at each message.
            Wire.DrainTimeout = TimeSpan.FromSeconds(ParseIntKey(p, "draintimeout", "DrainTimeout", 60, 1, 2_000_000,
                "DrainTimeout must be a whole number of seconds from 1 to 2000000"));
            // #949: the encoding of CHAR and VARCHAR (default latin9). An
            // unknown or empty value fails here, before any I/O: a silent
            // fallback would decode a UTF-8 database wrong with no error.
            Wire.CharVarcharEncoding = CharVarchar.Parse(p.GetValueOrDefault("char_varchar_encoding"));
            // #1063: the decoder of JSON, JSONB and JSONPATH (default auto:
            // UTF-8, else LATIN9). A bad value fails here, before any I/O.
            Wire.JsonEncoding = CharVarchar.ParseJson(p.GetValueOrDefault("json_encoding"));
            string host = p.GetValueOrDefault("host") ?? throw new SmartWireException("connection string: Host is required");
            // #227: check the numbers before any I/O. SecurityLevel=9 was sent
            // to the server as is, and the driver then blamed the answer
            // ("malformed server message"); "abc" gave a bare parse error.
            int port = ParseIntKey(p, "port", "Port", 5480, 1, 65535,
                "Port must be a whole number from 1 to 65535");
            int securityLevel = ParseIntKey(p, "securitylevel", "SecurityLevel", 0, 0, 3,
                "SecurityLevel must be 0, 1, 2 or 3 (0 prefer unsecured, 1 only unsecured, 2 prefer TLS, 3 only TLS)");
            // #227: refuse a bad SslVerify value here too, so every security
            // key is checked before the session settings and the dial.
            var sv = p.GetValueOrDefault("sslverify");
            if (!string.IsNullOrEmpty(sv) && sv.Trim().ToLowerInvariant() is not ("none" or "ca" or "full"))
                throw new SmartWireException("connection string: SslVerify must be none, ca or full");
            string database = p.GetValueOrDefault("database") ?? throw new SmartWireException("connection string: Database is required");
            // #982: the pool keys, checked before any I/O like the other keys.
            bool pooling = ParseBoolKey(p, "pooling", "Pooling");
            int maxPool = ParseIntKey(p, "maxpoolsize", "MaxPoolSize", 100, 1, 10000,
                "MaxPoolSize must be a whole number from 1 to 10000");
            int idleLife = ParseIntKey(p, "connectionidlelifetime", "ConnectionIdleLifetime", 300, 1, 86400,
                "ConnectionIdleLifetime must be a whole number of seconds from 1 to 86400");
            int poolWait = ParseIntKey(p, "pooltimeout", "PoolTimeout", 15, 0, 3600,
                "PoolTimeout must be a whole number of seconds from 0 to 3600");
            // #102: resolve and check every session setting BEFORE the socket
            // opens, so a configuration error costs no connection.
            var session = SessionSettings.Resolve(host, port, database, p);
            if (pooling)
            {
                // #982: the key holds the resolved session settings too: a
                // changed environment or settings file gives another pool,
                // so a lent session always has the settings of this Open.
                var pool = SessionPool.For(PoolKey(_connectionString, session), maxPool, TimeSpan.FromSeconds(idleLife));
                var lease = async ? await pool.RentAsync(TimeSpan.FromSeconds(poolWait), ct).ConfigureAwait(false)
                                  : pool.Rent(TimeSpan.FromSeconds(poolWait));
                _lease = lease;
                if (lease.Reused is { } idle)
                {
                    // The session changes only under the lock of the old one,
                    // so a statement that holds that lock never sees the change.
                    var unconnected = Wire;
                    unconnected.Gate.TryEnter(false, Timeout.InfiniteTimeSpan);
                    try { Wire = idle.Wire; }
                    finally { unconnected.Gate.Exit(); }
                    _serverVersion = idle.ServerVersion;
                    SessionQueryTimeout = session.QueryTimeout;
                    SessionQueryTimeoutSource = session.QueryTimeoutSource;
                    ResetSessionState();
                    _state = ConnectionState.Open;
                    return;
                }
                ResetSessionState();
            }
            await Wire.ConnectA(
                host,
                port,
                database,
                p.GetValueOrDefault("username") ?? p.GetValueOrDefault("user")
                    ?? throw new SmartWireException("connection string: Username is required"),
                p.GetValueOrDefault("password"),   // #119: null when absent, refused if the server asks for one
                securityLevel,
                p.GetValueOrDefault("kerberosusername"),
                p.GetValueOrDefault("kerberospassword"),
                p.GetValueOrDefault("kerberosdomain"),
                p.GetValueOrDefault("sslverify"),
                p.GetValueOrDefault("sslrootcert"), async, ct).ConfigureAwait(false);
            // GH #5: external-table local path allowlist. Unset = unchanged.
            Wire.LocalDataDir = p.GetValueOrDefault("localdatadir");
            await ApplySessionA(session, async).ConfigureAwait(false);
            // #155: read once here, so ServerVersion works in a failed transaction.
            // A reply with no row leaves it null; ServerVersion then asks again.
            // The connection is Open only after this succeeds.
            try
            {
                var v = await TrackedA("SELECT version()", s => async ? Wire.QueryAsync(s) : new ValueTask<NpsResult?>(Wire.Query(s)), async).ConfigureAwait(false);
                _serverVersion = v is { Rows.Count: > 0 } ? v.Rows[0][0] ?? "" : null;
            }
            catch
            {
                Close();
                throw;
            }
            _state = ConnectionState.Open;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            // #1016: a token cancel of OpenAsync stays a cancellation.
            ReleaseFailedLease();
            throw;
        }
        catch (Exception e) when (e is not SmartWireException)
        {
            ReleaseFailedLease();
            throw new SmartWireException($"connect failed: {e.Message}", e);
        }
        catch (SmartWireException)
        {
            ReleaseFailedLease();
            throw;
        }
        // Only a new session gets here: a session that the pool lends again
        // returned above and keeps the setup of its first Open.
        RunOnConnect();
    }

    /// <summary>
    /// CATALOG-AND-LOAD.md section 6: a delegate that gets the new connection
    /// after the login and before Open returns, for example to set the
    /// session up. It runs once for each NEW NPS session: a session that the
    /// connection pool (Pooling=true) lends again keeps the setup of its
    /// first Open and does not run the delegate again. If the delegate throws,
    /// the driver closes the session (a pool never takes it back) and the
    /// exception goes to the caller of Open. The delegate must not leave a
    /// transaction open: commit or roll it back in the delegate, else Open
    /// throws InvalidOperationException. OpenAsync runs the delegate on the
    /// thread of the Open call. Set the property before Open.
    /// </summary>
    public Action<SmartWireConnection>? OnConnect { get; set; }

    private void RunOnConnect()
    {
        var hook = OnConnect;
        if (hook is null) return;
        try
        {
            hook(this);
            if (_inTx)
                // The first statement of the caller would join this
                // transaction, and a pool would roll back the setup.
                throw new InvalidOperationException("OnConnect left a transaction open: commit or roll it back in OnConnect");
        }
        catch
        {
            // A half set-up session must not reach the caller, and must not go
            // back to the pool, where the next Open would get it with no setup.
            try
            {
                _sessionDirty = true;
                Close();
            }
            catch (Exception closeError)
            {
                string w = $"smartwire: WARNING - OnConnect failed, and the close of the connection failed too: {closeError.Message}";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
            throw;
        }
    }

    // ---- #982: connection pool -------------------------------------------------

    /// <summary>The pool slot of this connection while it is open with Pooling=true.</summary>
    private SessionPool.Lease? _lease;
    /// <summary>A statement of this lease can have changed the session (SET,
    /// RESET, ALTER SESSION, CREATE TEMP TABLE). NPS has no RESET ALL
    /// (measured on 7.2 and 11.2), so such a session is closed, not pooled.</summary>
    private bool _sessionDirty;

    /// <summary>Test seam: the result of the last Close of a pooled
    /// connection ("returned", or "closed: reason").</summary>
    internal string? LastPoolOutcome;

    /// <summary>Test seam: runs in Close after the checks of a pooled
    /// session and before the pool takes it.</summary>
    internal Action? BeforePoolReturnHook;

    /// <summary>Test seam: runs after a statement or a Commit/Rollback
    /// read the session and before it takes the session lock.</summary>
    internal Action? BeforeLockHook;

    private const string CancelInProgress = "a cancel request is in progress";

    /// <summary>#982: a statement read the session of this connection, and
    /// Close gave that session to the pool before the statement took its lock.</summary>
    internal const string ReturnedToPool = "connection is closed: its session went back to the connection pool";

    /// <summary>#982: the pool key: the connection string, the OS identity
    /// and the resolved session settings. Review N5: with Kerberos and no
    /// password in the connection string, the server login comes from the
    /// OS identity (the Windows logon or impersonated user, or the ticket
    /// cache on POSIX). Two OS identities in one process (a service that
    /// impersonates its callers, or a KRB5CCNAME change) must never share
    /// a session: the key holds the identity too.</summary>
    internal static string PoolKey(string cs, ResolvedSession session) =>
        cs + "\u0001" + OsIdentity() + "\u0001" + session.QueryTimeout.ToString(System.Globalization.CultureInfo.InvariantCulture)
        + "\u0001" + string.Join("\u0001", session.SetRows.Select(v => v.Sql));

    /// <summary>Review N5: the OS identity that ambient Kerberos uses. On
    /// Windows, Environment.UserName gives the impersonated user of the
    /// thread when there is one. On POSIX, the ticket cache is KRB5CCNAME,
    /// else the default cache of the user.</summary>
    internal static string OsIdentity()
    {
        string user = OperatingSystem.IsWindows()
            ? Environment.UserDomainName + "\\" + Environment.UserName
            : Environment.UserName;
        string cache = Environment.GetEnvironmentVariable("KRB5CCNAME") ?? "";
        return user + "|" + cache;
    }

    private void ResetSessionState()
    {
        _sessionDirty = false;
        _inTx = _txFailed = false;
        _lateAbort = null;
        _apiTx = null;
        _notices = Array.Empty<string>();
    }

    /// <summary>Open failed after it took a pool slot: close what it opened
    /// and free the slot.</summary>
    private void ReleaseFailedLease()
    {
        if (_lease is not { } l) return;
        _lease = null;
        try { Wire.Dispose(); }
        finally { l.Pool.Release(l); }
    }

    /// <summary>
    /// #982: give the session back to the pool, or say why not. A session
    /// goes back only when no statement runs on it, no data reader is open,
    /// and no statement of the lease changed the session. An open or failed
    /// transaction is rolled back first (with the deadline of the ROLLBACK
    /// after a cancel); if that fails, the session is not pooled. The caller
    /// closes a session that does not go back, with the normal close path,
    /// which cancels and drains a running statement first (#188).
    /// </summary>
    private async ValueTask<string?> TryReturnA(SessionPool.Lease lease, bool async)
    {
        var w = Wire;
        if (_state != ConnectionState.Open || !w.IsOpen || w.IsClosed || w.ClosePending) return "the session is closed";
        if (w.OpenReader is not null) return "a data reader is open";
        // A statement on another thread holds the I/O lock until its 'Z'.
        if (!w.Gate.TryEnter(async)) return "a statement runs";
        try
        {
            if (w.OpenReader is not null) return "a data reader is open";
            // A cancel in progress can reach the next statement on this
            // session, which would be the statement of another connection.
            // Checked before the session change, so the reason names it.
            if (w.CancelPending) return CancelInProgress;
            if (_sessionDirty) return "a statement changed the session";
            if (_inTx)
            {
                // The transaction object must say what happened: the session
                // ended for this connection, and the server rolled back.
                _apiTx?.Ended("CLOSED");
                try { await TrackedA("ROLLBACK", s => w.QueryWithDeadlineA(s, CancelRollbackDeadline, async), async).ConfigureAwait(false); }
                catch (Exception e) { return "the ROLLBACK of the open transaction failed: " + e.Message; }
                if (_inTx) return "the ROLLBACK did not end the transaction";
                // The deadline of the ROLLBACK can send a cancel too.
                if (w.CancelPending) return CancelInProgress;
            }
            if (w.IsClosed || !w.IdleAlive()) return "the session is not idle";
            // Let go of the session BEFORE the pool can lend it, and while
            // the lock is held: a statement of this connection that starts
            // now finds the unconnected wire, never the pooled session.
            _lastDatabase = w.Database;
            _lastDataSource = w.Host;
            Wire = new WireProtocol();
            ResetSessionState();
            _state = ConnectionState.Closed;
        }
        finally { w.Gate.Exit(); }
        BeforePoolReturnHook?.Invoke();
        lease.Pool.Return(lease, w, _serverVersion);
        return null;
    }

    /// <summary>#982 review S2: the first keywords of the statements that
    /// cannot change the session. CREATE and ALTER have extra checks in
    /// <see cref="ChangesSession"/>.</summary>
    private static readonly HashSet<string> SessionSafeKeywords = new(StringComparer.Ordinal)
    {
        "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "TRUNCATE",
        "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT",
        "SHOW", "EXPLAIN", "DROP", "GRANT", "REVOKE", "COMMENT", "GROOM", "GENERATE",
    };

    /// <summary>
    /// #982 review S2: true when a statement of the text can change the
    /// session. This is an allowlist and it fails closed: a statement is
    /// clean only when its first keyword is in <see cref="SessionSafeKeywords"/>,
    /// or it is a CREATE that is not CREATE TEMP / TEMPORARY / GLOBAL /
    /// LOCAL, or an ALTER that is not ALTER SESSION. Every other statement
    /// (SET, RESET, CALL, EXEC, EXECUTE, an unknown or a new keyword) is a
    /// change. Why fail closed: a false change costs one new session, but
    /// a false "clean" gives the next borrower a changed session and wrong
    /// data with no error. Limit: a procedure called in a SELECT
    /// (SELECT proc()) is not seen; the application calls
    /// <see cref="MarkSessionDirty"/> after such a call.
    /// </summary>
    internal static bool ChangesSession(string sql)
    {
        foreach (var part in StatementParts(sql))
        {
            if (IsBlankOrComment(part)) continue;
            string k = KeywordFrom(part, 0, out int e);
            if (k == "CREATE")
            {
                // CREATE GLOBAL TEMPORARY TABLE and CREATE LOCAL TEMP TABLE
                // make a session object too. A CREATE with no second word
                // is not understood, so it is a change.
                string k2 = KeywordFrom(part, e, out _);
                if (k2 is "" or "TEMP" or "TEMPORARY" or "GLOBAL" or "LOCAL") return true;
                continue;
            }
            if (k == "ALTER")
            {
                string k2 = KeywordFrom(part, e, out _);
                if (k2 is "" or "SESSION") return true;
                continue;
            }
            if (!SessionSafeKeywords.Contains(k)) return true;
            // Measured on NPS 7.2 and 11.2: SELECT ... INTO TEMP [TABLE] t
            // makes a temp table, so a SELECT or WITH with INTO TEMP,
            // TEMPORARY, GLOBAL or LOCAL is a change.
            if (k is "SELECT" or "WITH" && HasIntoTemp(part)) return true;
        }
        return false;
    }

    /// <summary>#982 review S2: true when the statement has the word INTO,
    /// outside quotes and comments, followed by TEMP, TEMPORARY, GLOBAL or
    /// LOCAL.</summary>
    private static bool HasIntoTemp(string part)
    {
        int i = 0, n = part.Length;
        while (i < n)
        {
            char ch = part[i];
            if (char.IsLetter(ch) || ch == '_')
            {
                int e = i + 1;
                while (e < n && (char.IsLetterOrDigit(part[e]) || part[e] == '_')) e++;
                if (e - i == 4 && string.Compare(part, i, "INTO", 0, 4, StringComparison.OrdinalIgnoreCase) == 0
                    && KeywordFrom(part, e, out _) is "TEMP" or "TEMPORARY" or "GLOBAL" or "LOCAL")
                    return true;
                i = e;
            }
            else if (ch is '\'' or '"')
            {
                int e = i + 1;
                while (e < n && !(part[e] == ch && (e + 1 >= n || part[e + 1] != ch))) e += part[e] == ch ? 2 : 1;
                i = e + 1;
            }
            else if (string.CompareOrdinal(part, i, "--", 0, 2) == 0)
            {
                // A "--" comment ends at the first CR or LF (NPS rule).
                i = SqlText.LineCommentEnd(part, i);
            }
            else if (string.CompareOrdinal(part, i, "/*", 0, 2) == 0)
            {
                int e = SkipBlockComment(part, i);
                i = e < 0 ? n : e;
            }
            else i++;
        }
        return false;
    }

    /// <summary>
    /// #982 review S2: mark the session of this connection as changed, so
    /// that Close closes it and never gives it back to the connection pool
    /// (Pooling=true). The driver finds a session change only in the first
    /// keyword of each statement. Call this method after a statement that
    /// changes the session in a way that the driver cannot see, for example
    /// a procedure called in a SELECT (SELECT my_proc()) that runs SET or
    /// CREATE TEMP TABLE. Without Pooling=true, Close always closes the
    /// session, and this method has no effect.
    /// </summary>
    /// <exception cref="InvalidOperationException">The connection is not open.</exception>
    public void MarkSessionDirty()
    {
        if (State != ConnectionState.Open)
            throw new InvalidOperationException("MarkSessionDirty: the connection is not open");
        _sessionDirty = true;
    }

    /// <summary>#982: close every idle session of the pool of this
    /// connection's connection string. A lent session is closed when it
    /// comes back.</summary>
    public static void ClearPool(SmartWireConnection connection)
    {
        ArgumentNullException.ThrowIfNull(connection);
        // The pool key also holds the session settings; clear every pool
        // of this connection string.
        foreach (var pool in SessionPool.FindByPrefix(connection._connectionString + "\u0001")) pool.Clear();
    }

    /// <summary>#982: close every idle session of every pool.</summary>
    public static void ClearAllPools() => SessionPool.ClearAll();

    /// <summary>
    /// CATALOG-AND-LOAD.md section 6: the state of the connection pool of this
    /// connection's connection string, read as one snapshot: size, idle, in
    /// use, the largest size (MaxPoolSize), and the counters waits and
    /// timeouts. When the string has more than one pool (a changed session
    /// setting gives another pool), the numbers add up. A connection string
    /// with no pool yet (Pooling=false, or no Open yet) gives all zero.
    /// </summary>
    public static SmartWirePoolStats GetPoolStats(SmartWireConnection connection)
    {
        ArgumentNullException.ThrowIfNull(connection);
        var pools = SessionPool.FindByPrefix(connection._connectionString + "\u0001");
        var all = pools.Select(p => p.Stats()).ToList();
        return new SmartWirePoolStats(all.Sum(x => x.Size), all.Sum(x => x.Idle), all.Sum(x => x.InUse),
            all.Sum(x => x.MaxSize), all.Sum(x => x.Waits), all.Sum(x => x.Timeouts));
    }

    private static bool ParseBoolKey(Dictionary<string, string> p, string key, string name)
        => p.GetValueOrDefault(key)?.Trim().ToLowerInvariant() switch
        {
            null or "" => false,
            "true" or "1" or "yes" or "on" => true,
            "false" or "0" or "no" or "off" => false,
            _ => throw new SmartWireException($"connection string: {name} must be true or false (true/false/1/0/yes/no/on/off)"),
        };

    /// <summary>#816: the no-data limit, in seconds, of the drain after an
    /// early end of a data reader (connection-string key DrainTimeout).</summary>
    public int DrainTimeoutSeconds => (int)Wire.DrainTimeout.TotalSeconds;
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
    private async ValueTask ApplySessionA(ResolvedSession session, bool async)
    {
        SessionQueryTimeout = session.QueryTimeout;
        SessionQueryTimeoutSource = session.QueryTimeoutSource;
        if (session.QueryTimeoutSource is not null)
            SessionSettings.Debug?.Invoke($"session setting query_timeout = {session.QueryTimeout} (client side, from {session.QueryTimeoutSource})");
        foreach (var v in session.SetRows)
        {
            try { if (async) await Wire.QueryAsync(v.Sql!).ConfigureAwait(false); else Wire.Query(v.Sql!); }
            catch (SmartWireException e)
            {
                Close();
                throw new SmartWireException(
                    $"session setting '{v.Row.Name}' failed: {e.Message} (from {v.Source}); the connection is closed", e);
            }
            SessionSettings.Debug?.Invoke($"session setting {v.Row.Name} = {v.Literal} (from {v.Source})");
        }
    }

    /// <summary>#816: Close throws when it drained an open data reader and
    /// the DrainTimeout passed (the connection is closed then). Dispose
    /// writes that error to stderr as a WARNING and never throws.</summary>
    public override void Close() => CloseCore(true);

    private void CloseCore(bool throwError) => CloseCoreA(throwError, false).GetAwaiter().GetResult();

    /// <summary>#1016: Close that waits for a running statement's drain,
    /// and sends the ROLLBACK of a pooled session, with no thread.</summary>
    public override Task CloseAsync() => CloseCoreA(true, true).AsTask();

    /// <summary>#1016: Dispose with async I/O. It never throws, as Dispose.</summary>
    public override async ValueTask DisposeAsync()
    {
        await CloseCoreA(false, true).ConfigureAwait(false);
        base.Dispose(true);
        GC.SuppressFinalize(this);
    }

    private async ValueTask CloseCoreA(bool throwError, bool async)
    {
        // #982: a pooled connection gives its session back when it is
        // clean; else it closes it below and frees the pool slot.
        if (_lease is { } lease)
        {
            _lease = null;
            string? why = await TryReturnA(lease, async).ConfigureAwait(false);
            LastPoolOutcome = why is null ? "returned" : "closed: " + why;
            if (why is null) return;
            SessionSettings.Debug?.Invoke($"smartwire: the pooled session is closed, not returned: {why}");
            try { await CloseUnpooledA(throwError, async).ConfigureAwait(false); }
            finally { lease.Pool.Release(lease); }
            return;
        }
        await CloseUnpooledA(throwError, async).ConfigureAwait(false);
    }

    private async ValueTask CloseUnpooledA(bool throwError, bool async)
    {
        // F2 addendum 4: a statement on another thread is cancelled and
        // drained first; the socket is never closed under it at once.
        if (async) await Wire.CloseAfterDrainAsync().ConfigureAwait(false);
        else Wire.CloseAfterDrain();
        // #816: an open reader of the closed session holds nothing any more.
        // PR #821 review: the reader refuses use, so its buffered rows never
        // read as a complete result.
        if (Wire.OpenReader is { } open) open.ConnectionClosed = true;
        Wire.OpenReader = null;
        _state = ConnectionState.Closed;
        // The server rolls back an open transaction when the session ends.
        WireClosed();
        // PR #839 review: a DrainTimeout expiry must not read as a clean close.
        if (Wire.CloseDrainError is { } e)
        {
            Wire.CloseDrainError = null;
            if (throwError) throw e;
            string w = "smartwire: WARNING - " + e.Message;
            Console.Error.WriteLine(w);
            SessionSettings.Debug?.Invoke(w);
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) CloseCore(false);
        base.Dispose(disposing);
    }

    protected override DbCommand CreateDbCommand() => new SmartWireCommand(this);

    /// <summary>#982: the factory of this provider (DbProviderFactories.GetFactory(connection)).</summary>
    protected override DbProviderFactory DbProviderFactory => SmartWireFactory.Instance;

    /// <summary>#982: a batch of commands that runs in one round trip.</summary>
    public override bool CanCreateBatch => true;
    protected override DbBatch CreateDbBatch() => new SmartWireBatch(this);
    public new SmartWireBatch CreateBatch() => new SmartWireBatch(this);

    /// <summary>A command on this connection, typed, so that
    /// <see cref="SmartWireCommand.Notices"/> is in reach (#155).</summary>
    public new SmartWireCommand CreateCommand() => new SmartWireCommand(this);

    /// <summary>#1015: the catalog API and the DDL reconstruction of this
    /// connection: lists of databases, schemas, tables, views, columns,
    /// procedures, synonyms, sequences and keys, and the CREATE text of a
    /// table, view, procedure, synonym or sequence.</summary>
    public SmartWireCatalog Catalog => new(this);

    /// <summary>The identifier_case of the server, read once for each
    /// connection by <see cref="SmartWireCatalog.GetIdentifierCase"/> (names
    /// follow the SQL rule, CATALOG-AND-LOAD.md 5.1). Cleared at each Open.</summary>
    internal string? IdentifierCaseCache;

    /// <summary>#1015: the ADO.NET schema collections. With no name: the
    /// list of the collections (MetaDataCollections). The collections are
    /// MetaDataCollections, Restrictions, DataSourceInformation, Databases,
    /// Schemas, Tables, Views, Columns, Procedures, Synonyms, Sequences,
    /// PrimaryKeys, UniqueKeys, ForeignKeys and ReferencingKeys. The
    /// restrictions of a collection are the parameters of its query in
    /// catalog-queries.json (see the Restrictions collection); a null
    /// restriction takes the default. A failed read throws.</summary>
    public override DataTable GetSchema() => GetSchema(DbMetaDataCollectionNames.MetaDataCollections, Array.Empty<string?>());
    public override DataTable GetSchema(string collectionName) => GetSchema(collectionName, Array.Empty<string?>());
    public override DataTable GetSchema(string collectionName, string?[] restrictionValues)
    {
        if (State != ConnectionState.Open) throw new InvalidOperationException("GetSchema: the connection is not open");
        return Catalog.GetSchema(collectionName, restrictionValues);
    }

    /// <summary>#656: UnloadOverwrite. Unset is false: an unload never
    /// replaces a client file that exists.</summary>
    internal static bool ParseUnloadOverwrite(string? v, string key = "UnloadOverwrite") => v?.Trim().ToLowerInvariant() switch
    {
        null or "" => false,
        "true" or "1" or "yes" or "on" => true,
        "false" or "0" or "no" or "off" => false,
        _ => throw new SmartWireException($"connection string: {key} must be true or false (true/false/1/0/yes/no/on/off)"),
    };

    /// <summary>#227: every connection string key that the driver reads, in
    /// the spelling of the documentation. Keys that start with "Session."
    /// are session settings; SessionSettings checks their names.</summary>
    internal static readonly string[] KnownKeys =
    {
        "Host", "Port", "Database", "Username", "User", "Password",
        "SecurityLevel", "SslVerify", "SslRootCert", "RequireForwardSecrecy",
        "Kerberos", "KerberosUsername", "KerberosPassword", "KerberosDomain",
        "RemoteSourceRewrite", "LocalDataDir", "UnloadOverwrite", "UnloadTimestamp",
        "TcpKeepalive", "TcpKeepaliveIdle", "TcpKeepaliveInterval", "TcpKeepaliveCount", "DrainTimeout",
        "char_varchar_encoding", "json_encoding",
        "Pooling", "MaxPoolSize", "ConnectionIdleLifetime", "PoolTimeout",
    };

    private static readonly HashSet<string> KnownKeySet =
        new(KnownKeys.Select(k => k.ToLowerInvariant()));

    /// <summary>
    /// Parse "Key=Value;Key=Value" into a case-insensitive map.
    /// #227 quoting rule (as in ADO.NET DbConnectionStringBuilder): a value
    /// that contains ';' must be in double quotes or in single quotes, for
    /// example Password="a;b" or Password='a;b'. Inside the quotes, write
    /// the quote character two times for one quote ("a""b" is a"b). A value
    /// with no quote at its start is read up to the next ';' and trimmed.
    /// No error message contains a value or the text of a part, because an
    /// unquoted password with ';' splits into parts: errors give the part
    /// number only.
    /// </summary>
    internal static Dictionary<string, string> Parse(string cs)
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var seenParts = new Dictionary<string, int>(StringComparer.Ordinal);
        int i = 0, n = cs.Length, partNo = 0;
        while (i < n)
        {
            // Skip blanks and empty parts (";;", a ';' at the end).
            if (char.IsWhiteSpace(cs[i]) || cs[i] == ';') { i++; continue; }
            partNo++;
            int partStart = i;
            int eq = -1;
            while (i < n && cs[i] != ';' && cs[i] != '=') i++;
            if (i < n && cs[i] == '=') eq = i;
            string rawKey = cs[partStart..(eq < 0 ? i : eq)].Trim();
            // #227: a part with no key or no '=' was dropped in silence, so
            // "SecurityLevel3" gave a cleartext session. Refuse it. The text
            // of the part is never in the error: it can be a password tail.
            if (eq < 0 || rawKey.Length == 0)
                throw new SmartWireException(
                    $"connection string: part {partNo} is not a Key=Value pair. "
                  + "Put a value that contains ';' in quotes, for example Password=\"a;b\"");
            string key = rawKey.ToLowerInvariant();
            // #227: an unknown key was ignored, so a typing error in a
            // security key (SecurtyLevel=3) silently gave the default, a
            // cleartext session. Refuse it before any network I/O.
            // The error names the key only when it is a plain name close to
            // a known key (a typing error). Any other unknown "key" can be
            // the tail of an unquoted password, so it is never echoed.
            if (!KnownKeySet.Contains(key) && !key.StartsWith("session.", StringComparison.Ordinal))
            {
                // Review of PR #279: a name of 1 to 3 characters ("Hst") can
                // be a short password tail, so it is never echoed.
                string? near = IsPlainName(rawKey) && rawKey.Length >= 4 ? NearestKnownKey(key) : null;
                throw new SmartWireException(
                    (near is not null
                        ? $"unknown connection string key '{rawKey}' (part {partNo}); did you mean {near}?"
                        : $"an unknown connection string key at part {partNo}")
                  + " Known keys: " + string.Join(", ", KnownKeys)
                  + ", and Session.<name> for a session setting. "
                  + "Put a value that contains ';' in quotes, for example Password=\"a;b\"");
            }
            // Review of PR #279: a Session.<name> key with a name that is not
            // plain can be a password tail; refuse it, and never echo it.
            if (key.StartsWith("session.", StringComparison.Ordinal) && !IsPlainName(rawKey))
                throw new SmartWireException(
                    $"connection string: the Session.<name> key at part {partNo} has a name with characters other than letters, digits, '_', '.' and '-'");
            // Review of PR #279: a repeated key won last, so
            // "SecurityLevel=3;...;SecurityLevel=0" (or an unquoted password
            // "x;SecurityLevel=0") gave a cleartext session. Refuse a repeat
            // of any key. User and Username are the same key.
            // #290: look the name up by its canonical form (the one that passed
            // KnownKeySet), not by OrdinalIgnoreCase: a key spelled with U+212A
            // (Kelvin sign) lower-cases to 'k' but is not OrdinalIgnoreCase equal,
            // and First() threw InvalidOperationException outside Open()'s try.
            string canon = key == "user" ? "username" : key;
            if (!key.StartsWith("session.", StringComparison.Ordinal) && seenParts.TryGetValue(canon, out int firstPart))
                throw new SmartWireException(
                    $"connection string: key '{KnownKeys.FirstOrDefault(k => k.ToLowerInvariant() == canon || (canon == "username" && k == "Username")) ?? canon}' "
                  + $"is given twice (parts {firstPart} and {partNo}); give each key once");
            seenParts[canon] = partNo;
            i = eq + 1;
            while (i < n && cs[i] != ';' && char.IsWhiteSpace(cs[i])) i++;
            string value;
            if (i < n && (cs[i] == '"' || cs[i] == '\''))
            {
                char q = cs[i++];
                var sb = new System.Text.StringBuilder();
                bool closed = false;
                while (i < n)
                {
                    if (cs[i] == q)
                    {
                        if (i + 1 < n && cs[i + 1] == q) { sb.Append(q); i += 2; continue; }
                        i++;
                        closed = true;
                        break;
                    }
                    sb.Append(cs[i++]);
                }
                if (!closed)
                    throw new SmartWireException(
                        $"connection string: the quoted value of key '{rawKey}' (part {partNo}) has no closing quote");
                while (i < n && cs[i] != ';' && char.IsWhiteSpace(cs[i])) i++;
                if (i < n && cs[i] != ';')
                    throw new SmartWireException(
                        $"connection string: text follows the closing quote of key '{rawKey}' (part {partNo})");
                value = sb.ToString();
            }
            else
            {
                int vs = i;
                while (i < n && cs[i] != ';') i++;
                value = cs[vs..i].Trim();
            }
            // #102 9.2: a session setting given twice is an error, never last-wins
            if (key.StartsWith("session.", StringComparison.Ordinal) && map.ContainsKey(key))
                throw new SmartWireException(
                    IsPlainName(rawKey)
                        ? $"session setting '{rawKey["session.".Length..]}' is given twice in the connection string (as '{key}' and '{key}')"
                        : $"a session setting is given twice in the connection string (part {partNo})");
            map[key] = value;
        }
        return map;
    }

    /// <summary>#227: the known key at an edit distance of at most 2
    /// (case is ignored), or null. Only such a key is a typing error that
    /// the error message may name.</summary>
    private static string? NearestKnownKey(string key)
    {
        foreach (var k in KnownKeys)
            if (EditDistance(key, k.ToLowerInvariant()) <= 2) return k;
        return null;
    }

    private static int EditDistance(string a, string b)
    {
        if (Math.Abs(a.Length - b.Length) > 2) return 3;
        var d = new int[a.Length + 1, b.Length + 1];
        for (int x = 0; x <= a.Length; x++) d[x, 0] = x;
        for (int y = 0; y <= b.Length; y++) d[0, y] = y;
        for (int x = 1; x <= a.Length; x++)
            for (int y = 1; y <= b.Length; y++)
                d[x, y] = Math.Min(Math.Min(d[x - 1, y] + 1, d[x, y - 1] + 1),
                                   d[x - 1, y - 1] + (a[x - 1] == b[y - 1] ? 0 : 1));
        return d[a.Length, b.Length];
    }

    /// <summary>#227: a plain key name: letters, digits, '_', '.' and '-'
    /// (session setting aliases such as Time-Zone), at most 64 characters.</summary>
    private static bool IsPlainName(string k) =>
        k.Length is > 0 and <= 64 && k.All(ch => char.IsAsciiLetterOrDigit(ch) || ch is '_' or '.' or '-');

    /// <summary>#227: read a whole-number key, with a default when the key
    /// is absent, and refuse a value that is not a number in [min, max].
    /// The error names the key and the allowed values.</summary>
    private static int ParseIntKey(Dictionary<string, string> p, string key, string name,
                                   int dflt, int min, int max, string rule)
    {
        if (!p.TryGetValue(key, out var raw)) return dflt;
        if (int.TryParse(raw, System.Globalization.NumberStyles.Integer,
                         System.Globalization.CultureInfo.InvariantCulture, out int v)
            && v >= min && v <= max)
            return v;
        throw new SmartWireException($"connection string: {rule}");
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
    /// <summary>9.10.1: the server text of a late cancel that aborted the
    /// open transaction after its statement had ended, else null.</summary>
    private string? _lateAbort;

    private string FailedTxText() => _lateAbort is { } t
        ? $"the transaction was rolled back, not committed: a cancel request reached the server after a statement had ended and aborted the transaction (server: {t})"
        : "the transaction was rolled back, not committed: a statement in it failed";

    private string LateAbortSuffix() => _lateAbort is { } t
        ? $" (a cancel request reached the server after a statement had ended; server: {t})" : "";
    /// <summary>The transaction that BeginTransaction opened, while open.</summary>
    private SmartWireTransaction? _apiTx;

    /// <summary>True while a transaction is open on this connection.</summary>
    public bool InTransaction => _inTx;

    /// <summary>Batch B2: a statement of the open transaction failed.</summary>
    internal bool TxFailed => _txFailed;

    /// <summary>Rule 18: the load helper failed a load whose INSERT ran in
    /// the caller's transaction. Commit then throws; only Rollback runs.</summary>
    internal void MarkTxFailedByLoad() { if (_inTx) _txFailed = true; }

    // ---- batch B2: the bulk load (CATALOG-AND-LOAD.md section 7) --------------

    /// <summary>
    /// Load rows from memory into a table through ONE external-table
    /// statement (<c>INSERT INTO t SELECT * FROM EXTERNAL '&lt;file&gt;'</c>)
    /// from a private temporary file. Each row is an array of values in the
    /// order of the columns: <paramref name="columns"/>, or the columns of
    /// the existing table. For a new table a column with a type uses it; a
    /// column with no type takes its type from the rules of bulk-load.json
    /// (every value counts). For an existing table its types decide. A plain
    /// name folds to the case of the server (<c>orders</c> loads ORDERS); a
    /// name in double quotes keeps its case. <paramref name="schema"/> null
    /// is the current schema. <paramref name="maxErrors"/> is the number of
    /// bad rows that the load may leave out (0: one bad row fails the load).
    /// With no open transaction the load runs CREATE TABLE and the INSERT in
    /// one transaction of its own; in the caller's transaction it never
    /// commits. A table that the load created does not stay after a failed
    /// load. The result counts the rows from the command tag of the INSERT.
    /// </summary>
    /// <exception cref="ArgumentException">A name, a column list or a row
    /// is not usable; nothing was sent to the server.</exception>
    /// <exception cref="SmartWireException">The load failed. SQLSTATE 22000:
    /// the server refused more rows than maxErrors allows
    /// (<see cref="SmartWireException.BadRows"/> names them).</exception>
    public SmartWireLoadResult LoadRows(string table, IEnumerable<object?[]> rows, IEnumerable<SmartWireLoadColumn>? columns = null,
        string? schema = null, SmartWireLoadCreate create = SmartWireLoadCreate.IfMissing, int maxErrors = 0)
        => LoadRowsA(table, rows, null, columns, schema, create, maxErrors, false, default).GetAwaiter().GetResult();

    /// <summary>Load mapping rows: each row maps a column name to its value.
    /// With no <paramref name="columns"/> the names are the keys of the first
    /// row, and every row must have exactly these keys. See
    /// <see cref="LoadRows(string, IEnumerable{object?[]}, IEnumerable{SmartWireLoadColumn}?, string?, SmartWireLoadCreate, int)"/>.</summary>
    public SmartWireLoadResult LoadRows(string table, IEnumerable<IReadOnlyDictionary<string, object?>> rows, IEnumerable<SmartWireLoadColumn>? columns = null,
        string? schema = null, SmartWireLoadCreate create = SmartWireLoadCreate.IfMissing, int maxErrors = 0)
        => LoadRowsA(table, null, rows, columns, schema, create, maxErrors, false, default).GetAwaiter().GetResult();

    /// <summary>The async form of LoadRows (array rows).</summary>
    public Task<SmartWireLoadResult> LoadRowsAsync(string table, IEnumerable<object?[]> rows, IEnumerable<SmartWireLoadColumn>? columns = null,
        string? schema = null, SmartWireLoadCreate create = SmartWireLoadCreate.IfMissing, int maxErrors = 0, CancellationToken cancellationToken = default)
        => LoadRowsA(table, rows, null, columns, schema, create, maxErrors, true, cancellationToken).AsTask();

    /// <summary>The async form of LoadRows (mapping rows).</summary>
    public Task<SmartWireLoadResult> LoadRowsAsync(string table, IEnumerable<IReadOnlyDictionary<string, object?>> rows, IEnumerable<SmartWireLoadColumn>? columns = null,
        string? schema = null, SmartWireLoadCreate create = SmartWireLoadCreate.IfMissing, int maxErrors = 0, CancellationToken cancellationToken = default)
        => LoadRowsA(table, null, rows, columns, schema, create, maxErrors, true, cancellationToken).AsTask();

    /// <summary>
    /// Load a CSV file into a table. The file is UTF-8 (a BOM is removed).
    /// <paramref name="header"/> true: the first record names the columns,
    /// and <paramref name="columns"/> replaces those names. An unquoted empty
    /// field is NULL; a quoted empty field ("") is the empty string. For a
    /// new table the type of each column comes from the text rules and the
    /// type rules of bulk-load.json: the load reads EVERY row of the file
    /// before it decides. A bad row names its CSV line. The other rules are
    /// those of LoadRows.
    /// </summary>
    public SmartWireLoadResult LoadCsv(string table, string path, bool header = true, char delimiter = ',', char? quote = '"',
        IEnumerable<SmartWireLoadColumn>? columns = null, string? schema = null, SmartWireLoadCreate create = SmartWireLoadCreate.IfMissing, int maxErrors = 0)
        => LoadCsvA(table, path, header, delimiter, quote, columns, schema, create, maxErrors, false, default).GetAwaiter().GetResult();

    /// <summary>The async form of <see cref="LoadCsv"/>.</summary>
    public Task<SmartWireLoadResult> LoadCsvAsync(string table, string path, bool header = true, char delimiter = ',', char? quote = '"',
        IEnumerable<SmartWireLoadColumn>? columns = null, string? schema = null, SmartWireLoadCreate create = SmartWireLoadCreate.IfMissing, int maxErrors = 0,
        CancellationToken cancellationToken = default)
        => LoadCsvA(table, path, header, delimiter, quote, columns, schema, create, maxErrors, true, cancellationToken).AsTask();

    private async ValueTask<SmartWireLoadResult> LoadRowsA(string table, IEnumerable<object?[]>? seq, IEnumerable<IReadOnlyDictionary<string, object?>>? maps,
        IEnumerable<SmartWireLoadColumn>? columns, string? schema, SmartWireLoadCreate create, int maxErrors, bool async, CancellationToken ct)
    {
        BulkLoad.CheckCommon(table, schema, create, maxErrors);
        var given = BulkLoad.ParseColumns(columns);
        if (seq is null && maps is null) throw new ArgumentNullException("rows", "LoadRows: rows must not be null");
        var seqList = seq is null ? null : seq as IReadOnlyList<object?[]> ?? seq.ToList();
        var mapList = maps is null ? null : maps as IReadOnlyList<IReadOnlyDictionary<string, object?>> ?? maps.ToList();
        List<string>? names = null;
        if (mapList is { Count: > 0 } && given is null)
            names = (mapList[0] ?? throw new ArgumentException("LoadRows: row 1 is null")).Keys.ToList();
        return await BulkLoad.LoadA(this, new RowsSource(seqList, mapList), table, schema, create, maxErrors, given, names, async, ct).ConfigureAwait(false);
    }

    private async ValueTask<SmartWireLoadResult> LoadCsvA(string table, string path, bool header, char delimiter, char? quote,
        IEnumerable<SmartWireLoadColumn>? columns, string? schema, SmartWireLoadCreate create, int maxErrors, bool async, CancellationToken ct)
    {
        BulkLoad.CheckCommon(table, schema, create, maxErrors);
        var given = BulkLoad.ParseColumns(columns);
        ArgumentNullException.ThrowIfNull(path);
        if (delimiter is '\r' or '\n')
            throw new ArgumentException("LoadCsv: the delimiter must not be CR or LF", nameof(delimiter));
        if (quote is '\r' or '\n')
            throw new ArgumentException("LoadCsv: the quote must not be CR or LF", nameof(quote));
        if (quote == delimiter)
            throw new ArgumentException("LoadCsv: the quote and the delimiter must differ", nameof(quote));
        var src = new CsvSource(path, header, delimiter, quote, LoadRules.Shipped.Section("csv_rules"));
        var names = src.HeaderNames(wanted: given is null);
        return await BulkLoad.LoadA(this, src, table, schema, create, maxErrors, given, names, async, ct).ConfigureAwait(false);
    }

    internal const string RolledBackNotCommitted = "the transaction was rolled back, not committed";

    /// <summary>#248: the error for a connection lost during the COMMIT
    /// round trip. SQLSTATE 08007 (transaction resolution unknown).</summary>
    internal static SmartWireException CommitOutcomeUnknown(Exception cause) => new(
        "commit outcome unknown: the connection was lost during COMMIT, so the driver cannot know "
      + "whether the server committed the transaction or rolled it back; check the data before you "
      + "run the transaction again (" + cause.Message + ")", "08007", cause);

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
        => TrackedA(sql, s => new ValueTask<T>(send(s)), false).GetAwaiter().GetResult();

    /// <summary>#1016: Tracked for one code path. With async=true the send
    /// and every statement that Tracked adds (the ROLLBACK of a failed
    /// transaction or after a cancel) use real async socket I/O.</summary>
    internal async ValueTask<T> TrackedA<T>(string sql, Func<string, ValueTask<T>> send, bool async)
    {
        // #155 rule F: one statement at a time, refused before any state change.
        // #982: read the session once. Lock and unlock the SAME session, and
        // refuse it when Close gave it to the pool in the meantime. Else the
        // lock of a pooled session stays held, and the next connection gets
        // "connection busy" for ever.
        var lockedWire = Wire;
        lockedWire.CheckNoReader(); // #816
        BeforeLockHook?.Invoke();
        if (!lockedWire.Gate.TryEnter(async)) throw lockedWire.Busy();
        try
        {
            if (!ReferenceEquals(lockedWire, Wire)) throw new SmartWireException(ReturnedToPool);
            _notices = Array.Empty<string>();
            string kw = FirstKeyword(sql);
            // #248: COMMIT, COMMIT WORK and END all end the transaction with a
            // commit. Review of PR #279: check every statement of a
            // multi-statement text, not only the first one.
            var kws = StatementKeywords(sql);
            bool commitText = kw is "COMMIT" or "END";
            bool anyCommit = kws.Any(k => k is "COMMIT" or "END");
            bool anyBegin = kws.Any(k => k is "BEGIN" or "START");
            bool wasInTx = _inTx;
            // #982: a pooled session that a statement can have changed is
            // not given back to the pool. Marked before the send: a failed
            // statement can have changed it too.
            if (_lease is not null && !_sessionDirty && ChangesSession(sql)) _sessionDirty = true;
            // 9.10.1 rule 2: a cancel of the statement before reached the
            // session after its answer and aborted the transaction. Read
            // that late 'E' first; it is never the answer of this statement.
            string? lateErr;
            try { lateErr = await Wire.ConsumeLateA(async).ConfigureAwait(false); }
            catch (Exception) when (Wire.IsClosed)
            {
                // The session sent other data after the answer: the wire
                // closed it. The connection must say so too.
                WireClosed();
                throw;
            }
            if (lateErr is not null)
            {
                string w = "smartwire: WARNING - a cancel request reached the session after the statement before had ended; the server answered: " + lateErr;
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
                if (_inTx) { _txFailed = true; _lateAbort = lateErr; }
            }
            if (_txFailed)
            {
                if (commitText)
                {
                    // A COMMIT of a failed transaction rolls back on the server.
                    // Say so: send ROLLBACK and fail, so nothing reads as committed.
                    // The text first: the ROLLBACK clears the late-cancel record.
                    string failedText = FailedTxText();
                    await TrackedA("ROLLBACK", s => TxSendA(s, async), async).ConfigureAwait(false);
                    throw new SmartWireException(failedText, "40000");
                }
                if (kw != "ROLLBACK") throw new SmartWireException(AbortedText + LateAbortSuffix(), "25P02");
            }
            T r;
            Wire.ClearLastSent();
            Wire.TxOpenBefore = _inTx; // 9.10.1: the wire waits for a late 'E' only in a transaction
            try
            {
                r = await send(sql).ConfigureAwait(false);
            }
            catch (Exception e) when (Wire.LastSent)
            {
                // #248: the connection was lost during the COMMIT round trip.
                // The COMMIT can have landed before the loss, so nobody knows
                // the outcome: never say "rolled back". The transaction
                // object must not say so later either.
                bool commitLost = Wire.IsClosed && anyCommit && (wasInTx || anyBegin);
                if (commitLost) _apiTx?.Ended("COMMIT-UNKNOWN");
                // #155 rule G: the state first, then the user's handler.
                if (Wire.IsClosed) WireClosed();
                // A client-side refusal at 'Z': the server statement ran, so
                // follow its tags, but the transaction did not fail.
                else if (Wire.LastRefusedInStep) { MarkRolledBackCommits(kws); Track(); }
                else
                {
                    // "BEGIN; bad" ends with the BEGIN applied, and then failed.
                    if (_inTx) _txFailed = true;
                    MarkRolledBackCommits(kws);
                    Track();
                    if (_inTx) _txFailed = true;
                    // 9.10.1: the answer was complete, and a late cancel aborted the transaction.
                    if (_inTx && Wire.LateCancelAbort) _lateAbort = Wire.LateCancelText ?? e.Message;
                }
                PublishNotices();
                await RollbackAfterCancelA(sql, async).ConfigureAwait(false);
                if (commitLost) throw CommitOutcomeUnknown(e);
                // #282: "COMMIT ignored; ...; error": the COMMIT also failed.
                if (!Wire.IsClosed && Wire.LastIgnoredCommits.Count > 0)
                    throw new SmartWireException(RolledBackNotCommitted + ": the server ignored the COMMIT: "
                        + Wire.LastIgnoredCommits[0] + "; then a later statement failed: " + e.Message, "40000", e);
                throw;
            }
            // Review of PR #279: mark the transaction object as rolled back
            // BEFORE Track(). Track() sees the tag COMMIT and records
            // "COMMIT", and the first record wins, so a later tx.Commit()
            // would return OK with nothing committed.
            string? rolledBack = MarkRolledBackCommits(kws);
            bool ignored = Track();
            if (ignored) { _inTx = true; _txFailed = true; }
            PublishNotices();
            if (ignored)
                throw new SmartWireException("the server ignored the statement: " + AbortedText, "25P02");
            if (rolledBack is not null)
                throw new SmartWireException(RolledBackNotCommitted + ": " + rolledBack, "40000");
            return r;
        }
        finally { lockedWire.Gate.Exit(); }
    }

    /// <summary>
    /// #248, #282: find a COMMIT of the last query text that the server
    /// rolled back, and mark the API transaction as rolled back. Two signs:
    /// (1) the COMMIT statement got the tag ROLLBACK (#248); (2) the COMMIT
    /// tag came with the NOTICE "COMMIT ignored" (#282: NPS 7.2 and 11.2
    /// answer the COMMIT of an aborted transaction so, and roll back). The
    /// wire records sign 2 per statement. Sign 1 needs the statement of each
    /// tag: when the statement count and the tag count differ, only the
    /// first statement is checked. Returns the reason, or null.
    /// </summary>
    private string? MarkRolledBackCommits(List<string> kws)
    {
        string? why = null;
        if (Wire.LastIgnoredCommits.Count > 0)
            why = "the server ignored the COMMIT: " + Wire.LastIgnoredCommits[0];
        else
        {
            var tags = Wire.LastTags;
            int n = kws.Count == tags.Count ? tags.Count : Math.Min(1, Math.Min(kws.Count, tags.Count));
            for (int i = 0; i < n && why is null; i++)
                if (kws[i] is "COMMIT" or "END" && tags[i] == "ROLLBACK")
                    why = "the server answered COMMIT with ROLLBACK";
        }
        if (why is not null) _apiTx?.Ended("ROLLBACK");
        return why;
    }

    /// <summary>The first keyword of each statement of a SQL text, in
    /// order. ';' separates statements outside quotes and comments. A part
    /// with only blanks and comments is no statement (the server sends no
    /// tag for it).</summary>
    internal static List<string> StatementKeywords(string sql)
    {
        var kws = new List<string>();
        foreach (var p in StatementParts(sql))
        {
            if (IsBlankOrComment(p)) continue;
            kws.Add(FirstKeyword(p));
        }
        return kws;
    }

    /// <summary>#982: true when the text ends with ';' (blanks and comments
    /// may follow it), so a batch adds no ';' after it.</summary>
    internal static bool EndsWithSeparator(string sql)
    {
        var parts = StatementParts(sql);
        return parts.Count > 1 && IsBlankOrComment(parts[^1]);
    }

    /// <summary>#488: the refusal text for a SQL SET DATESTYLE.</summary>
    internal const string DatestyleRefused =
        "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in the ISO style only, "
        + "and another DateStyle makes it decode dates wrongly (#488); format a date in SQL with TO_CHAR";

    /// <summary>#488: true when a statement of the text is SET [SESSION |
    /// LOCAL] DATESTYLE. The driver sets DateStyle ISO at connect and parses
    /// ISO date text only, so another style breaks every later date read.
    /// </summary>
    internal static bool SetsDatestyle(string sql)
    {
        if (sql.IndexOf("DATESTYLE", StringComparison.OrdinalIgnoreCase) < 0) return false;
        foreach (var p in StatementParts(sql))
        {
            if (KeywordFrom(p, 0, out int e) != "SET") continue;
            string w = SetNameFrom(p, e, out int e2);
            if (w is "SESSION" or "LOCAL") w = SetNameFrom(p, e2, out _);
            if (w == "DATESTYLE") return true;
        }
        return false;
    }

    /// <summary>QUOTED SET NAME (review of #1126): NPS accepts SET
    /// "DATESTYLE" and SET "datestyle" (proven live on 7.2 and 11.2), so the
    /// name after SET is a plain word or a double-quoted name, read by its
    /// content ("" is one quote) and compared without case. A quoted
    /// SESSION or LOCAL is returned with a mark, so it is never taken as
    /// the keyword.</summary>
    private static string SetNameFrom(string sql, int i, out int end)
    {
        string w = KeywordFrom(sql, i, out end);
        if (w.Length > 0 || end >= sql.Length || sql[end] != '"') return w;
        var sb = new System.Text.StringBuilder();
        int j = end + 1;
        while (j < sql.Length)
        {
            if (sql[j] == '"')
            {
                if (j + 1 < sql.Length && sql[j + 1] == '"') { sb.Append('"'); j += 2; continue; }
                end = j + 1;
                string name = sb.ToString().ToUpperInvariant();
                return name is "SESSION" or "LOCAL" ? "\"" + name : name;
            }
            sb.Append(sql[j++]);
        }
        end = sql.Length;
        return "";   // an unterminated quote: the server refuses the text
    }

    /// <summary>The statements of a SQL text, split at ';' outside quotes,
    /// comments and procedure bodies.</summary>
    private static List<string> StatementParts(string sql)
    {
        var parts = new List<string>();
        int start = 0, i = 0, n = sql.Length;
        bool inBody = false;
        while (i < n)
        {
            char ch = sql[i];
            if (char.IsLetter(ch) || ch == '_')
            {
                // #290: a CREATE PROCEDURE body between BEGIN_PROC and
                // END_PROC holds ';' and the words BEGIN and COMMIT. It is
                // one statement. The splitter may miss a check, but it must
                // never invent a COMMIT that the user did not send.
                int e = i + 1;
                while (e < n && (char.IsLetterOrDigit(sql[e]) || sql[e] == '_')) e++;
                string w = sql[i..e];
                if (!inBody && w.Equals("BEGIN_PROC", StringComparison.OrdinalIgnoreCase) && IsCreateProcedure(sql[start..i])) inBody = true;
                else if (inBody && w.Equals("END_PROC", StringComparison.OrdinalIgnoreCase)) inBody = false;
                i = e;
            }
            else if (ch is '\'' or '"')
            {
                int e = i + 1;
                while (e < n && !(sql[e] == ch && (e + 1 >= n || sql[e + 1] != ch))) e += sql[e] == ch ? 2 : 1;
                i = e + 1;
            }
            else if (string.CompareOrdinal(sql, i, "--", 0, 2) == 0)
            {
                // A "--" comment ends at the first CR or LF (NPS rule).
                i = SqlText.LineCommentEnd(sql, i);
            }
            else if (string.CompareOrdinal(sql, i, "/*", 0, 2) == 0)
            {
                int e = SkipBlockComment(sql, i);
                i = e < 0 ? n : e;
            }
            else if (ch == ';' && !inBody) { parts.Add(sql[start..i]); start = ++i; }
            else i++;
        }
        parts.Add(sql[start..]);
        return parts;
    }

    /// <summary>#290: NPS accepts nested comments, so a comment ends at the
    /// "*/" that matches its own "/*", not at the first "*/". Without the
    /// depth count, "/* /* x */ COMMIT; */ ROLLBACK" shows a COMMIT that the
    /// user never sent. Returns the index after the comment, or -1 when it
    /// is not closed. The caller must point at a "/*".</summary>
    private static int SkipBlockComment(string s, int i) => SqlText.SkipBlockComment(s, i);

    /// <summary>#290: true when the text starts with CREATE [OR REPLACE]
    /// PROCEDURE.</summary>
    private static bool IsCreateProcedure(string head)
    {
        int at = 0;
        if (KeywordFrom(head, at, out at) != "CREATE") return false;
        string k = KeywordFrom(head, at, out at);
        if (k == "OR")
        {
            if (KeywordFrom(head, at, out at) != "REPLACE") return false;
            k = KeywordFrom(head, at, out at);
        }
        return k == "PROCEDURE";
    }

    private static bool IsBlankOrComment(string p)
    {
        int i = 0, n = p.Length;
        while (i < n)
        {
            if (char.IsWhiteSpace(p[i])) i++;
            else if (string.CompareOrdinal(p, i, "--", 0, 2) == 0) i = SqlText.LineCommentEnd(p, i);   // ends at CR or LF
            else if (string.CompareOrdinal(p, i, "/*", 0, 2) == 0) { int e = SkipBlockComment(p, i); i = e < 0 ? n : e; }
            else return false;
        }
        return true;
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
    private async ValueTask RollbackAfterCancelA(string sql, bool async)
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
        try { await TrackedA("ROLLBACK", s => Wire.QueryWithDeadlineA(s, CancelRollbackDeadline, async), async).ConfigureAwait(false); }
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
        _lateAbort = null;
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
                _lateAbort = null;
            }
            else if (tag == "COMMIT" || tag == "ROLLBACK")
            {
                if (_inTx) { _apiTx?.Ended(tag); _apiTx = null; }
                _inTx = false;
                _txFailed = false;
                _lateAbort = null;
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
        // PR #1055 review: the handler runs inside the session lock. An async
        // owner holds the lock by its call flow (IoGate), and a task that the
        // handler starts would inherit that flow and pass the lock while the
        // owner holds it. With the flow suppressed, such a task starts with
        // no owner mark and gets "connection busy", as for a sync owner.
        bool suppress = !ExecutionContext.IsFlowSuppressed();
        AsyncFlowControl flow = suppress ? ExecutionContext.SuppressFlow() : default;
        try { InfoMessage(this, new SmartWireNoticeEventArgs(_notices)); }
        catch (Exception e)
        {
            string w = $"smartwire: WARNING - an InfoMessage handler threw {e.GetType().Name}: {e.Message}";
            Console.Error.WriteLine(w);
            SessionSettings.Debug?.Invoke(w);
        }
        finally { if (suppress) flow.Undo(); }
    }

    /// <summary>The first keyword after blanks and comments, upper case.</summary>
    internal static string FirstKeyword(string sql) => KeywordFrom(sql, 0, out _);

    /// <summary>The first keyword at or after index <paramref name="i"/>,
    /// after blanks and comments; <paramref name="end"/> is the index after
    /// it.</summary>
    private static string KeywordFrom(string sql, int i, out int end)
    {
        int n = sql.Length;
        end = n;
        while (i < n)
        {
            if (char.IsWhiteSpace(sql[i])) i++;
            else if (string.CompareOrdinal(sql, i, "--", 0, 2) == 0)
            {
                // A "--" comment ends at the first CR or LF (NPS rule).
                i = SqlText.LineCommentEnd(sql, i);
            }
            else if (string.CompareOrdinal(sql, i, "/*", 0, 2) == 0)
            {
                int e = SkipBlockComment(sql, i);
                if (e < 0) return "";
                i = e;
            }
            else break;
        }
        // #290: the word runs through '_' and digits, so END_PROC is not END
        // and BEGIN_PROC is not BEGIN.
        int j = i;
        while (j < n && (char.IsLetter(sql[j]) || (j > i && (char.IsDigit(sql[j]) || sql[j] == '_')))) j++;
        end = j;
        return sql[i..j].ToUpperInvariant();
    }

    /// <summary>
    /// Open a transaction (BEGIN). NPS runs every transaction as
    /// SERIALIZABLE and has no other level, so every level is accepted and
    /// the transaction reports Serializable (a stricter level than asked for
    /// is allowed). Chaos is refused: NPS cannot give it.
    /// </summary>
    protected override DbTransaction BeginDbTransaction(IsolationLevel il) => BeginA(il, false).GetAwaiter().GetResult();

    /// <summary>#1016: BEGIN with real async socket I/O.</summary>
    protected override async ValueTask<DbTransaction> BeginDbTransactionAsync(IsolationLevel il, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return await BeginA(il, true).ConfigureAwait(false);
    }

    /// <summary>#1016: the typed async BeginTransaction.</summary>
    public new async ValueTask<SmartWireTransaction> BeginTransactionAsync(CancellationToken cancellationToken = default)
        => (SmartWireTransaction)await BeginDbTransactionAsync(IsolationLevel.Unspecified, cancellationToken).ConfigureAwait(false);

    private async ValueTask<DbTransaction> BeginA(IsolationLevel il, bool async)
    {
        if (State != ConnectionState.Open)
            throw new InvalidOperationException("BeginTransaction: the connection is not open");
        if (il == IsolationLevel.Chaos)
            throw new NotSupportedException("netezza: isolation level Chaos is not supported; NPS runs every transaction as Serializable");
        if (_inTx)
            throw new InvalidOperationException(
                "BeginTransaction: a transaction is already in progress on this connection, and NPS has no nested transactions; commit or roll it back first");
        await TrackedA("BEGIN", s => TxSendA(s, async), async).ConfigureAwait(false);
        if (!_inTx)
            throw new SmartWireException($"BEGIN did not open a transaction (tags: {string.Join(", ", Wire.LastTags)})");
        return _apiTx = new SmartWireTransaction(this);
    }

    /// <summary>Test seam: runs before each BEGIN, COMMIT or ROLLBACK that
    /// the transaction code sends; a test throws from it.</summary>
    internal Action<string>? TxSendHook;

    private ValueTask<NpsResult?> TxSendA(string sql, bool async)
    {
        TxSendHook?.Invoke(sql);
        return async ? Wire.QueryAsync(sql) : new ValueTask<NpsResult?>(Wire.Query(sql));
    }

    internal void CommitTransaction() => CommitTransactionA(false).GetAwaiter().GetResult();

    internal async ValueTask CommitTransactionA(bool async)
    {
        if (!_inTx)
            throw new SmartWireException("Commit: no transaction is open on the server; nothing was committed", "40000");
        if (_txFailed)
        {
            // The text first: the ROLLBACK clears the late-cancel record.
            string failedText = FailedTxText();
            await TrackedA("ROLLBACK", s => TxSendA(s, async), async).ConfigureAwait(false);
            throw new SmartWireException(failedText, "40000");
        }
        try
        {
            await TrackedA("COMMIT", s => TxSendA(s, async), async).ConfigureAwait(false);
        }
        catch (SmartWireException e) when (WireProtocol.IsBusy(e) || e.SqlState == "08007"
                                           || (e.SqlState == "40000" && !_inTx))
        {
            // busy: refused before the send. 08007: see Tracked (#248).
            // 40000 with no open transaction: Tracked saw a ROLLBACK answer
            // or the notice "COMMIT ignored" (#248, #282); the message is final.
            throw;
        }
        catch (Exception e) when (Wire.IsClosed && Wire.LastSent)
        {
            // #248: the socket is closed after the COMMIT went out, so a
            // ROLLBACK cannot be sent and the outcome of the COMMIT is not
            // known. Never claim a rollback. A COMMIT that was never sent is
            // not "outcome unknown": the closed session rolled back.
            throw CommitOutcomeUnknown(e);
        }
        catch (Exception e)
        {
            // The connection is alive and the COMMIT failed (a server error
            // answer, or a failure before the send): end the transaction, so
            // the next statement starts clean, and never report a commit.
            if (_inTx && !Wire.IsClosed)
            {
                try { await TrackedA("ROLLBACK", s => TxSendA(s, async), async).ConfigureAwait(false); }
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

    internal void RollbackTransaction() => RollbackTransactionA(false).GetAwaiter().GetResult();

    internal async ValueTask RollbackTransactionA(bool async)
    {
        if (!_inTx) return;
        await TrackedA("ROLLBACK", s => TxSendA(s, async), async).ConfigureAwait(false);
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

/// <summary>CATALOG-AND-LOAD.md section 6: the state of a connection pool
/// (<see cref="SmartWireConnection.GetPoolStats"/>). <c>Size</c> is the number
/// of NPS sessions of the pool (idle plus in use). <c>Waits</c> counts the
/// Open calls that found no free slot and waited. <c>Timeouts</c> counts the
/// Open calls that gave up after PoolTimeout.</summary>
public sealed record SmartWirePoolStats(int Size, int Idle, int InUse, int MaxSize, long Waits, long Timeouts);
