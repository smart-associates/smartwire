using System.Data;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace SmartAssociates.SmartWire;

// Batch B2: the bulk load (CATALOG-AND-LOAD.md section 7). The Python
// driver (smartwire/load.py) is the reference; this is the same load in C#.
//
// Every rule is DATA: the embedded bulk-load.json, a byte-equal copy of
// smartwire-drivers/bulk-load.json. The SQL text, the USING options, the type
// of a new column, the CSV reading of a value, the encoding of a column and
// the escaping of a value come from the file. The only list in this code is
// the map from a .NET value to a kind (BulkLoad.KindOf).

/// <summary>Batch B2: when the bulk load creates the target table.</summary>
public enum SmartWireLoadCreate
{
    /// <summary>Create the table when it does not exist (the default).</summary>
    IfMissing,
    /// <summary>The table must exist; else the load throws.</summary>
    Never,
}

/// <summary>Batch B2: one column of a bulk load: a name and, for a new
/// table, an optional SQL type such as <c>NUMERIC(12,2)</c>. A plain name
/// folds to the case of the server; a name in double quotes keeps its case.
/// A string converts to a column with no type, and a (name, type) tuple to a
/// column with a type.</summary>
public sealed record SmartWireLoadColumn(string Name, string? Type = null)
{
    public static implicit operator SmartWireLoadColumn(string name) => new(name);
    public static implicit operator SmartWireLoadColumn((string Name, string? Type) column) => new(column.Name, column.Type);
}

/// <summary>Batch B2: one row that the server logged as bad in a load.
/// <see cref="Row"/> is the 1-based record of the load; <see cref="Line"/>
/// is the CSV line (LoadCsv only).</summary>
public sealed record SmartWireBadRow(long Row, long? Line, string Column, string Type, string Reason);

/// <summary>Batch B2: the result of a bulk load. <see cref="Inserted"/> comes
/// from the command tag of the INSERT, never from the number of rows sent.
/// <see cref="Rejected"/> is Sent - Inserted, and <see cref="BadRows"/> names
/// the rows that the server logged.</summary>
public sealed class SmartWireLoadResult
{
    internal SmartWireLoadResult(string table, long sent, long inserted, bool created, IReadOnlyList<SmartWireBadRow> badRows)
    {
        Table = table; Sent = sent; Inserted = inserted; Created = created; BadRows = badRows;
    }

    /// <summary>The target as quoted SQL: "SCHEMA"."TABLE".</summary>
    public string Table { get; }
    /// <summary>The number of rows written to the load file.</summary>
    public long Sent { get; }
    /// <summary>The number of rows that the INSERT inserted (its command tag).</summary>
    public long Inserted { get; }
    /// <summary>Sent - Inserted.</summary>
    public long Rejected => Sent - Inserted;
    /// <summary>True when the load created the table.</summary>
    public bool Created { get; }
    /// <summary>The rows that the server logged as bad.</summary>
    public IReadOnlyList<SmartWireBadRow> BadRows { get; }

    public override string ToString() => $"<SmartWireLoadResult {Table} sent={Sent} inserted={Inserted} rejected={Rejected} created={Created}>";
}

/// <summary>The reader of the embedded bulk-load.json.</summary>
internal sealed class LoadRules
{
    private const string ResourceName = "SmartAssociates.SmartWire.bulk-load.json";
    /// <summary>The 'version' of the file layout that this reader knows.</summary>
    internal const int SupportedVersion = 1;
    private static readonly Lazy<LoadRules> s_shipped = new(() => Parse(Encoding.UTF8.GetString(ShippedBytes())));

    internal static LoadRules Shipped => TestOverride ?? s_shipped.Value;

    /// <summary>Tests only: a changed rules document, to prove that a row of
    /// the file (not code) decides.</summary>
    internal static LoadRules? TestOverride;

