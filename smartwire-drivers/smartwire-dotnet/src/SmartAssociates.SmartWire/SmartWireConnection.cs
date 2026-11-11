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
/// NPS runs each statement in its own implicit transaction on this channel
/// (auto-commit); BeginTransaction is not supported yet — issue explicit
/// BEGIN/COMMIT SQL if you need a block.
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
    public override string ServerVersion
    {
        get
        {
            var r = Wire.Query("SELECT version()")
                ?? throw new SmartWireException("version() returned nothing");
            return r.Rows[0][0] ?? "";
        }
    }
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
        Wire.Dispose();
        _state = ConnectionState.Closed;
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) Close();
        base.Dispose(disposing);
    }

    protected override DbCommand CreateDbCommand() => new SmartWireCommand(this);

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
    protected override DbTransaction BeginDbTransaction(IsolationLevel il)
        => throw new NotSupportedException("netezza: transactions are auto-commit on this channel; issue BEGIN/COMMIT SQL explicitly");
}
