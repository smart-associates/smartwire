using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace SmartAssociates.SmartWire;

// Session settings (#102). The contract is docs/session-settings.md. The
// option space is the catalog session-settings.json (an embedded copy of
// smartwire-drivers/session-settings.json) plus optional site rows from the
// file that SMARTWIRE_SESSION_CATALOG names. No setting name is coded here.

/// <summary>One catalog row.</summary>
internal sealed class SessionRow
{
    public int RuleOrder;
    public string Name = "";
    public string[] Aliases = Array.Empty<string>();
    public string Apply = "";
    public string? SqlTemplate;
    public string? Show;
    public string Type = "";
    public string[]? Allowed;
    public double? Min, Max;
    public int? MaxLength;
    public bool IsActive;
    public string? ReasonExcluded;
}

/// <summary>One resolved setting: the row, the checked value, its SQL
/// literal (null for apply=client) and the source that gave it.</summary>
internal sealed record SessionValue(SessionRow Row, string Raw, string? Literal, string Source)
{
    /// <summary>The statement to run, or null for apply=client.</summary>
    public string? Sql => Literal is null ? null : Row.SqlTemplate!.Replace("{value}", Literal);
}

/// <summary>The settings for one connection target.</summary>
internal sealed class ResolvedSession
{
    /// <summary>The apply=set values, in rule_order.</summary>
    public List<SessionValue> SetRows { get; } = new();
    /// <summary>query_timeout in seconds; 0 means no limit.</summary>
    public int QueryTimeout { get; set; }
    public string? QueryTimeoutSource { get; set; }
}