    internal static byte[] ShippedBytes()
    {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName)
            ?? throw new SmartWireException("the embedded bulk-load.json is missing from the driver");
        using var ms = new MemoryStream();
        s.CopyTo(ms);
        return ms.ToArray();
    }

    internal readonly JsonElement Doc;
    private LoadRules(JsonElement doc) => Doc = doc;

    /// <summary>The structure that this reader relies on. The full check is
    /// the packaging gate packaging/bulk_load.py; this one makes a damaged or
    /// newer file an error at load time.</summary>
    internal static LoadRules Parse(string json)
    {
        JsonElement root;
        try
        {
            using var d = JsonDocument.Parse(json);
            root = d.RootElement.Clone();
        }
        catch (JsonException e)
        {
            throw new SmartWireException("bulk-load.json is not valid JSON: " + e.Message, e);
        }
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("version", out var v)
            || v.ValueKind != JsonValueKind.Number || v.GetInt32() != SupportedVersion)
            throw new SmartWireException($"bulk-load.json: the file version is not supported (this driver reads version {SupportedVersion})");
        foreach (var name in new[] { "statements", "using_options", "kind_merge", "type_rules", "text_rules",
                     "column_encodings", "float_text_rules", "value_refusals", "target_relation_types" })
            if (!root.TryGetProperty(name, out var e) || e.ValueKind != JsonValueKind.Array)
                throw new SmartWireException($"bulk-load.json: '{name}' must be a list");
        foreach (var name in new[] { "escape_rules", "csv_rules" })
            if (!root.TryGetProperty(name, out var e) || e.ValueKind != JsonValueKind.Object)
                throw new SmartWireException($"bulk-load.json: '{name}' must be an object");
        CheckRuleKeys(root);
        return new LoadRules(root);
    }

    /// <summary>RULE KEYS (review of jdbc #1117): every key of csv_rules and
    /// escape_rules, and every encoding, form and kind value, is one that
    /// this reader implements. Another key or value is an error at load
    /// time, never a silent hard-coded behaviour.</summary>
    private static void CheckRuleKeys(JsonElement root)
    {
        static SmartWireException Bad(string what) => new($"bulk-load.json: {what}; this driver does not implement it");
        static string? S(JsonElement o, string k) => o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        static bool IsBool(JsonElement o, string k) => o.TryGetProperty(k, out var v) && v.ValueKind is JsonValueKind.True or JsonValueKind.False;
        static bool OneChar(JsonElement e) => e.ValueKind == JsonValueKind.String && e.GetString()!.Length == 1;

        var csv = root.GetProperty("csv_rules");
        var csvKeys = new HashSet<string> { "encoding", "strip_bom", "unquoted_empty", "quoted_empty", "record_ends", "skip_empty_lines", "conflict_kind", "about" };
        foreach (var p in csv.EnumerateObject())
            if (!csvKeys.Contains(p.Name)) throw Bad($"csv_rules has the key '{p.Name}'");
        if (S(csv, "encoding") != "utf-8") throw Bad($"csv_rules.encoding is '{S(csv, "encoding")}' (only utf-8 is known)");
        if (S(csv, "unquoted_empty") != "null") throw Bad($"csv_rules.unquoted_empty is '{S(csv, "unquoted_empty")}' (only null is known)");
        if (S(csv, "quoted_empty") != "empty_string") throw Bad($"csv_rules.quoted_empty is '{S(csv, "quoted_empty")}' (only empty_string is known)");
        if (!IsBool(csv, "strip_bom")) throw Bad("csv_rules.strip_bom is not true or false");
        if (!IsBool(csv, "skip_empty_lines")) throw Bad("csv_rules.skip_empty_lines is not true or false");
        var ends = csv.TryGetProperty("record_ends", out var re) && re.ValueKind == JsonValueKind.Array
            ? re.EnumerateArray().Select(x => x.ValueKind == JsonValueKind.String ? x.GetString() : null).ToHashSet() : null;
        if (ends is null || !ends.SetEquals(new[] { "\r\n", "\n", "\r" }))
            throw Bad("csv_rules.record_ends is not [CR LF, LF, CR] (the only record ends that the reader knows)");
        var kinds = root.TryGetProperty("value_kinds", out var vk) && vk.ValueKind == JsonValueKind.Array
            ? vk.EnumerateArray().Select(r => S(r, "kind")).ToHashSet() : new HashSet<string?>();
        if (!kinds.Contains(S(csv, "conflict_kind"))) throw Bad($"csv_rules.conflict_kind is '{S(csv, "conflict_kind")}', not a value kind");

        var esc = root.GetProperty("escape_rules");
        var escKeys = new HashSet<string> { "delimiter", "escape", "null_marker", "record_end", "escaped_characters", "refused_characters", "about", "proof" };
        foreach (var p in esc.EnumerateObject())
            if (!escKeys.Contains(p.Name)) throw Bad($"escape_rules has the key '{p.Name}'");
        foreach (var k in new[] { "delimiter", "escape", "null_marker", "record_end" })
            if (S(esc, k) is not { Length: > 0 } t || t.Any(ch => ch > 0x7F)) throw Bad($"escape_rules.{k} is not an ASCII text");
        if (S(esc, "escape")!.Length != 1) throw Bad("escape_rules.escape is not one character");
        foreach (var k in new[] { "escaped_characters", "refused_characters" })
            if (!esc.TryGetProperty(k, out var a) || a.ValueKind != JsonValueKind.Array || !a.EnumerateArray().All(OneChar))
                throw Bad($"escape_rules.{k} is not a list of single characters");

        foreach (var r in root.GetProperty("column_encodings").EnumerateArray())
            if (S(r, "encoding") is not ("latin9" or "utf-8" or "ascii" or "binary"))
                throw Bad($"column_encodings has the encoding '{S(r, "encoding")}' (known: latin9, utf-8, ascii, binary)");
        foreach (var r in root.GetProperty("float_text_rules").EnumerateArray())
            if (S(r, "form") is not ("positional" or "shortest"))
                throw Bad($"float_text_rules has the form '{S(r, "form")}' (known: positional, shortest)");
        foreach (var r in root.GetProperty("text_rules").EnumerateArray())
            if (S(r, "kind") is not ("integer" or "decimal" or "float" or "boolean" or "date" or "timestamp" or "time" or "text"))
                throw Bad($"text_rules has the kind '{S(r, "kind")}', which cannot come from CSV text");
        foreach (var r in root.GetProperty("value_refusals").EnumerateArray())
            if (!IsBool(r, "ignore_case")) throw Bad("value_refusals.ignore_case is not true or false");

        // RULE KEYS (contract 7.5 rule 11, checks a to c; active rows only):
        // a limit stat or a placeholder that the reader does not know would
        // make a rule never match or a statement fail late. Refuse the file.
        static bool Active(JsonElement r) => r.TryGetProperty("is_active", out var a) && a.ValueKind == JsonValueKind.True;
        foreach (var r in root.GetProperty("type_rules").EnumerateArray().Where(Active))
        {
            foreach (var lim in r.GetProperty("limits").EnumerateArray())
            {
                foreach (var p in lim.EnumerateObject())
                    if (p.Name is not ("stat" or "min" or "max")) throw Bad($"type_rules has the limit key '{p.Name}'");
                if (S(lim, "stat") is not { } st || !KnownStats.Contains(st)) throw Bad($"type_rules has the limit stat '{S(lim, "stat")}'");
            }
            foreach (Match m in Placeholder.Matches(S(r, "template") ?? ""))
                if (!KnownStats.Contains(m.Groups[1].Value)) throw Bad($"type_rules has the placeholder '{{{m.Groups[1].Value}}}'");
        }
        foreach (var r in root.GetProperty("using_options").EnumerateArray().Where(Active))
            foreach (Match m in Placeholder.Matches(S(r, "value") ?? ""))
                if (m.Groups[1].Value is not ("maxerrors" or "logdir")) throw Bad($"using_options has the placeholder '{{{m.Groups[1].Value}}}'");
    }

    private static readonly HashSet<string> KnownStats = new(StringComparer.Ordinal)
        { "min_value", "max_value", "precision", "scale", "max_chars", "max_bytes" };

    internal JsonElement Section(string name) => Doc.GetProperty(name);

    /// <summary>The active rows of a section in the version range, in rule_order.</summary>
    internal List<JsonElement> Active(string section, int[] version) =>
        Doc.GetProperty(section).EnumerateArray()
            .OrderBy(r => r.GetProperty("rule_order").GetDouble())
            .Where(r => r.GetProperty("is_active").ValueKind == JsonValueKind.True && CatalogQueries.InRange(r, version))
            .ToList();

    private static readonly Regex Placeholder = new(@"\{([a-z_]+)\}", RegexOptions.CultureInvariant);

    internal static string Fill(string template, Func<string, string?> value, string what) =>
        Placeholder.Replace(template, m => value(m.Groups[1].Value)
            ?? throw new SmartWireException($"bulk-load.json: {what}: unknown placeholder {{{m.Groups[1].Value}}}"));

    /// <summary>The SQL of a statement row, with its placeholders filled.</summary>
    internal string Statement(string key, int[] version, IReadOnlyDictionary<string, string> values)
    {
        foreach (var row in Active("statements", version))
            if (CatalogQueries.Str(row, "key") == key)
                return Fill(CatalogQueries.Str(row, "sql")!, k => values.TryGetValue(k, out var v) ? v : null, $"statement '{key}'");
        throw new SmartWireException($"bulk-load.json has no active statement '{key}' for NPS {string.Join(".", version)}");
    }

    /// <summary>The first active row whose pattern matches the start of the
    /// text (the Python re.match rule).</summary>
    internal JsonElement FirstMatch(string section, int[] version, string field, string text)
    {
        foreach (var row in Active(section, version))
            if (StartMatch(CatalogQueries.Str(row, field)!, text)) return row;
        throw new SmartWireException($"bulk-load.json has no active {section} row for '{text}'");
    }

    internal static bool StartMatch(string pattern, string text) =>
        new Regex(@"\A(?:" + pattern + ")", RegexOptions.Singleline | RegexOptions.CultureInvariant).IsMatch(text);

    /// <summary>A pattern that must match the WHOLE text: '$' must not match
    /// before a final newline, and '.' matches every character (bulk-load.json
    /// text_rules_about).</summary>
    internal static Regex Full(string pattern, bool ignoreCase = false) =>
        new(@"\A(?:" + pattern + @")\z", RegexOptions.Singleline | RegexOptions.CultureInvariant | (ignoreCase ? RegexOptions.IgnoreCase : 0));
}

/// <summary>A value that cannot load; the load names the row and the column.</summary>
internal sealed class LoadValueException : Exception
{
    internal LoadValueException(string message) : base(message) { }
}

/// <summary>One loaded column: its name, its SQL type, how its values are
/// written, and (for a new column) the statistics of its values.</summary>
internal sealed class LoadCol
{
    internal LoadCol(string name, string? sqlType) { Name = name; Key = name; SqlType = sqlType; }
    internal string Name;
    /// <summary>The name that the caller gave (a key of a mapping row).</summary>
    internal string Key;
    internal string? SqlType;
    internal readonly HashSet<string> Kinds = new();
    internal BigInteger? Min, Max;
    internal int IntDigits, Scale;
    internal long MaxChars, MaxBytes;
    internal string Encoding = "", FloatForm = "";
    internal List<(Regex Pattern, string Reason)> Refusals = new();

    /// <summary>Collect the kind and the statistics of one value (pass 1).</summary>
    internal void Observe(string kind, object value, string? csvText = null)
    {
        Kinds.Add(kind);
        // LoadCsv: a conflict of kinds makes the column text, so the length
        // of every value counts.
        if (csvText is not null) MaxChars = Math.Max(MaxChars, BulkLoad.Chars(csvText));
        switch (kind)
        {
            case "integer":
                var v = (BigInteger)value;
                Min = Min is null || v < Min ? v : Min;
                Max = Max is null || v > Max ? v : Max;
                IntDigits = Math.Max(IntDigits, BigInteger.Abs(v).ToString(CultureInfo.InvariantCulture).Length);
                break;
            case "decimal":
                string t = ((string)value).TrimStart('-', '+');
                int dot = t.IndexOf('.');
                string whole = dot < 0 ? t : t[..dot];
                IntDigits = Math.Max(IntDigits, whole.TrimStart('0').Length);
                Scale = Math.Max(Scale, dot < 0 ? 0 : t.Length - dot - 1);
                break;
            case "text":
                MaxChars = Math.Max(MaxChars, BulkLoad.Chars((string)value));
                break;
            case "bytes":
                MaxBytes = Math.Max(MaxBytes, ((byte[])value).LongLength);
                break;
        }
    }

    internal Dictionary<string, BigInteger?> Stats() => new()
    {
        ["min_value"] = Min,
        ["max_value"] = Max,
        ["precision"] = Math.Max(1, IntDigits + Scale),
        ["scale"] = Scale,
        ["max_chars"] = Math.Max(1, MaxChars),
        ["max_bytes"] = Math.Max(1, MaxBytes),
    };

    /// <summary>The write rules of the column type (column_encodings,
    /// float_text_rules, value_refusals).</summary>
    internal void BindRules(LoadRules doc, int[] version)
    {
        string t = SqlType!.ToUpperInvariant();
        Encoding = CatalogQueries.Str(doc.FirstMatch("column_encodings", version, "format_type_pattern", t), "encoding")!;
        FloatForm = CatalogQueries.Str(doc.FirstMatch("float_text_rules", version, "format_type_pattern", t), "form")!;
        Refusals = doc.Active("value_refusals", version)
            .Where(r => LoadRules.StartMatch(CatalogQueries.Str(r, "format_type_pattern")!, t))
            .Select(r => (LoadRules.Full(CatalogQueries.Str(r, "text_pattern")!, r.GetProperty("ignore_case").ValueKind == JsonValueKind.True),
                          CatalogQueries.Str(r, "reason") ?? ""))
            .ToList();
    }
}

/// <summary>Escapes and encodes the fields of one record (escape_rules).</summary>
internal sealed class LoadWriter
{
    internal readonly byte[] Null, Delim, End;
    private readonly char _escape;
    private readonly HashSet<char> _escaped;
    private readonly List<char> _refused;
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);

    internal LoadWriter(JsonElement rules)
    {
        Null = System.Text.Encoding.ASCII.GetBytes(CatalogQueries.Str(rules, "null_marker")!);
        Delim = System.Text.Encoding.ASCII.GetBytes(CatalogQueries.Str(rules, "delimiter")!);
        End = System.Text.Encoding.ASCII.GetBytes(CatalogQueries.Str(rules, "record_end")!);
        _escape = CatalogQueries.Str(rules, "escape")![0];
        _escaped = rules.GetProperty("escaped_characters").EnumerateArray().Select(e => e.GetString()![0]).ToHashSet();
        _refused = rules.GetProperty("refused_characters").EnumerateArray().Select(e => e.GetString()![0]).ToList();
    }

    /// <summary>The bytes of one field. value is null, string or byte[].
    /// LoadValueException says why the value cannot load.</summary>
    internal byte[] Field(LoadCol col, object? value)
    {
        if (value is null) return Null;
        if (col.Encoding == "binary")
        {
            if (value is not byte[] b)
                throw new LoadValueException($"the column type {col.SqlType} takes bytes, not text");
            foreach (char c in _refused)
                if (c <= 0xFF && Array.IndexOf(b, (byte)c) >= 0)
                    throw new LoadValueException($"the byte 0x{(int)c:x2} cannot load (the server refuses it)");
            var o = new List<byte>(b.Length + 8);
            foreach (byte x in b)
            {
                if (x < 0x80 && _escaped.Contains((char)x)) o.Add((byte)_escape);
                o.Add(x);
            }
            return o.ToArray();
        }
        if (value is byte[]) throw new LoadValueException($"bytes cannot load into the column type {col.SqlType}");
        string s = (string)value;
        foreach (char c in _refused)
            if (s.Contains(c)) throw new LoadValueException($"the character U+{(int)c:X4} cannot load (the server refuses it)");
        foreach (var (pattern, reason) in col.Refusals)
            if (pattern.IsMatch(s)) throw new LoadValueException($"the value cannot load into {col.SqlType}: {reason}");
        var sb = new StringBuilder(s.Length + 8);
        foreach (char c in s)
        {
            if (_escaped.Contains(c)) sb.Append(_escape);
            sb.Append(c);
        }
        string text = sb.ToString();
        switch (col.Encoding)
        {
            case "latin9":
                var lb = new List<byte>(text.Length);
                int bad = Protocol.Latin9.TryEncode(text, lb);
                if (bad >= 0) throw new LoadValueException($"LATIN9 cannot hold the character {Describe(text, bad)}");
                return lb.ToArray();
            case "utf-8":
                try { return StrictUtf8.GetBytes(text); }
                catch (EncoderFallbackException) { throw new LoadValueException("UTF-8 cannot hold a lone surrogate character of the value"); }
            case "ascii":
                for (int i = 0; i < text.Length; i++)
                    if (text[i] > 0x7F) throw new LoadValueException($"ASCII cannot hold the character {Describe(text, i)}");
                return System.Text.Encoding.ASCII.GetBytes(text);
            default:
                throw new SmartWireException($"bulk-load.json: unknown column encoding '{col.Encoding}'");
        }
    }

    private static string Describe(string text, int i)
    {
        int cp = char.IsSurrogatePair(text, i) ? char.ConvertToUtf32(text, i) : text[i];
        // EXCEPTION PRIVACY (review of jdbc #1117): the code point and the
        // position name the problem; the text of the value stays out.
        return $"U+{cp:X4} at character {i + 1} of the value";
    }
}

/// <summary>The rules that read a CSV text value as a kind (text_rules).</summary>
internal sealed class LoadTextRules
{
    private readonly List<(Regex Pattern, string Kind)> _rules = new();
    private static readonly string[] TimeFormats = { "HH:mm:ss", "HH:mm:ss.f", "HH:mm:ss.ff", "HH:mm:ss.fff", "HH:mm:ss.ffff", "HH:mm:ss.fffff", "HH:mm:ss.ffffff" };
    private static readonly string[] StampFormats = TimeFormats.Select(t => "yyyy-MM-dd " + t).ToArray();

    internal LoadTextRules(LoadRules doc, int[] version)
    {
        foreach (var row in doc.Active("text_rules", version))
        {
            string kind = CatalogQueries.Str(row, "kind")!;
            if (kind is not ("integer" or "decimal" or "float" or "boolean" or "date" or "timestamp" or "time" or "text"))
                throw new SmartWireException($"bulk-load.json text_rules: the kind '{kind}' cannot come from CSV text");
            _rules.Add((LoadRules.Full(CatalogQueries.Str(row, "pattern")!), kind));
        }
    }

    /// <summary>After a pattern matches, the value must also convert to its
    /// kind; otherwise the next rule is tried ("2024-13-45" is text).</summary>
    private static bool Converts(string kind, string t) => kind switch
    {
        "integer" => BigInteger.TryParse(t, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out _),
        // The pattern gives the form; an exact decimal has no size limit.
        "decimal" => true,
        "float" => double.TryParse(t, NumberStyles.Float, CultureInfo.InvariantCulture, out _),
        "boolean" => t is "1" or "0",
        "date" => DateOnly.TryParseExact(t, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out _),
        "timestamp" => DateTime.TryParseExact(t, StampFormats, CultureInfo.InvariantCulture, DateTimeStyles.None, out _),
        "time" => TimeOnly.TryParseExact(t, TimeFormats, CultureInfo.InvariantCulture, DateTimeStyles.None, out _),
        _ => true,
    };

    internal string Kind(string text)
    {
        foreach (var (pattern, kind) in _rules)
            if (pattern.IsMatch(text) && Converts(kind, text)) return kind;
        throw new SmartWireException($"bulk-load.json text_rules: no rule reads a value of {text.Length} characters");
    }
}

/// <summary>The source of the rows of one load: LoadRows or LoadCsv.</summary>
internal abstract class LoadSource
{
    internal abstract string Label { get; }
    /// <summary>The kind of a column whose values conflict (LoadCsv: text), or null (LoadRows: an error).</summary>
    internal abstract string? ConflictKind { get; }
    /// <summary>The CSV line of each record (LoadCsv), else null.</summary>
    internal virtual CsvLineMap? LineOf => null;
    /// <summary>Pass 1: the statistics of every value. Returns the row count.</summary>
    internal abstract long Pass1(List<LoadCol> cols, LoadRules doc, int[] version);
    /// <summary>Pass 2: write the records. Returns the row count.</summary>
    internal abstract long Pass2(List<LoadCol> cols, LoadWriter writer, Stream output);

    protected static SmartWireException RowError(string label, string where, string column, string why) =>
        new($"{label}: {where}, column {column}: {why}");
}

internal static class BulkLoad
{
    private static readonly Regex SqlTypeRe = new(
        @"\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\z", RegexOptions.CultureInvariant);
    private static readonly Regex TagRe = new(@"\AINSERT [0-9]+ ([0-9]+)\z", RegexOptions.CultureInvariant);
    /// <summary>A line of the "Found bad records" list of an .nzlog file:
    /// <c>1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]</c>.</summary>
    private static readonly Regex BadRe = new(@"^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$", RegexOptions.CultureInvariant);

    /// <summary>The bad-rows SQLSTATE: the server refused more rows than max_errors allows.</summary>
    internal const string BadRowsState = "22000";

    /// <summary>The number of characters (Unicode code points) of a text,
    /// as NPS counts them for NVARCHAR(n).</summary>
    internal static long Chars(string s)
    {
        long n = s.Length;
        foreach (char c in s) if (char.IsLowSurrogate(c)) n--;
        return n;
    }

    // ---------------------------------------------------------------- arguments

    internal static void CheckCommon(string table, string? schema, SmartWireLoadCreate create, int maxErrors)
    {
        CheckName("table", table);
        if (schema is not null) CheckName("schema", schema);
        if (!Enum.IsDefined(create))
            throw new ArgumentOutOfRangeException(nameof(create), create, "create must be SmartWireLoadCreate.IfMissing or SmartWireLoadCreate.Never");
        if (maxErrors < 0)
            throw new ArgumentOutOfRangeException(nameof(maxErrors), maxErrors, "maxErrors must be 0 or more");
    }

    private static void CheckName(string what, string? name)
    {
        if (name is null) throw new ArgumentNullException(what, $"{what} must not be null");
        if (name.Length == 0 || name.Contains('\0'))
            throw new ArgumentException($"{what} must be a non-empty name with no NUL character", what);
    }