internal sealed class SessionCatalog
{
    private const string ResourceName = "SmartAssociates.SmartWire.session-settings.json";
    private static readonly Lazy<List<SessionRow>> Shipped = new(() =>
    {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName)
            ?? throw new SmartWireException($"session settings: embedded catalog {ResourceName} is missing");
        using var r = new StreamReader(s, Encoding.UTF8);
        return ParseRows(r.ReadToEnd(), "shipped catalog");
    });

    /// <summary>The embedded catalog bytes, for the copy-equality test.</summary>
    internal static byte[] ShippedBytes()
    {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName)!;
        using var m = new MemoryStream();
        s.CopyTo(m);
        return m.ToArray();
    }

    private readonly Dictionary<string, SessionRow> _byName = new(StringComparer.Ordinal);
    private readonly Dictionary<string, SessionRow> _byKey = new(StringComparer.Ordinal);

    public IEnumerable<SessionRow> Rows => _byName.Values;

    /// <summary>The one name normalisation, used on both sides of every
    /// lookup: trim, lower case, and '-', '.' and space become '_'.</summary>
    public static string Normalise(string name)
    {
        var sb = new StringBuilder(name.Trim().ToLowerInvariant());
        sb.Replace('-', '_').Replace('.', '_').Replace(' ', '_');
        return sb.ToString();
    }

    /// <summary>Shipped rows, then the site rows from the file that
    /// SMARTWIRE_SESSION_CATALOG names. A missing or malformed site file is
    /// an error.</summary>
    private static readonly Lazy<SessionCatalog> ShippedOnly = new(() =>
    {
        var c = new SessionCatalog();
        foreach (var row in Shipped.Value) c.Put(row, "shipped catalog");
        c.Reindex();
        return c;
    });
    private static readonly object CacheLock = new();
    private static string? _siteKey;
    private static SessionCatalog? _siteCatalog;
    /// <summary>How many times a site catalog was read and parsed (9.8 test).</summary>
    internal static int SiteLoads;

    /// <summary>9.8: the shipped catalog loads once per process; the merged
    /// catalog is reloaded only when the site file's path, size or
    /// modification time changes.</summary>
    public static SessionCatalog Load(Func<string, string?> getenv)
    {
        var site = getenv("SMARTWIRE_SESSION_CATALOG");
        if (string.IsNullOrEmpty(site)) return ShippedOnly.Value;
        const string kind = "site catalog";
        if (!Path.IsPathRooted(site))
            throw new SmartWireException($"session settings: {kind} '{site}' (SMARTWIRE_SESSION_CATALOG) is not an absolute path");
        // 9.1.1 and 9.9.1: the machine-file trust checks run on EVERY load;
        // missing = error. Only the parse is cached, keyed on path and text.
        string text = SessionSettings.ReadTrustedText(site, kind, machineTrust: true)
            ?? throw new SmartWireException($"session settings: cannot read the {kind} '{site}' (SMARTWIRE_SESSION_CATALOG): the file does not exist");
        string key = site + "\0" + text;
        lock (CacheLock)
            if (key == _siteKey && _siteCatalog is not null) return _siteCatalog;
        var cat = new SessionCatalog();
        foreach (var row in Shipped.Value) cat.Put(row, "shipped catalog");
        foreach (var row in ParseRows(text, $"site catalog '{site}'")) cat.Put(row, $"site catalog '{site}'");
        cat.Reindex();
        lock (CacheLock) { _siteKey = key; _siteCatalog = cat; SiteLoads++; }
        return cat;
    }

    private void Put(SessionRow row, string where)
    {
        // A site row replaces the shipped row with the same name.
        _byName[Normalise(row.Name)] = row;
    }

    private void Reindex()
    {
        _byKey.Clear();
        foreach (var row in _byName.Values)
        {
            foreach (var k in row.Aliases.Prepend(row.Name).Select(Normalise))
            {
                if (_byKey.TryGetValue(k, out var other) && !ReferenceEquals(other, row))
                    throw new SmartWireException(
                        $"session settings: catalog name or alias '{k}' is used by both '{other.Name}' and '{row.Name}'");
                _byKey[k] = row;
            }
        }
    }

    /// <summary>Find the row for a name, or throw the contract error.</summary>
    public SessionRow Lookup(string name, string source)
    {
        if (!_byKey.TryGetValue(Normalise(name), out var row))
            throw new SmartWireException($"unknown session setting '{name}' (from {source})");
        if (!row.IsActive)
            throw new SmartWireException(
                $"session setting '{name}' is not enabled: {row.ReasonExcluded ?? "no reason recorded"} (from {source})");
        return row;
    }

    private static readonly string[] Types = { "bool", "int", "number", "enum", "string", "timezone" };

    internal static List<SessionRow> ParseRows(string json, string where)
    {
        var rows = new List<SessionRow>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("settings", out var arr) || arr.ValueKind != JsonValueKind.Array)
                throw new FormatException("no 'settings' array");
            int i = 0;
            foreach (var e in arr.EnumerateArray())
            {
                i++;
                var r = new SessionRow
                {
                    RuleOrder = e.GetProperty("rule_order").GetInt32(),
                    Name = Req(e, "name"),
                    Aliases = e.TryGetProperty("aliases", out var al) && al.ValueKind == JsonValueKind.Array
                        ? al.EnumerateArray().Select(a => a.GetString() ?? "").ToArray()
                        : Array.Empty<string>(),
                    Apply = Req(e, "apply"),
                    SqlTemplate = Opt(e, "sql_template"),
                    Show = Opt(e, "show"),
                    Type = Req(e, "type"),
                    Allowed = e.TryGetProperty("allowed", out var aw) && aw.ValueKind == JsonValueKind.Array
                        ? aw.EnumerateArray().Select(a => a.GetString() ?? "").ToArray()
                        : null,
                    Min = Num(e, "min"),
                    Max = Num(e, "max"),
                    MaxLength = Num(e, "max_length") is double ml ? (int)ml : null,
                    IsActive = e.GetProperty("is_active").GetBoolean(),
                    ReasonExcluded = Opt(e, "reason_excluded"),
                };
                if (!seen.Add(Normalise(r.Name))) throw new FormatException($"row {i}: duplicate name '{r.Name}'");
                if (r.Apply != "set" && r.Apply != "client") throw new FormatException($"row {i} '{r.Name}': apply '{r.Apply}' is not set or client");
                if (!Types.Contains(r.Type)) throw new FormatException($"row {i} '{r.Name}': unknown type '{r.Type}'");
                // 9.1.2: a client row only for a client setting this driver implements
                if (r.Apply == "client" && Array.IndexOf(ClientSettings, Normalise(r.Name)) < 0)
                    throw new FormatException($"session setting '{r.Name}': apply=client is not implemented by this driver");
                if (r.IsActive && r.Apply == "set" && r.SqlTemplate is null)
                    throw new FormatException($"row {i} '{r.Name}': an active set row needs a sql_template");
                if (r.SqlTemplate is not null && TemplateProblem(r.SqlTemplate) is string tp)
                    throw new FormatException($"row {i} '{r.Name}': sql_template {tp}");
                if (r.IsActive && r.Type == "enum" && (r.Allowed is null || r.Allowed.Length == 0))
                    throw new FormatException($"row {i} '{r.Name}': an active enum row needs 'allowed'");
                // 9.1.4: an enum value goes into SQL bare, so it must be a plain word
                if (r.Type == "enum" && r.Allowed is not null)
                    foreach (var a in r.Allowed)
                        if (!PlainWord.IsMatch(a))
                            throw new FormatException($"row {i} '{r.Name}': allowed value '{a}' is not a plain word (^[A-Za-z0-9_]+$)");
                rows.Add(r);
            }
        }
        catch (Exception e) when (e is JsonException or FormatException or InvalidOperationException or KeyNotFoundException)
        {
            throw new SmartWireException($"session settings: malformed {where}: {e.Message}", e);
        }
        return rows;
    }

    /// <summary>Client settings implemented in driver code (9.1.2).</summary>
    internal static readonly string[] ClientSettings = { "query_timeout" };
    internal static readonly Regex PlainWord = new("^[A-Za-z0-9_]+$", RegexOptions.CultureInvariant);

    /// <summary>9.1.3: null when the template is acceptable, else the reason.</summary>
    internal static string? TemplateProblem(string t)
    {
        int n = 0;
        for (int at = t.IndexOf("{value}", StringComparison.Ordinal); at >= 0; at = t.IndexOf("{value}", at + 1, StringComparison.Ordinal)) n++;
        if (n != 1) return $"must contain {{value}} exactly once (found {n})";
        if (!t.StartsWith("SET ", StringComparison.OrdinalIgnoreCase) && !t.StartsWith("ALTER SESSION SET ", StringComparison.OrdinalIgnoreCase))
            return "must start with 'SET ' or 'ALTER SESSION SET '";
        if (t.Contains(';') || t.Contains('\'') || t.Contains('"') || t.Contains("--") || t.Contains("/*"))
            return "must not contain ';', a quote, '--' or '/*'";
        return null;
    }

    private static string Req(JsonElement e, string p) =>
        Opt(e, p) ?? throw new FormatException($"missing '{p}'");
    private static string? Opt(JsonElement e, string p) =>
        e.TryGetProperty(p, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    private static double? Num(JsonElement e, string p) =>
        e.TryGetProperty(p, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetDouble() : null;
}

internal static class SessionSettings
{
    /// <summary>Optional debug sink: one line per applied setting.</summary>
    internal static Action<string>? Debug;

    /// <summary>
    /// Merge the four sources (machine file &lt; user file &lt; environment
    /// &lt; connection string) for one target, check every winning value and
    /// build its literal. Throws SmartWireException with the source on any
    /// error. Reads no network.
    /// </summary>
    public static ResolvedSession Resolve(string host, int port, string database,
        IReadOnlyDictionary<string, string> connectionKeys, Func<string, string?>? getenv = null)
    {
        getenv ??= Environment.GetEnvironmentVariable;
        var cat = SessionCatalog.Load(getenv);
        var merged = new Dictionary<SessionRow, (string Raw, string Source)>(ReferenceEqualityComparer.Instance);

        // One source at a time (9.2): a row given twice in the same source is
        // an error; a later source replaces an earlier one row by row.
        void AddSource(string sourceName, IEnumerable<(string Name, string Value, string Source)> items)
        {
            var seen = new Dictionary<SessionRow, string>(ReferenceEqualityComparer.Instance);
            foreach (var (name, value, source) in items)
            {
                var row = cat.Lookup(name, source);
                if (seen.TryGetValue(row, out var first))
                    throw new SmartWireException(
                        $"session setting '{row.Name}' is given twice in {sourceName} (as '{first}' and '{name}')");
                seen[row] = name;
                merged[row] = (value, source);
            }
        }

        foreach (var (path, machine) in new[] { (MachineFile(getenv), true), (UserFile(getenv), false) })
        {
            if (string.IsNullOrEmpty(path)) continue;
            foreach (var (label, items) in ReadFile(path, machine, host, port, database)) AddSource(label, items);
        }

        AddSource("the environment", EnvPairs(getenv).Select(kv => (kv.Key[Prefix.Length..], kv.Value, $"environment variable {kv.Key}")));

        AddSource("the connection string", connectionKeys
            .Where(kv => kv.Key.StartsWith("session.", StringComparison.OrdinalIgnoreCase))
            .Select(kv => (kv.Key["session.".Length..], kv.Value, $"connection string key {kv.Key}")));

        var res = new ResolvedSession();
        foreach (var (row, (raw, source)) in merged.OrderBy(m => m.Key.RuleOrder).ThenBy(m => m.Key.Name, StringComparer.Ordinal))
        {
            string lit = Literal(row, raw, source);
            if (row.Apply == "set")
                res.SetRows.Add(new SessionValue(row, raw, lit, source));
            else if (SessionCatalog.Normalise(row.Name) == "query_timeout")
            {
                // A client row is implemented in driver code: query_timeout is
                // the one this driver knows (docs/session-settings.md section 7).
                res.QueryTimeout = int.Parse(lit, CultureInfo.InvariantCulture);
                res.QueryTimeoutSource = source;
            }
            else
                throw new SmartWireException(
                    $"session setting '{row.Name}' has apply=client, which this driver does not implement (from {source})");
        }
        return res;
    }

    internal const string Prefix = "SMARTWIRE_SESSION_";
    private static readonly HashSet<string> Reserved = new(StringComparer.OrdinalIgnoreCase)
    { "SMARTWIRE_SESSION_CATALOG", "SMARTWIRE_SESSION_MACHINE_FILE", "SMARTWIRE_SESSION_USER_FILE" };

    /// <summary>Test seam: the environment variable names to scan. The
    /// default getenv has no enumeration, so the real process environment is
    /// listed and each value is read back through getenv.</summary>
    internal static Func<IEnumerable<string>> EnvNames = () =>
        Environment.GetEnvironmentVariables().Keys.Cast<string>();

    private static IEnumerable<KeyValuePair<string, string>> EnvPairs(Func<string, string?> getenv)
    {
        foreach (var name in EnvNames().OrderBy(n => n, StringComparer.Ordinal))
        {
            if (!name.StartsWith(Prefix, StringComparison.OrdinalIgnoreCase) || Reserved.Contains(name)) continue;
            var v = getenv(name);
            if (v is not null) yield return new(name, v);
        }
    }

    /// <summary>Test seam: the OS that picks the default paths.</summary>
    internal static Func<bool> IsWindows = OperatingSystem.IsWindows;

    internal static string? MachineFile(Func<string, string?> getenv)
    {
        var o = getenv("SMARTWIRE_SESSION_MACHINE_FILE");
        if (o is not null) return Absolute(o, "SMARTWIRE_SESSION_MACHINE_FILE"); // empty switches the file off
        return IsWindows() ? UnderFolder(getenv, "ProgramData", "machine file") : "/etc/smartwire/session.conf";
    }

    internal static string? UserFile(Func<string, string?> getenv)
    {
        var o = getenv("SMARTWIRE_SESSION_USER_FILE");
        if (o is not null) return Absolute(o, "SMARTWIRE_SESSION_USER_FILE");
        return IsWindows() ? UnderFolder(getenv, "APPDATA", "user file") : UnderFolder(getenv, "HOME", "user file", ".smartwire");
    }

    /// <summary>9.4: a missing or empty folder variable means no file, never
    /// a relative path.</summary>
    private static string? UnderFolder(Func<string, string?> getenv, string variable, string kind, string sub = "SmartWire")
    {
        var dir = getenv(variable);
        if (string.IsNullOrEmpty(dir) || !Path.IsPathRooted(dir))
        {
            Debug?.Invoke($"session settings: {variable} is {(string.IsNullOrEmpty(dir) ? "missing or empty" : "not an absolute path")}, so there is no {kind}");
            return null;
        }
        return Path.Combine(dir, sub, "session.conf");
    }

    private static string Absolute(string path, string variable) =>
        path.Length == 0 || Path.IsPathRooted(path) ? path
            : throw new SmartWireException($"session settings: {variable} '{path}' is not an absolute path");

    private static readonly Regex SectionTarget = new(@"^(?<h>[^:/\s]+):(?<p>[0-9]+)/(?<d>[^/\s]+)$", RegexOptions.CultureInvariant);

    /// <summary>
    /// Read one INI file and return the pairs that apply to the target:
    /// [default] first, then the matching [host:port/database] section, so
    /// the section wins. A missing file gives nothing; an unreadable or
    /// malformed file is an error with the path and line number.
    /// </summary>
    internal static List<(string Label, List<(string, string, string)> Items)> ReadFile(
        string path, bool machine, string host, int port, string database)
    {
        string kind = machine ? "machine file" : "user file";
        string? text = ReadTrustedText(path, kind, machine);
        if (text is null) return new();
        var lines = text.Split('\n').Select(l => l.TrimEnd('\r')).ToArray();

        var dflt = new List<(string, string, string)>();
        var target = new List<(string, string, string)>();
        string targetLabel = "";
        int targetLine = 0;
        List<(string, string, string)>? current = null;
        bool inSection = false;
        string label = "";
        for (int i = 0; i < lines.Length; i++)
        {
            int ln = i + 1;
            string t = lines[i].Trim();
            if (t.Length == 0 || t[0] == '#' || t[0] == ';') continue;
            if (t[0] == '[')
            {
                if (t[^1] != ']')
                    throw new SmartWireException($"session settings: {kind} '{path}' line {ln}: section header has no closing ']'");
                string sec = t[1..^1].Trim();
                inSection = true;
                label = sec;
                if (sec.Equals("default", StringComparison.OrdinalIgnoreCase)) { current = dflt; continue; }
                var m = SectionTarget.Match(sec);
                if (!m.Success)
                    throw new SmartWireException(
                        $"session settings: {kind} '{path}' line {ln}: section [{sec}] is not [default] or [host:port/database]");
                bool hit = m.Groups["h"].Value.Equals(host, StringComparison.OrdinalIgnoreCase)
                           && int.TryParse(m.Groups["p"].Value, NumberStyles.None, CultureInfo.InvariantCulture, out var p) && p == port
                           && m.Groups["d"].Value.Equals(database, StringComparison.OrdinalIgnoreCase);
                if (hit && targetLabel.Length > 0 && targetLabel != sec)
                    throw new SmartWireException(
                        $"session settings: {kind} '{path}' line {ln}: a second section [{sec}] for the same target as [{targetLabel}] at line {targetLine}");
                if (hit && targetLabel.Length == 0) { targetLabel = sec; targetLine = ln; }
                current = hit ? target : null;
                continue;
            }
            int eq = t.IndexOf('=');
            if (eq <= 0)
                throw new SmartWireException($"session settings: {kind} '{path}' line {ln}: expected 'name = value'");
            if (!inSection)
                throw new SmartWireException(
                    $"session settings: {kind} '{path}' line {ln}: a setting must be inside a [default] or [host:port/database] section");
            current?.Add((t[..eq].Trim(), t[(eq + 1)..].Trim(), $"{kind} {path} line {ln} [{label}]"));
        }
        // each section is its own source (9.2); the target section comes last
        return new() { ($"{kind} '{path}' [default]", dflt), ($"{kind} '{path}' [{targetLabel}]", target) };
    }

    /// <summary>
    /// Read a session file or the site catalog with the trust checks:
    /// no link or reparse point on the file or its directory (by path, then
    /// again after the open), one handle for the owner/mode/ACL check and
    /// the read. Null when the file does not exist.
    /// </summary>
    internal static string? ReadTrustedText(string path, string kind, bool machineTrust)
    {
        RefuseReparse(path, path, kind, "the file");
        string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
        if (dir is not null) RefuseReparse(dir, path, kind, "its directory");
        if (!File.Exists(path))
        {
            if (Directory.Exists(path))
                throw new SmartWireException($"session settings: {kind} '{path}' is a directory");
            return null;
        }
        using var fs = OpenNoFollow(path, kind);
        if (OperatingSystem.IsWindows()) CheckWindowsAcl(path, machineTrust, fs, kind);
        else CheckOwnership(path, machineTrust, fs, kind);
        RefuseReparse(path, path, kind, "the file");
        try
        {
            using var rd = new StreamReader(fs, new UTF8Encoding(false, true), false);
            return rd.ReadToEnd();
        }
        catch (Exception e)
        {
            throw new SmartWireException($"session settings: cannot read {kind} '{path}': {e.Message}", e);
        }
    }

    // ---- POSIX ownership and mode ----------------------------------------

    [DllImport("libc", EntryPoint = "getuid")]
    private static extern uint GetUid();
    [DllImport("libc", EntryPoint = "statx", SetLastError = true)]
    private static extern int Statx(int dirfd, string path, int flags, uint mask, byte[] buf);
    [DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern int PosixOpen(string path, int flags);
    [DllImport("libSystem.dylib", EntryPoint = "fstat", SetLastError = true)]
    private static extern int MacFstat(int fd, byte[] buf);
    [DllImport("libSystem.dylib", EntryPoint = "fstat$INODE64", SetLastError = true)]
    private static extern int MacFstat64(int fd, byte[] buf);
    [DllImport("libSystem.dylib", EntryPoint = "lstat", SetLastError = true)]
    private static extern int MacLstat(string path, byte[] buf);
    [DllImport("libSystem.dylib", EntryPoint = "lstat$INODE64", SetLastError = true)]
    private static extern int MacLstat64(string path, byte[] buf);

    /// <summary>Refuse a path that is a symbolic link, junction or other
    /// reparse point. Reads the link itself, never its target.</summary>
    internal static void RefuseReparse(string path, string file, string kind, string what)
    {
        bool link;
        try
        {
            var fi = new FileInfo(path);
            var di = new DirectoryInfo(path);
            link = fi.LinkTarget is not null || di.LinkTarget is not null
                   || ((fi.Exists || di.Exists) && (fi.Attributes & FileAttributes.ReparsePoint) != 0);
        }
        catch (Exception e)
        {
            throw new SmartWireException($"session settings: cannot check {kind} '{path}' for a link: {e.Message}", e);
        }
        if (link)
            throw new SmartWireException(
                $"session settings: refused {kind} '{file}': {what}{(path == file ? "" : $" '{path}'")} is a symbolic link, junction or other reparse point");
    }

    /// <summary>Open the file once for reading. POSIX: O_NOFOLLOW, and the
    /// opened handle must be the same inode as the lstat of the path.</summary>
    private static FileStream OpenNoFollow(string path, string kind)
    {
        try
        {
            if (OperatingSystem.IsWindows())
                return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            int noFollow, cloexec;
            if (OperatingSystem.IsMacOS()) { noFollow = 0x100; cloexec = 0x1000000; }
            else
            {
                noFollow = RuntimeInformation.ProcessArchitecture switch
                {
                    Architecture.X64 or Architecture.X86 or Architecture.S390x or Architecture.LoongArch64 => 0x20000,
                    Architecture.Arm or Architecture.Arm64 or Architecture.Ppc64le => 0x8000,
                    var a => throw new IOException($"O_NOFOLLOW is not known for architecture {a}"),
                };
                cloexec = 0x80000;
            }
            var before = LinkStat(path);
            int fd = PosixOpen(path, noFollow | cloexec); // O_RDONLY = 0
            if (fd < 0)
            {
                int errno = Marshal.GetLastPInvokeError();
                throw new IOException(errno is 40 or 62 ? "the file is a symbolic link" : $"open errno {errno}");
            }
            var fs = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle((IntPtr)fd, true), FileAccess.Read);
            var after = HandleStat(fs);
            if (after.Dev != before.Dev || after.Ino != before.Ino)
            {
                fs.Dispose();
                throw new IOException("the file changed between the check and the open");
            }
            return fs;
        }
        catch (Exception e) when (e is not SmartWireException)
        {
            throw new SmartWireException($"session settings: cannot read {kind} '{path}': {e.Message}", e);
        }
    }

    internal readonly record struct PosixStat(ulong Dev, ulong Ino, uint Uid, uint Mode);

    internal static PosixStat LinkStat(string path)
    {
        var buf = new byte[256];
        if (OperatingSystem.IsLinux())
        {
            const int AT_FDCWD = -100, AT_SYMLINK_NOFOLLOW = 0x100;
            if (Statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW, 0x7FF, buf) != 0)
                throw new IOException($"statx errno {Marshal.GetLastPInvokeError()}");
            return LinuxStat(buf);
        }
        int rc = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? MacLstat(path, buf) : MacLstat64(path, buf);
        if (rc != 0) throw new IOException($"lstat errno {Marshal.GetLastPInvokeError()}");
        return MacStatBuf(buf);
    }

    internal static PosixStat HandleStat(FileStream fs)
    {
        var buf = new byte[256];
        int fd = (int)fs.SafeFileHandle.DangerousGetHandle();
        if (OperatingSystem.IsLinux())
        {
            const int AT_EMPTY_PATH = 0x1000;
            if (Statx(fd, "", AT_EMPTY_PATH, 0x7FF, buf) != 0)
                throw new IOException($"statx errno {Marshal.GetLastPInvokeError()}");
            return LinuxStat(buf);
        }
        if (OperatingSystem.IsMacOS())
        {
            int rc = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? MacFstat(fd, buf) : MacFstat64(fd, buf);
            if (rc != 0) throw new IOException($"fstat errno {Marshal.GetLastPInvokeError()}");
            return MacStatBuf(buf);
        }
        throw new PlatformNotSupportedException($"no owner check for {RuntimeInformation.OSDescription}");
    }

    // struct statx: stx_uid @20, stx_mode @28, stx_ino @32, stx_dev_major @136, stx_dev_minor @140
    private static PosixStat LinuxStat(byte[] b) =>
        new(((ulong)BitConverter.ToUInt32(b, 136) << 32) | BitConverter.ToUInt32(b, 140),
            BitConverter.ToUInt64(b, 32), BitConverter.ToUInt32(b, 20), BitConverter.ToUInt16(b, 28));

    // macOS struct stat (64-bit inodes): st_dev i32 @0, st_mode u16 @4, st_ino u64 @8, st_uid u32 @16
    private static PosixStat MacStatBuf(byte[] b) =>
        new(BitConverter.ToUInt32(b, 0), BitConverter.ToUInt64(b, 8), BitConverter.ToUInt32(b, 16), BitConverter.ToUInt16(b, 4));

    /// <summary>Test seam: (owner uid, mode bits) of the open file, and the current uid.</summary>
    internal static Func<FileStream, (uint Uid, uint Mode)> StatOwner = fs => { var s = HandleStat(fs); return (s.Uid, s.Mode); };
    internal static Func<uint> CurrentUid = () => GetUid();

    /// <summary>The machine file must be owned by root, the user file by the
    /// current user; neither may be group- or world-writable. Checked on the
    /// handle that is then read.</summary>
    internal static void CheckOwnership(string path, bool machine, FileStream fs, string? kind = null)
    {
        kind ??= machine ? "machine file" : "user file";
        (uint uid, uint mode) st;
        try { st = StatOwner(fs); }
        catch (Exception e)
        {
            throw new SmartWireException($"session settings: cannot check the owner of {kind} '{path}': {e.Message}", e);
        }
        if ((st.mode & 0x12) != 0) // S_IWGRP 020 | S_IWOTH 002
            throw new SmartWireException(
                $"session settings: refused {kind} '{path}': it is group-writable or world-writable (mode {Convert.ToString(st.mode & 0xFFF, 8)})");
        // 9.5: machine file root only; user file the current uid or root
        uint want = machine ? 0u : CurrentUid();
        if (st.uid != want && (machine || st.uid != 0))
            throw new SmartWireException(
                $"session settings: refused {kind} '{path}': owner uid {st.uid} is not {(machine ? "root (0)" : $"the current user ({want}) or root (0)")}");
    }

    // ---- Windows owner and ACL (security review of #102) -------------------
    // C:\ProgramData inherits BUILTIN\Users:(CI)(WD,AD), so a standard user
    // can create C:\ProgramData\SmartWire\session.conf (measured on two
    // hosts). The machine file and its directory must therefore be owned by
    // SYSTEM, Administrators or TrustedInstaller, and no other principal may
    // hold a write-type right on either. The user file must be owned by the
    // current user.

    internal static readonly string[] TrustedSids =
    {
        "S-1-5-18", "S-1-5-32-544",
        "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
    };

    // WriteData|AppendData|WriteEA|WriteAttributes|DeleteSubdirectoriesAndFiles|
    // Delete|WRITE_DAC|WRITE_OWNER|GENERIC_WRITE|GENERIC_ALL
    internal const int WriteMask = 0x2 | 0x4 | 0x10 | 0x100 | 0x40 | 0x10000 | 0x40000 | 0x80000
                                   | 0x40000000 | 0x10000000;

    /// <summary>Pure decision for one path: null when it passes, else the reason.
    /// aces: (isAllow, sid, rights mask). Only Allow ACEs can grant a right.</summary>
    internal static string? WindowsAclProblem(string? ownerSid, IEnumerable<(bool Allow, string Sid, int Mask)> aces,
                                              bool machine, string? currentUserSid)
    {
        if (ownerSid is null) return "the owner cannot be read";
        if (machine)
        {
            if (Array.IndexOf(TrustedSids, ownerSid) < 0)
                return $"owner {ownerSid} is not SYSTEM, Administrators or TrustedInstaller";
            foreach (var a in aces)
                if (a.Allow && (a.Mask & WriteMask) != 0 && Array.IndexOf(TrustedSids, a.Sid) < 0)
                    return $"{a.Sid} has write access (mask 0x{a.Mask:x})";
            return null;
        }
        // 9.5: the user file may be owned by the current user or by a trusted
        // account (an elevated editor saves as Administrators), and no other
        // account may hold a write right.
        if (currentUserSid is null)
            return "the current user cannot be read";
        bool ok(string sid) => sid == currentUserSid || Array.IndexOf(TrustedSids, sid) >= 0;
        if (!ok(ownerSid))
            return $"owner {ownerSid} is not the current user ({currentUserSid}), SYSTEM, Administrators or TrustedInstaller";
        foreach (var a in aces)
            if (a.Allow && (a.Mask & WriteMask) != 0 && !ok(a.Sid))
                return $"{a.Sid} has write access (mask 0x{a.Mask:x})";
        return null;
    }

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static void CheckWindowsAcl(string path, bool machine, FileStream fs, string? kind = null)
    {
        kind ??= machine ? "machine file" : "user file";
        string? me = System.Security.Principal.WindowsIdentity.GetCurrent().User?.Value;
        var targets = machine ? new[] { path, Path.GetDirectoryName(Path.GetFullPath(path))! } : new[] { path };
        foreach (var t in targets)
        {
            string? why;
            try
            {
                // the file: from the open handle that is then read; the
                // directory: by path, after its reparse check
                System.Security.AccessControl.FileSystemSecurity sec = ReferenceEquals(t, path)
                    ? fs.GetAccessControl()
                    : new DirectoryInfo(t).GetAccessControl();
                var owner = sec.GetOwner(typeof(System.Security.Principal.SecurityIdentifier))?.Value;
                var aces = new List<(bool, string, int)>();
                foreach (System.Security.AccessControl.FileSystemAccessRule r in
                         sec.GetAccessRules(true, true, typeof(System.Security.Principal.SecurityIdentifier)))
                    aces.Add((r.AccessControlType == System.Security.AccessControl.AccessControlType.Allow,
                              r.IdentityReference.Value, (int)r.FileSystemRights));
                why = WindowsAclProblem(owner, aces, machine, me);
            }
            catch (Exception e)
            {
                throw new SmartWireException($"session settings: cannot check the owner and ACL of {kind} '{t}': {e.Message}", e);
            }
            if (why is not null)
                throw new SmartWireException($"session settings: refused {kind} '{path}': '{t}': {why}");
        }
    }

    // ---- values -------------------------------------------------------------

    // 9.3 grammars, verbatim from the contract
    private static readonly Regex IntRe = new(@"^[+-]?[0-9]+$", RegexOptions.CultureInvariant);
    private static readonly Regex NumRe = new(@"^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$", RegexOptions.CultureInvariant);
    private static readonly Regex TzOffset = new(@"(?i)(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]", RegexOptions.CultureInvariant);
    private static readonly Regex TzRe = new(@"^[A-Za-z][A-Za-z0-9_\-]*(/[A-Za-z0-9_\-]+)*$", RegexOptions.CultureInvariant);

    /// <summary>9.3: integer digits when integral and below 1e15 in
    /// magnitude, else the shortest round-trip form with a lower-case e.</summary>
    internal static string NumberLiteral(double d)
    {
        if (d == Math.Floor(d) && Math.Abs(d) < 1e15)
            return ((long)d).ToString(CultureInfo.InvariantCulture);
        // 9.9.5: scientific form from the shortest round-trip digits:
        // first digit, '.' and the rest if any, 'e', exponent with '-' only
        // when negative, no '+', no leading zeros (1e15, 1.5e20, 1e-7).
        string r = d.ToString("R", CultureInfo.InvariantCulture);
        string sign = r.StartsWith('-') ? "-" : "";
        r = r.TrimStart('-');
        int exp = 0;
        int ei = r.IndexOfAny(new[] { 'E', 'e' });
        if (ei >= 0) { exp = int.Parse(r[(ei + 1)..], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture); r = r[..ei]; }
        int dot = r.IndexOf('.');
        string digits = dot < 0 ? r : r[..dot] + r[(dot + 1)..];
        int point = dot < 0 ? r.Length : dot;
        int lz = 0;
        while (lz < digits.Length - 1 && digits[lz] == '0') lz++;
        digits = digits[lz..].TrimEnd('0');
        if (digits.Length == 0) digits = "0";
        exp += point - lz - 1;
        return sign + digits[0] + (digits.Length > 1 ? "." + digits[1..] : "") + "e" + exp.ToString(CultureInfo.InvariantCulture);
    }

    /// <summary>9.8: the client's zone list, once per process: lower-case
    /// id to canonical spelling (IANA ids on Linux and macOS).</summary>
    private static readonly Lazy<Dictionary<string, string>> Zones = new(() =>
    {
        var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var z in TimeZoneInfo.GetSystemTimeZones())
            if (z.HasIanaId) d.TryAdd(z.Id, z.Id);
        return d;
    });

    /// <summary>Check a raw value against its row and build the SQL literal
    /// from the checked value only (section 5).</summary>
    internal static string Literal(SessionRow row, string raw, string source)
    {
        // Review of PR #279: a connection string value can hold the tail of
        // an unquoted password, so the error never shows it. Values from
        // files and the environment are still shown.
        string shown = source.StartsWith("connection string key", StringComparison.Ordinal) ? "" : $" '{Printable(raw)}'";
        string Bad(string why) => throw new SmartWireException(
            $"session setting '{row.Name}': invalid value{shown}: {why} (from {source})");
        string v = raw.Trim();
        switch (row.Type)
        {
            case "bool":
                switch (v.ToLowerInvariant())
                {
                    case "true": case "on": case "1": case "yes": return "TRUE";
                    case "false": case "off": case "0": case "no": return "FALSE";
                    default: return Bad("expected true/false, on/off, 1/0 or yes/no");
                }
            case "int":
            {
                if (v.Length > 64) return Bad("longer than 64 characters");
                if (!IntRe.IsMatch(v) || !long.TryParse(v, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var n))
                    return Bad("expected a decimal integer");
                if (row.Min is double lo && n < lo) return Bad($"below the minimum {lo.ToString(CultureInfo.InvariantCulture)}");
                if (row.Max is double hi && n > hi) return Bad($"above the maximum {hi.ToString(CultureInfo.InvariantCulture)}");
                return n.ToString(CultureInfo.InvariantCulture);
            }
            case "number":
            {
                if (v.Length > 64) return Bad("longer than 64 characters");
                if (!NumRe.IsMatch(v) || !double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out var d) || !double.IsFinite(d))
                    return Bad("expected a finite decimal number");
                if (row.Min is double lo && d < lo) return Bad($"below the minimum {lo.ToString(CultureInfo.InvariantCulture)}");
                if (row.Max is double hi && d > hi) return Bad($"above the maximum {hi.ToString(CultureInfo.InvariantCulture)}");
                return NumberLiteral(d);
            }
            case "enum":
            {
                var hit = row.Allowed!.FirstOrDefault(a => a.Equals(v, StringComparison.OrdinalIgnoreCase));
                if (hit is null) return Bad($"expected one of {string.Join(", ", row.Allowed!)}");
                // bare in SQL, so the allowed spelling itself must be a plain word
                if (!Regex.IsMatch(hit, "^[A-Za-z0-9_]+$")) return Bad("the catalog's allowed value is not a plain word");
                return hit.ToUpperInvariant();
            }
            case "string":
            {
                // raw, not trimmed: a file or connection string value is
                // already trimmed by its parser
                foreach (char c in raw)
                    if (c < 0x20 || c > 0x7E) return Bad("only printable ASCII (0x20..0x7E) is allowed");
                if (row.MaxLength is int ml && raw.Length > ml) return Bad($"longer than {ml} characters");
                return "'" + raw.Replace("'", "''") + "'";
            }
            case "timezone":
                return "'" + CheckTimeZone(v, Bad) + "'";
            default:
                return Bad($"unknown type '{row.Type}'");
        }
    }

    /// <summary>Accept an IANA zone name that the client's time zone database
    /// knows, and UTC. NPS silently falls back to UTC for anything else, so an
    /// offset, a Windows zone id or an unknown name is refused.</summary>
    private static string CheckTimeZone(string v, Func<string, string> bad)
    {
        if (v.Equals("UTC", StringComparison.OrdinalIgnoreCase)) return "UTC";
        if (v.Equals("Etc/UTC", StringComparison.OrdinalIgnoreCase)) return "Etc/UTC";
        if (TzOffset.IsMatch(v)) return bad("an offset is refused; give an IANA time zone name such as Europe/Warsaw");
        if (!TzRe.IsMatch(v)) return bad("expected an IANA time zone name such as Europe/Warsaw");
        // case-insensitive match against the zone list, canonical spelling out
        if (Zones.Value.TryGetValue(v, out var canon)) return canon;
        if (v.StartsWith("posix/", StringComparison.OrdinalIgnoreCase) || v.StartsWith("right/", StringComparison.OrdinalIgnoreCase)
            || v.Equals("localtime", StringComparison.OrdinalIgnoreCase) || v.Equals("posixrules", StringComparison.OrdinalIgnoreCase)
            || v.Equals("Factory", StringComparison.OrdinalIgnoreCase))
            return bad("not an IANA time zone name");
        if (!TimeZoneInfo.TryFindSystemTimeZoneById(v, out var tz) || !tz.HasIanaId)
            return bad("not an IANA time zone name known to this client");
        // On Windows a lookup by IANA id goes through ICU; require the IANA
        // id to map, so a Windows-only id is never accepted.
        if (OperatingSystem.IsWindows() && !TimeZoneInfo.TryConvertIanaIdToWindowsId(v, out _))
            return bad("not an IANA time zone name known to this client");
        // a link name (for example US/Eastern) that is not in the list
        if (!tz.Id.Equals(v, StringComparison.OrdinalIgnoreCase))
            return bad("not an IANA time zone name known to this client");
        return tz.Id;
    }

    private static string Printable(string s)
    {
        var sb = new StringBuilder();
        foreach (char c in s.Length > 80 ? s[..80] + "..." : s)
            sb.Append(c >= 0x20 && c <= 0x7E ? c : '?');
        return sb.ToString();
    }
}