    /// <summary>The load uses the catalog fold (FoldName) as its ONLY parser
    /// of a name. Contract 7.2 rule 5 and the review of PR #1118: it refuses
    /// four inputs BEFORE the fold and before any statement, as a programming
    /// error: an empty quoted name (""), a plain name with a double quote
    /// inside (a"b), a quoted name that is not complete (a lone quote), and
    /// a plain name with a '.' (sales.orders: the caller must quote it or
    /// pass the schema; else the load would create a table named
    /// SALES.ORDERS). A quoted "a.b" stays allowed.</summary>
    internal static void CheckLoadName(string what, string name)
    {
        CheckName(what, name);
        // NAME TRIM: the same trim as FoldName, so " a.b " is refused as a
        // plain dotted name and ' "x" ' is a quoted name.
        name = CatalogQueries.TrimName(name);
        if (name.Length == 0)
            throw new ArgumentException($"{what} must be a non-empty name, not only blanks", what);
        if (name.StartsWith('"'))
        {
            string? inner = name.Length >= 2 && name.EndsWith('"') ? name[1..^1] : null;
            if (inner is null || inner.Replace("\"\"", "").Contains('"'))
                throw new ArgumentException($"{what} {name}: a quoted name must start and end with a double quote, with \"\" for a double quote inside", what);
            if (inner.Length == 0)
                throw new ArgumentException($"{what} {name}: a quoted name must not be empty", what);
        }
        else if (name.Contains('"'))
            throw new ArgumentException($"{what} {name}: a plain name must not hold a double quote; write the name in double quotes, with \"\" for a double quote inside", what);
        else if (name.Contains('.'))
            throw new ArgumentException($"{what} {name}: a plain name must not hold a '.'; give the schema in the schema argument, or write the name in double quotes", what);
    }

    /// <summary>[(name, TYPE or null)] from the given columns; null when none.</summary>
    internal static List<(string Name, string? Type)>? ParseColumns(IEnumerable<SmartWireLoadColumn>? columns)
    {
        if (columns is null) return null;
        var o = new List<(string, string?)>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var c in columns)
        {
            if (c is null) throw new ArgumentException("columns: an item is null", nameof(columns));
            CheckName("a column name", c.Name);
            string? t = c.Type;
            if (t is not null)
            {
                t = string.Join(' ', t.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
                if (!SqlTypeRe.IsMatch(t))
                    throw new ArgumentException($"columns: '{c.Type}' is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)", nameof(columns));
                t = t.ToUpperInvariant();
            }
            if (!seen.Add(c.Name)) throw new ArgumentException($"columns: '{c.Name}' is given twice", nameof(columns));
            o.Add((c.Name, t));
        }
        if (o.Count == 0) throw new ArgumentException("columns must not be empty", nameof(columns));
        return o;
    }

    internal static string Ident(string name) => "\"" + name.Replace("\"", "\"\"") + "\"";
    private static string Literal(string text) => "'" + text.Replace("'", "''") + "'";

    // ---------------------------------------------------------------- value kinds

    /// <summary>The kind of a .NET value (bulk-load.json value_kinds), or
    /// null for null and DBNull. The only list of types in the load. A value
    /// of another type throws LoadValueException.</summary>
    internal static string? KindOf(object? v) => v switch
    {
        null or DBNull => null,
        System.Data.SqlTypes.SqlDecimal { IsNull: true } => null,
        bool => "boolean",
        sbyte or byte or short or ushort or int or uint or long or ulong or BigInteger or Int128 or UInt128 => "integer",
        decimal or System.Data.SqlTypes.SqlDecimal => "decimal",
        float or double or Half => "float",
        DateTime or DateTimeOffset => "timestamp",
        DateOnly => "date",
        TimeOnly or TimeSpan => "time",
        string or char or Guid => "text",
        byte[] => "bytes",
        _ => throw new LoadValueException(
            $"a {v.GetType().FullName} value cannot load; give a number, bool, string, DateTime, DateOnly, TimeOnly, TimeSpan or byte[]"),
    };

    /// <summary>The value for the statistics of pass 1.</summary>
    internal static object StatValue(object v, string kind) => kind switch
    {
        "integer" => v switch
        {
            BigInteger b => b,
            Int128 i => BigInteger.Parse(i.ToString(CultureInfo.InvariantCulture), CultureInfo.InvariantCulture),
            UInt128 u => BigInteger.Parse(u.ToString(CultureInfo.InvariantCulture), CultureInfo.InvariantCulture),
            ulong u => new BigInteger(u),
            _ => new BigInteger(Convert.ToInt64(v, CultureInfo.InvariantCulture)),
        },
        "decimal" => DecimalText(v),
        "text" => v switch { char c => c.ToString(), Guid g => g.ToString("D", CultureInfo.InvariantCulture), _ => (string)v },
        _ => v,
    };

    private static string DecimalText(object v) => v switch
    {
        decimal m => m.ToString(CultureInfo.InvariantCulture),
        System.Data.SqlTypes.SqlDecimal sd => sd.ToString(),
        _ => throw new LoadValueException("not a decimal"),
    };

    private static void NoSubMicro(long ticks, string what)
    {
        // NPS keeps microseconds; a .NET tick is 100 ns. The load never
        // drops a part of a value in silence.
        if (ticks % 10 != 0)
            throw new LoadValueException($"a {what} with a part smaller than a microsecond: NPS keeps microseconds");
    }

    private static string Clock(long ticksOfDay)
    {
        long micro = ticksOfDay / 10 % 1_000_000;
        long secs = ticksOfDay / TimeSpan.TicksPerSecond;
        string t = $"{secs / 3600:D2}:{secs / 60 % 60:D2}:{secs % 60:D2}";
        return micro == 0 ? t : t + "." + micro.ToString("D6", CultureInfo.InvariantCulture);
    }

    /// <summary>The text form of a .NET value (bulk-load.json value_kinds),
    /// or byte[] for the kind bytes. LoadValueException says why a value
    /// cannot load.</summary>
    internal static object ValueText(object v, string kind, string floatForm)
    {
        switch (kind)
        {
            case "boolean": return (bool)v ? "1" : "0";
            case "integer": return ((BigInteger)StatValue(v, kind)).ToString(CultureInfo.InvariantCulture);
            case "decimal": return DecimalText(v);
            case "float":
            {
                // A float goes as its exact double value, as the bound literal does.
                double d = v switch { float f => f, Half h => (double)h, _ => (double)v };
                if (floatForm == "positional")
                {
                    if (!double.IsFinite(d)) throw new LoadValueException("NaN or infinity cannot load into a NUMERIC column");
                    return Positional(d);
                }
                if (double.IsNaN(d)) return "nan";
                if (double.IsPositiveInfinity(d)) return "inf";
                if (double.IsNegativeInfinity(d)) return "-inf";
                return d.ToString("R", CultureInfo.InvariantCulture);
            }
            case "timestamp":
            {
                DateTime dt;
                if (v is DateTimeOffset dto)
                {
                    // NPS TIMESTAMP has no time zone. An offset of zero is
                    // UTC and has one clock time; another offset is refused,
                    // as the bound literal does.
                    if (dto.Offset != TimeSpan.Zero)
                        throw new LoadValueException("a DateTimeOffset with an offset: NPS TIMESTAMP has no time zone; give a DateTime, or value.UtcDateTime");
                    dt = dto.UtcDateTime;
                }
                else dt = (DateTime)v;
                NoSubMicro(dt.Ticks, "timestamp");
                return dt.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + " " + Clock(dt.TimeOfDay.Ticks);
            }
            case "date": return ((DateOnly)v).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            case "time":
            {
                long ticks = v is TimeOnly to ? to.Ticks : ((TimeSpan)v).Ticks;
                if (ticks < 0 || ticks >= TimeSpan.TicksPerDay)
                    throw new LoadValueException("a TimeSpan outside 00:00:00 to 23:59:59.999999 is not a time of day");
                NoSubMicro(ticks, "time");
                return Clock(ticks);
            }
            case "bytes": return (byte[])v;
            default: return StatValue(v, "text");
        }
    }

    /// <summary>The positional text of a double (no exponent): 1E-07 gives
    /// 0.0000001. The external-table reader refuses an exponent in a NUMERIC
    /// column (float_text_rules).</summary>
    internal static string Positional(double d)
    {
        string r = d.ToString("R", CultureInfo.InvariantCulture);
        int e = r.IndexOfAny(new[] { 'E', 'e' });
        if (e < 0) return r;
        string mant = r[..e];
        int exp = int.Parse(r[(e + 1)..], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
        bool neg = mant.StartsWith('-');
        if (neg) mant = mant[1..];
        int dot = mant.IndexOf('.');
        string digits = mant.Replace(".", "");
        int point = (dot < 0 ? mant.Length : dot) + exp;
        string body = point <= 0 ? "0." + new string('0', -point) + digits
            : point >= digits.Length ? digits + new string('0', point - digits.Length)
            : digits[..point] + "." + digits[point..];
        return (neg ? "-" : "") + body;
    }

    // ---------------------------------------------------------------- planning

    private static string MergeKind(LoadRules doc, int[] version, LoadCol col, string? conflictKind, string label)
    {
        var kinds = col.Kinds.OrderBy(k => k, StringComparer.Ordinal).ToList();
        if (kinds.Count == 0) return CatalogQueries.Str(doc.Doc, "null_kind")!;
        string kind = kinds[0];
        foreach (var other in kinds.Skip(1))
        {
            string? merged = null;
            foreach (var row in doc.Active("kind_merge", version))
            {
                var pair = row.GetProperty("kinds").EnumerateArray().Select(x => x.GetString()).ToHashSet();
                if (pair.SetEquals(new[] { kind, other })) { merged = CatalogQueries.Str(row, "result"); break; }
            }
            if (merged is null)
            {
                if (conflictKind is null)
                    throw new ArgumentException($"{label}: column {col.Name} holds {kind} and {other} values; give its type in columns");
                return conflictKind;
            }
            kind = merged;
        }
        return kind;
    }

    private static string TypeFor(LoadRules doc, int[] version, LoadCol col, string kind, string label)
    {
        var stats = col.Stats();
        foreach (var row in doc.Active("type_rules", version))
        {
            if (CatalogQueries.Str(row, "kind") != kind) continue;
            bool ok = true;
            foreach (var lim in row.GetProperty("limits").EnumerateArray())
            {
                var value = stats.GetValueOrDefault(CatalogQueries.Str(lim, "stat")!);
                if (value is null
                    || (lim.TryGetProperty("min", out var lo) && value < BigInteger.Parse(lo.GetRawText(), CultureInfo.InvariantCulture))
                    || (lim.TryGetProperty("max", out var hi) && value > BigInteger.Parse(hi.GetRawText(), CultureInfo.InvariantCulture)))
                { ok = false; break; }
            }
            if (ok)
                return LoadRules.Fill(CatalogQueries.Str(row, "template")!,
                    k => stats.TryGetValue(k, out var s) && s is { } x ? x.ToString(CultureInfo.InvariantCulture) : null, "type_rules");
        }
        throw new SmartWireException(
            $"{label}: no type rule of bulk-load.json fits the {kind} values of column {col.Name} ("
            + string.Join(", ", stats.OrderBy(kv => kv.Key, StringComparer.Ordinal).Select(kv => $"{kv.Key}={kv.Value?.ToString(CultureInfo.InvariantCulture) ?? "None"}"))
            + "); give its type in columns");
    }

    private static List<LoadCol> Plan(string label, List<string>? names, List<(string Name, string? Type)>? given,
        List<(string Name, string Type)>? existing, string schema, string table)
    {
        var givenTypes = given?.ToDictionary(g => g.Name, g => g.Type, StringComparer.Ordinal) ?? new();
        if (given is not null) names = given.Select(g => g.Name).ToList();
        if (existing is not null)
        {
            var byName = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var (n, t) in existing) byName.TryAdd(n, t);
            names ??= existing.Select(e => e.Name).ToList();
            var cols = new List<LoadCol>();
            foreach (var n in names)
            {
                if (!byName.TryGetValue(n, out var t))
                    throw new ArgumentException($"{label}: {schema}.{table} has no column {n} (a plain name folds to the case of the server; the columns are {string.Join(", ", existing.Select(e => e.Name))})");
                // The type of the table decides, also when columns gives one.
                cols.Add(new LoadCol(n, t));
            }
            return cols;
        }
        if (names is null)
            throw new ArgumentException($"{label}: {schema}.{table} does not exist, and the rows give no column names: pass columns");
        return names.Select(n => new LoadCol(n, givenTypes.GetValueOrDefault(n))).ToList();
    }

    // ---------------------------------------------------------------- the load

    /// <summary>The common load of LoadRows and LoadCsv. rawNames are the
    /// column names of the rows (mapping keys or the CSV header), or null.</summary>
    internal static async ValueTask<SmartWireLoadResult> LoadA(SmartWireConnection conn, LoadSource src,
        string table, string? schema, SmartWireLoadCreate create, int maxErrors,
        List<(string Name, string? Type)>? given, List<string>? rawNames, bool async, CancellationToken ct)
    {
        string label = src.Label;
        if (conn.State != ConnectionState.Open) throw new InvalidOperationException($"{label}: the connection is not open");
        // The four load refusals come first, before any statement.
        CheckLoadName("table", table);
        if (schema is not null) CheckLoadName("schema", schema);
        foreach (var n in (IEnumerable<string>?)given?.Select(g => g.Name) ?? rawNames ?? Enumerable.Empty<string>())
            CheckLoadName("a column name", n);
        var doc = LoadRules.Shipped;
        int[] version = CatalogQueries.ParseVersion(conn.ServerVersion);
        // Owner rule: names follow the SQL identifier rules, through the ONE
        // fold function of the driver (the catalog's). An unknown
        // identifier_case is the catalog's error, before CREATE, INSERT or BEGIN.
        var catalog = conn.Catalog;
        table = await catalog.FoldNameA(table, async, ct).ConfigureAwait(false);
        if (schema is not null) schema = await catalog.FoldNameA(schema, async, ct).ConfigureAwait(false);
        var givenBy = new Dictionary<string, string>(StringComparer.Ordinal);
        async ValueTask<string> Column(string n)
        {
            string r = await catalog.FoldNameA(n, async, ct).ConfigureAwait(false);
            // Two names that are one column must never reach the server: the
            // load never drops one of them and never picks one of them.
            if (givenBy.TryGetValue(r, out var first))
                throw new ArgumentException($"{label}: the column names {first} and {n} are the same name {Ident(r)}");
            givenBy[r] = n;
            return r;
        }
        List<string>? names = null;
        if (given is not null)
        {
            var g2 = new List<(string, string?)>();
            foreach (var (n, t) in given) g2.Add((await Column(n).ConfigureAwait(false), t));
            given = g2;
        }
        else if (rawNames is not null)
        {
            names = new List<string>();
            foreach (var n in rawNames) names.Add(await Column(n).ConfigureAwait(false));
        }

        if (schema is null)
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = doc.Statement("current_schema", version, new Dictionary<string, string>());
            object? v = async ? await cmd.ExecuteScalarAsync(ct).ConfigureAwait(false) : cmd.ExecuteScalar();
            if (v is not string s || s.Length == 0)
                throw new SmartWireException($"{label}: the server gave no current schema ({v ?? "null"})");
            schema = s;
        }
        var rows = await catalog.ColumnsOrNullA(schema, table, async, ct).ConfigureAwait(false);
        List<(string Name, string Type)>? existing = null;
        if (rows is not null)
        {
            string kind = Convert.ToString(rows.Rows[0]["relation_type"], CultureInfo.InvariantCulture) ?? "";
            var targets = doc.Section("target_relation_types").EnumerateArray().Select(e => e.GetString()).ToList();
            if (!targets.Contains(kind))
                throw new ArgumentException($"{label}: {schema}.{table} is a {kind}, not a table");
            existing = rows.Rows.Cast<DataRow>()
                .Select(r => (Convert.ToString(r["attname"], CultureInfo.InvariantCulture)!,
                              Convert.ToString(r["format_type"], CultureInfo.InvariantCulture)!.ToUpperInvariant()))
                .ToList();
        }
        if (existing is null && create == SmartWireLoadCreate.Never)
            throw new SmartWireException($"{label}: the table {schema}.{table} does not exist and create is Never", "42P01");
        var cols = Plan(label, names, given, existing, schema, table);
        foreach (var c in cols) c.Key = givenBy.GetValueOrDefault(c.Name, c.Name);
        string qualified = Ident(schema) + "." + Ident(table);
        string? createSql = null;
        if (existing is null)
        {
            if (cols.Any(c => c.SqlType is null))
            {
                // Every value of the file or of the rows, never a sample.
                long seen = src.Pass1(cols, doc, version);
                foreach (var c in cols)
                    if (c.SqlType is null && seen == 0)
                        // Review of PR #1110 (N5): with no row no rule can
                        // choose the type; never a silent NVARCHAR(1).
                        throw new ArgumentException($"{label}: the load has no row, so column {c.Name} has no value to take its type from; give its type in columns, for example (\"{c.Key}\", \"INTEGER\")");
                foreach (var c in cols)
                    if (c.SqlType is null)
                        c.SqlType = TypeFor(doc, version, c, MergeKind(doc, version, c, src.ConflictKind, label), label);
            }
            createSql = doc.Statement("create_table", version, new Dictionary<string, string>
            {
                ["table"] = qualified,
                ["columns"] = string.Join(", ", cols.Select(c => Ident(c.Name) + " " + c.SqlType)),
            });
        }
        foreach (var c in cols) c.BindRules(doc, version);
        var writer = new LoadWriter(doc.Section("escape_rules"));

        string work = MakeWorkDir(conn.Wire.LocalDataDir, label);
        try
        {
            // Windows: the platform path join, never a hand-made separator.
            string data = Path.Combine(work, "rows.txt");
            long sent;
            using (var output = CreateDataFile(data, label))
                sent = src.Pass2(cols, writer, output);
            return await ExecuteA(conn, doc, version, label, qualified, cols, createSql, data, work, sent, maxErrors, src.LineOf, async, ct).ConfigureAwait(false);
        }
        finally
        {
            try { Directory.Delete(work, true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Warn($"{label}: cannot remove the temporary directory \"{work}\": {e.Message}");
            }
        }
    }

    internal static void Warn(string text)
    {
        string w = "smartwire: WARNING - " + text;
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
    }

    /// <summary>Windows: a path with the \\?\ prefix (from a link target or
    /// a long-path API) is not a path that the server can read in SQL text.
    /// The work directory that goes into SQL never has it.</summary>
    internal static string NoVerbatimPrefix(string path) => Protocol.WireProtocol.NoVerbatim(path);

    /// <summary>A new private directory: mode 0700 on Unix (the ACL of the
    /// user's temporary directory on Windows), inside LocalDataDir when it is
    /// set, so that the containment checks of the driver pass unchanged.</summary>
    internal static string MakeWorkDir(string? localDataDir, string label)
    {
        try
        {
            if (localDataDir is null)
                return NoVerbatimPrefix(Path.GetFullPath(Directory.CreateTempSubdirectory("smartwire-load-").FullName));
            string root = Protocol.WireProtocol.NormalFullPath(localDataDir);
            try { root = new DirectoryInfo(root).ResolveLinkTarget(true)?.FullName ?? root; }
            catch (IOException) { /* not a link */ }
            root = NoVerbatimPrefix(Path.TrimEndingDirectorySeparator(root));
            for (int attempt = 0; attempt < 8; attempt++)
            {
                // 128 random bits: no other process can guess the name first.
                string dir = Path.Combine(root, "smartwire-load-" + Convert.ToHexString(System.Security.Cryptography.RandomNumberGenerator.GetBytes(16)).ToLowerInvariant());
                if (Directory.Exists(dir) || File.Exists(dir)) continue;
                if (OperatingSystem.IsWindows()) Directory.CreateDirectory(dir);
                else Directory.CreateDirectory(dir, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
                var info = new DirectoryInfo(dir);
                if (info.LinkTarget is not null || info.EnumerateFileSystemInfos().Any())
                    throw new IOException($"the new directory \"{dir}\" is a link or is not empty");
                return dir;
            }
            throw new IOException("no free directory name after 8 tries");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new SmartWireException($"{label}: cannot create the temporary directory: {e.Message}", e);
        }
    }

    /// <summary>The data file: a new file (never an existing one or a link),
    /// mode 0600 on Unix.</summary>
    private static FileStream CreateDataFile(string path, string label)
    {
        var o = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None, BufferSize = 1 << 16 };
        if (!OperatingSystem.IsWindows()) o.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        try { return new FileStream(path, o); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new SmartWireException($"{label}: cannot create the data file: {e.Message}", e);
        }
    }

    /// <summary>The bad rows that the server logged in the .nzlog file of the
    /// load ("Found bad records"); Row is the 1-based record of the file.</summary>
    /// <summary>Test seam: runs before the read of each server log file.</summary>
    internal static Action<string>? BeforeReadLogHook;

    private static List<SmartWireBadRow> ReadBadRows(string work, List<LoadCol> cols, CsvLineMap? lineOf)
    {
        var bad = new List<SmartWireBadRow>();
        string[] files;
        try { files = Directory.GetFiles(work).OrderBy(f => f, StringComparer.Ordinal).ToArray(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Warn($"cannot list the load work directory \"{work}\": {e.Message}");
            return bad;
        }
        foreach (var f in files)
        {
            string name = Path.GetFileName(f);
            if (!name.EndsWith(".nzlog", StringComparison.Ordinal) && !name.Contains(".nzlog.", StringComparison.Ordinal)) continue;
            // Review of PR #1122 (N3): a log that cannot be read (deleted,
            // locked by an antivirus scan on Windows) is a WARNING. It must
            // never replace the error or the result of the load.
            var found = new List<SmartWireBadRow>();
            try
            {
                BeforeReadLogHook?.Invoke(f);
                foreach (var line in File.ReadLines(f, new UTF8Encoding(false, false)))
                {
                    var m = BadRe.Match(line);
                    if (!m.Success) continue;
                    long row = long.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
                    int colNo = int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture);
                    string column = colNo > 0 && colNo <= cols.Count ? cols[colNo - 1].Name : colNo.ToString(CultureInfo.InvariantCulture);
                    long? at = lineOf?.LineOf(row);
                    found.Add(new SmartWireBadRow(row, at, column, m.Groups[3].Value.Trim(), m.Groups[4].Value.Trim()));
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                Warn($"cannot read the server load log \"{f}\": {e.GetType().Name}: {e.Message}; the bad rows in it are not named");
                continue;
            }
            bad.AddRange(found);
        }
        return bad;
    }

    /// <summary>The bad rows for a WARNING or an exception message: row,
    /// line, column, type and the error class, never the field content
    /// (LOG and EXCEPTION PRIVACY, review of jdbc #1117). The full server
    /// reason stays in BadRows.</summary>
    private static string DescribeBadPrivate(IReadOnlyList<SmartWireBadRow> bad)
    {
        string shown = string.Join("; ", bad.Take(10).Select(b =>
            $"row {b.Row}{(b.Line is { } l ? $" line {l}" : "")} (column {b.Column}, {b.Type}){(ErrorClass(b.Reason) is { Length: > 0 } k ? ": " + k : "")}"));
        return bad.Count > 10 ? $"{shown}; and {bad.Count - 10} more" : shown;
    }

    /// <summary>The error class of an NPS bad-row reason: the text before the
    /// quoted field content ('month greater than 12, "2024-13-45"' gives
    /// 'month greater than 12').</summary>
    internal static string ErrorClass(string reason)
    {
        int q = reason.IndexOfAny(new[] { '"', '\'', '[' });
        return (q < 0 ? reason : reason[..q]).TrimEnd(' ', ',', ':');
    }

    private static string DescribeBad(IReadOnlyList<SmartWireBadRow> bad)
    {
        string shown = string.Join("; ", bad.Take(10).Select(b =>
            $"row {b.Row}{(b.Line is { } l ? $" line {l}" : "")} (column {b.Column}, {b.Type}): {b.Reason}"));
        return bad.Count > 10 ? $"{shown}; and {bad.Count - 10} more" : shown;
    }

    /// <summary>Where the rows of a failed load are. With a transaction of
    /// the caller the INSERT ran in it (review of PR #1110, N4): the text
    /// says so and names Rollback(), never "nothing is loaded".</summary>
    private static string Kept(bool ownTx) => ownTx
        ? "; the load is rolled back"
        : "; the INSERT ran in your open transaction: call Rollback()";

    private static async ValueTask<int> RunA(SmartWireConnection conn, SmartWireTransaction? tx, string sql, bool async, CancellationToken ct, Action<SmartWireCommand>? after = null)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = sql;
        if (tx is not null) cmd.Transaction = tx;
        try { return async ? await cmd.ExecuteNonQueryAsync(ct).ConfigureAwait(false) : cmd.ExecuteNonQuery(); }
        finally { after?.Invoke(cmd); }
    }

    private static async ValueTask<SmartWireLoadResult> ExecuteA(SmartWireConnection conn, LoadRules doc, int[] version, string label,
        string qualified, List<LoadCol> cols, string? createSql, string data, string work, long sent, int maxErrors,
        CsvLineMap? lineOf, bool async, CancellationToken ct)
    {
        var options = new List<string>();
        var seenOptions = new HashSet<string>(StringComparer.Ordinal);
        foreach (var r in doc.Active("using_options", version))
        {
            string opt = CatalogQueries.Str(r, "option")!;
            if (!seenOptions.Add(opt)) continue;
            string value = LoadRules.Fill(CatalogQueries.Str(r, "value")!, k => k switch
            {
                // NPS fails the statement when the bad rows REACH MAXERRORS,
                // and MAXERRORS 0 means no limit: send max_errors + 1.
                "maxerrors" => ((long)maxErrors + 1).ToString(CultureInfo.InvariantCulture),
                "logdir" => Literal(work),
                _ => null,
            }, "using_options");
            options.Add(opt + " " + value);
        }
        string insertSql = doc.Statement("insert", version, new Dictionary<string, string>
        {
            ["table"] = qualified,
            ["target_columns"] = string.Join(", ", cols.Select(c => Ident(c.Name))),
            ["file"] = Literal(data),
            ["external_columns"] = string.Join(", ", cols.Select(c => Ident(c.Name) + " " + c.SqlType)),
            ["options"] = string.Join(" ", options),
        });
        // With no open transaction the helper owns one for CREATE TABLE and
        // the INSERT, so that a failure leaves neither a table nor rows. In
        // the caller's transaction it never commits.
        bool ownTx = !conn.InTransaction;
        SmartWireTransaction? tx = null;
        bool created = false, commitTried = false, insertRan = false;
        IReadOnlyList<SmartWireBadRow> bad = Array.Empty<SmartWireBadRow>();
        long inserted;
        try
        {
            if (ownTx)
                tx = async ? await conn.BeginTransactionAsync(ct).ConfigureAwait(false) : (SmartWireTransaction)conn.BeginTransaction();
            if (createSql is not null)
            {
                await RunA(conn, tx, createSql, async, ct).ConfigureAwait(false);
                created = true;
            }
            if (sent == 0) inserted = 0;
            else
            {
                string? tag = null;
                bool served;
                var wire = conn.Wire;
                // The INSERT holds names and the file path, never a row value.
                // The debug line lets an operator check the path the server gets.
                SessionSettings.Debug?.Invoke($"smartwire: {label}: {insertSql}");
                wire.LoadExpect(data);
                insertRan = true;
                try
                {
                    await RunA(conn, tx, insertSql, async, ct, cmd => tag = cmd.StatusMessage).ConfigureAwait(false);
                }
                catch (SmartWireException e)
                {
                    var logged = ReadBadRows(work, cols, lineOf);
                    // Review of PR #1118: the bad-rows error only when the
                    // server logged more bad rows than max_errors allows. Any
                    // other server error (a cancel, a lost link) keeps its
                    // own SQLSTATE, with the bad rows attached.
                    if (logged.Count > maxErrors)
                        throw new SmartWireException(
                            $"{label}: the server refused {logged.Count} of {sent} rows, and max_errors is {maxErrors}, so nothing is loaded: {DescribeBadPrivate(logged)}{Kept(ownTx)}",
                            BadRowsState, e) { BadRows = logged, RowsSent = sent };
                    // README: every load error carries RowsSent and the logged
                    // bad rows (none here is an empty list), with the SQLSTATE
                    // and the message of the server error.
                    throw new SmartWireException(
                        logged.Count > 0 ? $"{e.Message} (the server also logged bad rows: {DescribeBadPrivate(logged)})" : e.Message,
                        e.SqlState, e) { BadRows = logged, RowsSent = sent, DecodeOnly = e.DecodeOnly };
                }
                catch (OperationCanceledException e) when (e is not SmartWireLoadCanceledException)
                {
                    // Review of PR #1122 (S1): a token cancel of an Async load
                    // reaches here as an OperationCanceledException (the Task
                    // is Canceled, as ADO.NET callers expect). It must carry
                    // the bad rows that the server logged before the cancel,
                    // and RowsSent, as the SmartWireException path does.
                    var logged = ReadBadRows(work, cols, lineOf);
                    throw new SmartWireLoadCanceledException(
                        logged.Count > 0 ? $"{e.Message} (the server also logged bad rows: {DescribeBadPrivate(logged)})" : e.Message,
                        e, e.CancellationToken) { BadRows = logged, RowsSent = sent };
                }
                finally { served = wire.LoadExpectEnd(); }
                if (!served)
                    // A count from a file that the driver did not send is no proof of a load.
                    throw new SmartWireException($"{label}: the server did not read the client file of the load{Kept(ownTx)}");
                var m = TagRe.Match(tag ?? "");
                if (!m.Success)
                    throw new SmartWireException($"{label}: the INSERT gave the command tag '{tag}', not 'INSERT 0 <rows>'{Kept(ownTx)}");
                if (!long.TryParse(m.Groups[1].Value, NumberStyles.None, CultureInfo.InvariantCulture, out inserted) || inserted > sent)
                    throw new SmartWireException($"{label}: the server inserted {m.Groups[1].Value} rows, but {sent} were sent{Kept(ownTx)}");
                bad = ReadBadRows(work, cols, lineOf);
                if (sent - inserted > maxErrors)
                    // MAXERRORS should have failed the statement; a load never
                    // drops a row in silence.
                    throw new SmartWireException(
                        $"{label}: the server inserted {inserted} of {sent} rows, and max_errors is {maxErrors}: {(bad.Count > 0 ? DescribeBadPrivate(bad) : "no bad row is logged")}{Kept(ownTx)}",
                        BadRowsState) { BadRows = bad, RowsSent = sent };
            }
            if (tx is not null)
            {
                commitTried = true;
                if (async) await tx.CommitAsync(ct).ConfigureAwait(false); else tx.Commit();
            }
        }
        catch (Exception)
        {
            if (tx is not null && !commitTried)
            {
                // A failed ROLLBACK is a WARNING; the error of the load goes to the caller.
                try { if (async) await tx.RollbackAsync(CancellationToken.None).ConfigureAwait(false); else tx.Rollback(); }
                catch (Exception r) { Warn($"{label}: the ROLLBACK after the failed load failed: {r.Message}"); }
            }
            else if (created && !ownTx)
                await DropCreatedA(conn, doc.Statement("drop_table", version, new Dictionary<string, string> { ["table"] = qualified }), qualified, label, async).ConfigureAwait(false);
            // FAILED LOAD IN CALLER TX (contract 7.5 rule 18): the server's
            // INSERT may have run in the caller's transaction. The driver
            // failed the load, so the caller must not commit those rows:
            // only Rollback() may run, and Commit() throws.
            if (!ownTx && insertRan) conn.MarkTxFailedByLoad();
            throw;
        }
        finally { tx?.Dispose(); }
        var result = new SmartWireLoadResult(qualified, sent, inserted, created, bad);
        SessionSettings.Debug?.Invoke($"smartwire: {label}: {qualified}: {sent} rows sent, {inserted} inserted, {result.Rejected} rejected");
        if (result.Rejected > 0)
        {
            // LOG PRIVACY (review of jdbc #1117): the server reason can quote
            // the field, so the WARNING names only the row, the column and
            // the type. The full reason goes to DebugLog and to BadRows.
            Warn($"{label}: {qualified}: {result.Rejected} rows rejected (max_errors {maxErrors}): {(bad.Count > 0 ? DescribeBadPrivate(bad) : "no bad row is logged")}");
            if (bad.Count > 0) SessionSettings.Debug?.Invoke($"smartwire: {label}: {qualified}: bad rows: {DescribeBad(bad)}");
        }
        return result;
    }

    /// <summary>A table that the helper created in the caller's transaction
    /// must not stay after a failed load.</summary>
    private static async ValueTask DropCreatedA(SmartWireConnection conn, string sql, string qualified, string label, bool async)
    {
        if (conn.State != ConnectionState.Open) return;   // the server rolls back a closed session
        if (conn.TxFailed)
        {
            Warn($"{label}: the load failed and the transaction is aborted; Rollback() removes the table {qualified} that the load created (it cannot commit)");
            return;
        }
        if (!conn.InTransaction) return;
        try { await RunA(conn, null, sql, async, CancellationToken.None).ConfigureAwait(false); }
        catch (Exception e) when (e is SmartWireException or InvalidOperationException)
        {
            Warn($"{label}: DROP TABLE {qualified} after the failed load failed: {e.Message}; Rollback() removes it");
        }
    }
}

/// <summary>LoadRows: sequence rows (object?[]) or mapping rows.</summary>
internal sealed class RowsSource : LoadSource
{
    private readonly IReadOnlyList<object?[]>? _seq;
    private readonly IReadOnlyList<IReadOnlyDictionary<string, object?>>? _maps;
    internal RowsSource(IReadOnlyList<object?[]>? seq, IReadOnlyList<IReadOnlyDictionary<string, object?>>? maps) { _seq = seq; _maps = maps; }
    internal override string Label => "LoadRows";
    internal override string? ConflictKind => null;
    private int Count => _seq?.Count ?? _maps!.Count;

    private object?[] ValuesOf(int k, List<LoadCol> cols)
    {
        if (_maps is not null)
        {
            var row = _maps[k - 1] ?? throw new ArgumentException($"LoadRows: row {k} is null");
            if (row.Count != cols.Count || cols.Any(c => !row.ContainsKey(c.Key)))
                // An extra key would be a value that the load drops.
                throw new ArgumentException($"LoadRows: row {k} has the keys {string.Join(", ", row.Keys.OrderBy(x => x, StringComparer.Ordinal))}, and the loaded columns are {string.Join(", ", cols.Select(c => c.Key))}");
            return cols.Select(c => row[c.Key]).ToArray();
        }
        var r = _seq![k - 1] ?? throw new ArgumentException($"LoadRows: row {k} is null");
        if (r.Length != cols.Count)
            throw new ArgumentException($"LoadRows: row {k} has {r.Length} values, and {cols.Count} columns are loaded");
        return r;
    }

    private string? KindOf(int k, LoadCol col, object? v)
    {
        try { return BulkLoad.KindOf(v); }
        catch (LoadValueException e) { throw RowError(Label, $"row {k}", col.Name, e.Message); }
    }

    internal override long Pass1(List<LoadCol> cols, LoadRules doc, int[] version)
    {
        for (int k = 1; k <= Count; k++)
        {
            var vals = ValuesOf(k, cols);
            for (int i = 0; i < cols.Count; i++)
                if (KindOf(k, cols[i], vals[i]) is { } kind)
                    cols[i].Observe(kind, BulkLoad.StatValue(vals[i]!, kind));
        }
        return Count;
    }

    internal override long Pass2(List<LoadCol> cols, LoadWriter writer, Stream output)
    {
        for (int k = 1; k <= Count; k++)
        {
            var vals = ValuesOf(k, cols);
            for (int i = 0; i < cols.Count; i++)
            {
                string? kind = KindOf(k, cols[i], vals[i]);
                byte[] field;
                try { field = writer.Field(cols[i], kind is null ? null : BulkLoad.ValueText(vals[i]!, kind, cols[i].FloatForm)); }
                catch (LoadValueException e) { throw RowError(Label, $"row {k}", cols[i].Name, e.Message); }
                if (i > 0) output.Write(writer.Delim);
                output.Write(field);
            }
            output.Write(writer.End);
        }
        return Count;
    }
}

/// <summary>SPARSE CSV LINE MAP (review of jdbc #1117): the file line of
/// each sent record, for the bad rows. One entry per record would cost 8
/// bytes a row (1.6 GB for 200 million rows). The map keeps only the
/// records where the step from record to line changes (after a skipped
/// empty line or a quoted line break); every other record is its last
/// entry plus the record distance.</summary>
internal sealed class CsvLineMap
{
    private readonly List<(long Record, long Line)> _breaks = new();
    internal long Count { get; private set; }
    /// <summary>The number of kept entries (for the tests).</summary>
    internal int Entries => _breaks.Count;

    internal void Clear() { _breaks.Clear(); Count = 0; }

    /// <summary>Record Count + 1 starts on <paramref name="line"/>.</summary>
    internal void Add(long line)
    {
        Count++;
        if (_breaks.Count > 0 && _breaks[^1].Line + (Count - _breaks[^1].Record) == line) return;
        _breaks.Add((Count, line));
    }

    /// <summary>The line of the 1-based record, or null when it is unknown.</summary>
    internal long? LineOf(long record)
    {
        if (record < 1 || record > Count || _breaks.Count == 0) return null;
        int lo = 0, hi = _breaks.Count - 1;
        while (lo < hi)
        {
            int mid = (lo + hi + 1) / 2;
            if (_breaks[mid].Record <= record) lo = mid; else hi = mid - 1;
        }
        return _breaks[lo].Line + (record - _breaks[lo].Record);
    }
}

/// <summary>LoadCsv: the records of a CSV file (csv_rules of bulk-load.json).</summary>
internal sealed class CsvSource : LoadSource
{
    private readonly string _path;
    private readonly char _delim;
    private readonly char? _quote;
    private readonly bool _header;
    private readonly JsonElement _rules;
    private readonly CsvLineMap _lineOf = new();
    internal CsvSource(string path, bool header, char delimiter, char? quote, JsonElement rules)
    { _path = path; _header = header; _delim = delimiter; _quote = quote; _rules = rules; }
    internal override string Label => "LoadCsv";
    internal override string? ConflictKind => CatalogQueries.Str(_rules, "conflict_kind");
    internal override CsvLineMap? LineOf => _lineOf;

    /// <summary>(line, fields) of each record. A field is null for an
    /// unquoted empty field and "" for a quoted empty field.</summary>
    internal IEnumerable<(long Line, List<string?> Fields)> Records()
    {
        StreamReader reader;
        try
        {
            if ((CatalogQueries.Str(_rules, "encoding") ?? "utf-8") != "utf-8")
                throw new SmartWireException("bulk-load.json csv_rules: only the encoding utf-8 is known");
            reader = new StreamReader(_path, new UTF8Encoding(false, true), detectEncodingFromByteOrderMarks: false);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new SmartWireException($"LoadCsv: cannot open \"{_path}\": {e.Message}", e);
        }
        bool stripBom = _rules.TryGetProperty("strip_bom", out var sb) && sb.ValueKind == JsonValueKind.True;
        bool skipEmpty = _rules.TryGetProperty("skip_empty_lines", out var se) && se.ValueKind == JsonValueKind.True;
        using (reader)
        {
            const int Start = 0, Unquoted = 1, Quoted = 2, AfterQuote = 3;
            int state = Start;
            long line = 1, recLine = 1;
            var fields = new List<string?>();
            var buf = new StringBuilder();
            bool wasQuoted = false, first = true;
            while (true)
            {
                int ci;
                try { ci = reader.Read(); }
                catch (DecoderFallbackException e)
                {
                    throw new SmartWireException($"LoadCsv: line {line} of \"{_path}\" is not utf-8: {e.Message}", e);
                }
                if (ci < 0) break;
                char c = (char)ci;
                if (first)
                {
                    first = false;
                    if (stripBom && c == '\uFEFF') continue;
                }
                bool recordEnd = c is '\r' or '\n';
                if (recordEnd && c == '\r' && reader.Peek() == '\n')
                {
                    reader.Read();
                    if (state == Quoted) buf.Append('\r');
                    c = '\n';
                }
                if (state == Quoted)
                {
                    if (c == _quote) state = AfterQuote;
                    else { buf.Append(c); if (recordEnd) line++; }
                    continue;
                }
                if (state == AfterQuote && c == _quote) { buf.Append(c); state = Quoted; continue; }
                if (c == _delim || recordEnd)
                {
                    if (recordEnd && skipEmpty && state == Start && fields.Count == 0 && buf.Length == 0 && !wasQuoted)
                    {
                        line++; recLine = line;
                        continue;
                    }
                    fields.Add(buf.Length > 0 || wasQuoted ? buf.ToString() : null);
                    buf.Clear(); wasQuoted = false; state = Start;
                    if (recordEnd)
                    {
                        yield return (recLine, fields);
                        fields = new List<string?>();
                        line++; recLine = line;
                    }
                    continue;
                }
                if (state == AfterQuote)
                    throw new ArgumentException($"LoadCsv: line {line}: the character U+{(int)c:X4} follows a closing quote");
                if (state == Start && c == _quote) { state = Quoted; wasQuoted = true; continue; }
                state = Unquoted;
                buf.Append(c);
            }
            if (state == Quoted)
                throw new ArgumentException($"LoadCsv: the quoted field that starts on line {recLine} has no closing quote");
            if (buf.Length > 0 || fields.Count > 0 || wasQuoted)
            {
                fields.Add(buf.Length > 0 || wasQuoted ? buf.ToString() : null);
                yield return (recLine, fields);
            }
        }
    }

    /// <summary>The header names, or null without a header.</summary>
    internal List<string>? HeaderNames(bool wanted)
    {
        if (!_header) return null;
        using var it = Records().GetEnumerator();
        if (!it.MoveNext()) throw new ArgumentException($"LoadCsv: \"{_path}\" has no header line");
        if (!wanted) return null;
        var (line, f) = it.Current;
        if (f.Any(n => string.IsNullOrEmpty(n)))
            throw new ArgumentException($"LoadCsv: the header on line {line} has an empty name");
        return f.Select(n => n!).ToList();
    }

    private IEnumerable<(long Line, List<string?> Fields)> DataRecords() => _header ? Records().Skip(1) : Records();

    private static List<string?> Checked(long line, List<string?> fields, List<LoadCol> cols) =>
        fields.Count == cols.Count ? fields
            : throw new ArgumentException($"LoadCsv: line {line} has {fields.Count} fields, and {cols.Count} columns are loaded");

    internal override long Pass1(List<LoadCol> cols, LoadRules doc, int[] version)
    {
        var reader = new LoadTextRules(doc, version);
        long n = 0;
        foreach (var (line, fields) in DataRecords())
        {
            n++;
            var f = Checked(line, fields, cols);
            for (int i = 0; i < cols.Count; i++)
            {
                if (f[i] is not { } text) continue;
                string kind = reader.Kind(text);
                object value = kind == "integer" ? BigInteger.Parse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture) : text;
                cols[i].Observe(kind, value, csvText: text);
            }
        }
        return n;
    }

    internal override long Pass2(List<LoadCol> cols, LoadWriter writer, Stream output)
    {
        _lineOf.Clear();
        long n = 0;
        foreach (var (line, fields) in DataRecords())
        {
            var f = Checked(line, fields, cols);
            for (int i = 0; i < cols.Count; i++)
            {
                byte[] field;
                try { field = writer.Field(cols[i], f[i]); }
                catch (LoadValueException e) { throw RowError(Label, $"row {n + 1} (line {line})", cols[i].Name, e.Message); }
                if (i > 0) output.Write(writer.Delim);
                output.Write(field);
            }
            output.Write(writer.End);
            _lineOf.Add(line);
            n++;
        }
        return n;
    }
}
