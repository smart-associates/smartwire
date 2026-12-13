using System.Globalization;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace SmartAssociates.SmartWire;

// #1015: the reader of catalog-queries.json (an embedded, byte-equal copy
// of smartwire-drivers/catalog-queries.json, #943). Every catalog query and
// every DDL rule is a row of that file. This code holds no catalog SQL: a
// query or DDL change is a change of the file. The reference reader is
// packaging/catalog_queries.py; this is the same reader in C#. A failed
// catalog read is always an error, never an empty list.

/// <summary>One built catalog statement: the SQL text with every value as
/// a safe literal, and the query row that it came from.</summary>
internal sealed record CatalogStatement(string Sql, JsonElement Row);

internal sealed class CatalogQueries
{
    private const string ResourceName = "SmartAssociates.SmartWire.catalog-queries.json";
    private static readonly Lazy<CatalogQueries> s_shipped = new(() => Parse(Encoding.UTF8.GetString(ShippedBytes())));

    /// <summary>The embedded file, parsed once per process.</summary>
    internal static CatalogQueries Shipped => s_shipped.Value;

    internal static byte[] ShippedBytes()
    {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName)
            ?? throw new SmartWireException("the embedded catalog-queries.json is missing from the driver");
        using var ms = new MemoryStream();
        s.CopyTo(ms);
        return ms.ToArray();
    }

    private readonly JsonElement _doc;
    private CatalogQueries(JsonElement doc) => _doc = doc;

    internal static CatalogQueries Parse(string json)
    {
        try
        {
            using var d = JsonDocument.Parse(json);
            var root = d.RootElement.Clone();
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("queries", out var q) || q.ValueKind != JsonValueKind.Array
                || !root.TryGetProperty("ddl", out var ddl) || !ddl.TryGetProperty("objects", out var o) || o.ValueKind != JsonValueKind.Array)
                throw new SmartWireException("catalog-queries.json: 'queries' and 'ddl.objects' must be lists");
            return new CatalogQueries(root);
        }
        catch (JsonException e)
        {
            throw new SmartWireException("catalog-queries.json is not valid JSON: " + e.Message, e);
        }
    }

    // ---- versions and row choice -------------------------------------------

    /// <summary>'Release 7.2.1.11-P2 [Build 7]' or '11.2.1.10' gives 11, 2, 1, 10.</summary>
    internal static int[] ParseVersion(string text)
    {
        int at = text.IndexOf("Release", StringComparison.Ordinal);
        var m = Regex.Match(at >= 0 ? text[(at + 7)..] : text, @"\d+(?:\.\d+)*");
        if (!m.Success) throw new SmartWireException($"no NPS version in '{text}'");
        try { return m.Value.Split('.').Select(x => int.Parse(x, CultureInfo.InvariantCulture)).ToArray(); }
        catch (OverflowException e) { throw new SmartWireException($"no NPS version in '{text}'", e); }
    }

    /// <summary>A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.</summary>
    private static int ComparePrefix(int[] version, int[] bound)
    {
        for (int i = 0; i < bound.Length; i++)
        {
            int v = i < version.Length ? version[i] : -1; // a shorter version sorts first, as a Python tuple
            if (v != bound[i]) return v < bound[i] ? -1 : 1;
        }
        return 0;
    }

    private static bool InRange(JsonElement row, int[] version)
    {
        if (Str(row, "min_nps") is { } lo && ComparePrefix(version, ParseVersion(lo)) < 0) return false;
        if (Str(row, "max_nps") is { } hi && ComparePrefix(version, ParseVersion(hi)) > 0) return false;
        return true;
    }

    private static JsonElement Pick(IEnumerable<JsonElement> rows, int[] version, string what)
    {
        foreach (var row in rows.OrderBy(r => r.GetProperty("rule_order").GetDouble()))
            if (row.GetProperty("is_active").ValueKind == JsonValueKind.True && InRange(row, version))
                return row;
        throw new SmartWireException($"no active row for {what} on NPS {string.Join(".", version)}");
    }

    /// <summary>The first active query row for the key whose version range holds the version.</summary>
    internal JsonElement Query(string key, int[] version) =>
        Pick(_doc.GetProperty("queries").EnumerateArray().Where(r => Str(r, "key") == key), version, $"query '{key}'");

    internal JsonElement DdlObject(string name, int[] version) =>
        Pick(_doc.GetProperty("ddl").GetProperty("objects").EnumerateArray().Where(o => Str(o, "object") == name),
            version, $"DDL object '{name}'");

    /// <summary>The keys of the active query rows (for the list of what a caller can ask).</summary>
    internal IReadOnlyList<string> QueryKeys() =>
        _doc.GetProperty("queries").EnumerateArray().Select(r => Str(r, "key")!).Distinct().ToList();

    internal IReadOnlyList<string> DdlObjects() =>
        _doc.GetProperty("ddl").GetProperty("objects").EnumerateArray().Select(r => Str(r, "object")!).Distinct().ToList();

    /// <summary>The active rows of ddl.export.order whose version range holds the version, in rule_order.</summary>
    internal List<JsonElement> ExportOrder(int[] version)
    {
        if (!_doc.GetProperty("ddl").TryGetProperty("export", out var ex) || ex.ValueKind != JsonValueKind.Object
            || !ex.TryGetProperty("order", out var order) || order.ValueKind != JsonValueKind.Array)
            throw new SmartWireException("the catalog file has no ddl.export order");
        return order.EnumerateArray().OrderBy(r => r.GetProperty("rule_order").GetDouble())
            .Where(r => r.GetProperty("is_active").ValueKind == JsonValueKind.True && InRange(r, version)).ToList();
    }

    /// <summary>The schema_check of ddl.export.</summary>
    internal JsonElement ExportSchemaCheck()
    {
        if (_doc.GetProperty("ddl").TryGetProperty("export", out var ex) && ex.ValueKind == JsonValueKind.Object
            && ex.TryGetProperty("schema_check", out var c) && c.ValueKind == JsonValueKind.Object)
            return c;
        throw new SmartWireException("the catalog file has no ddl.export schema_check");
    }

    internal static string? Str(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static bool Flag(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;

    /// <summary>The parameter names of a query row or a DDL object row, in order.</summary>
    internal static IReadOnlyList<(string Name, string Kind, bool Required)> Params(JsonElement row) =>
        row.GetProperty("params").EnumerateArray()
            .Select(p => (Str(p, "name")!, Str(p, "kind")!, Flag(p, "required"))).ToList();

    // ---- SQL building ----------------------------------------------------------

    /// <summary>A quoted identifier. The name is as NPS stores it; the
    /// reader never folds its case. A NUL byte cannot be in a name.</summary>
    internal static string QuoteIdent(object? name)
    {
        string s = Text(name);
        if (s.Contains('\0')) throw new SmartWireException("an identifier must not hold a NUL character");
        return "\"" + s.Replace("\"", "\"\"") + "\"";
    }

    private static string Text(object? v) => v switch
    {
        null or DBNull => "",
        bool b => b ? "true" : "false",
        IFormattable f => f.ToString(null, CultureInfo.InvariantCulture),
        _ => v.ToString() ?? "",
    };

    // {FROM}, {FROM:_v_view} and {IDENT:name}, found in ONE pass: a value put
    // in by one placeholder is never scanned again, so a database named
    // "{IDENT:schema}" stays inside its quotes.
    private static readonly Regex SqlPlaceholder = new(@"\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}", RegexOptions.CultureInvariant);
    private static readonly Regex ParamName = new(@"\G[A-Za-z_][A-Za-z0-9_]*", RegexOptions.CultureInvariant);

    /// <summary>Each :name outside literals, quoted names and :: casts.</summary>
    private static IEnumerable<(int Start, int End, string Name)> NamedParams(string sql)
    {
        int i = 0, n = sql.Length;
        while (i < n)
        {
            char ch = sql[i];
            if (ch is '\'' or '"')
            {
                int j = i + 1;
                while (j < n)
                {
                    if (sql[j] == ch)
                    {
                        if (j + 1 < n && sql[j + 1] == ch) { j += 2; continue; } // '' or "" inside the text
                        break;
                    }
                    j++;
                }
                i = j + 1;
                continue;
            }
            if (ch == ':')
            {
                if (i + 1 < n && sql[i + 1] == ':') { i += 2; continue; } // a cast such as '0'::NUMERIC
                var m = ParamName.Match(sql, i + 1);
                if (m.Success)
                {
                    yield return (i, i + 1 + m.Length, m.Value);
                    i += 1 + m.Length;
                    continue;
                }
            }
            i++;
        }
    }

    /// <summary>Build the SQL of a query row: {FROM} and {IDENT:x} filled,
    /// and each :name replaced by the SQL literal of its value
    /// (<paramref name="literal"/> is the driver's literal function, which
    /// doubles quotes and refuses a NUL). A missing required parameter is an
    /// error, never a NULL.</summary>
    internal static CatalogStatement Build(JsonElement row, IReadOnlyDictionary<string, object?>? given, Func<object?, string> literal)
    {
        string key = Str(row, "key") ?? "?";
        var defs = row.GetProperty("params").EnumerateArray().ToDictionary(p => Str(p, "name")!, p => p);
        var unknown = (given?.Keys ?? Enumerable.Empty<string>()).Where(k => !defs.ContainsKey(k)).OrderBy(k => k, StringComparer.Ordinal).ToList();
        if (unknown.Count > 0)
            throw new SmartWireException($"query '{key}' has no parameter {string.Join(", ", unknown)}");
        var values = new Dictionary<string, object?>();
        foreach (var (name, p) in defs)
        {
            // Null means "not given": a NULL bind would give "schema LIKE
            // NULL", zero rows, read as "no tables".
            object? v = given is not null && given.TryGetValue(name, out var g) && g is not null and not DBNull ? g : null;
            v ??= DefaultOf(p);
            string kind = Str(p, "kind") ?? "";
            if (v is null && Flag(p, "required"))
                throw new SmartWireException($"query '{key}' needs the parameter '{name}'");
            if (kind == "identifier" && v is not null && Text(v).Length == 0)
                // An empty database name must not silently mean "the current database".
                throw new SmartWireException($"query '{key}': the identifier '{name}' is empty");
            if (v is not null && kind == "int")
            {
                try { v = Convert.ToInt64(v, CultureInfo.InvariantCulture); }
                catch (Exception e) when (e is FormatException or InvalidCastException or OverflowException)
                {
                    throw new SmartWireException($"query '{key}': the parameter '{name}' must be a whole number", e);
                }
            }
            else if (v is not null && (kind is "value" or "like" or "identifier")) v = Text(v);
            values[name] = v;
        }
        string sql = SqlPlaceholder.Replace(row.GetProperty("sql").GetString()!, m =>
        {
            if (!m.Groups[2].Success) // {FROM} or {FROM:_v_view}
            {
                string view = m.Groups[1].Success ? m.Groups[1].Value
                    : Str(row, "view") ?? throw new SmartWireException($"query '{key}' uses {{FROM}} but has no view");
                return (values.GetValueOrDefault("database") is { } db ? QuoteIdent(db) + ".." : "") + view;
            }
            return values.GetValueOrDefault(m.Groups[2].Value) is { } v
                ? QuoteIdent(v)
                : throw new SmartWireException($"query '{key}' needs the identifier '{m.Groups[2].Value}'");
        });
        var sb = new StringBuilder();
        int last = 0;
        foreach (var (start, end, name) in NamedParams(sql))
        {
            if (!defs.ContainsKey(name))
                throw new SmartWireException($"query '{key}' uses :{name}, which is not in its params");
            sb.Append(sql, last, start - last).Append(literal(values[name]));
            last = end;
        }
        sb.Append(sql, last, sql.Length - last);
        return new CatalogStatement(sb.ToString(), row);
    }

    private static object? DefaultOf(JsonElement p)
    {
        if (!p.TryGetProperty("default", out var d)) return null;
        return d.ValueKind switch
        {
            JsonValueKind.String => d.GetString(),
            JsonValueKind.Number => d.TryGetInt64(out long l) ? l : d.GetDouble(),
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            _ => null,
        };
    }

    // ---- DDL rendering ---------------------------------------------------------

    private static readonly HashSet<string> FalseTexts = new(StringComparer.Ordinal) { "", "f", "false", "0", "no" };

    internal static bool IsTrue(object? v) => v switch
    {
        null or DBNull => false,
        bool b => b,
        sbyte or byte or short or ushort or int or uint or long or ulong => Convert.ToInt64(v, CultureInfo.InvariantCulture) != 0,
        float or double or decimal => Convert.ToDouble(v, CultureInfo.InvariantCulture) != 0,
        _ => !FalseTexts.Contains(Text(v).Trim().ToLowerInvariant()),
    };

    /// <summary>'if_set': a value is there. DEFAULT 0 is set although '0' is not true.</summary>
    internal static bool IsSet(object? v) => v is not null and not DBNull && Text(v).Length > 0;

    private static bool Passes(JsonElement spec, Func<string, object?> get)
    {
        if (Str(spec, "if") is { Length: > 0 } f && !IsTrue(get(f))) return false;
        if (Str(spec, "if_set") is { Length: > 0 } s && !IsSet(get(s))) return false;
        return true;
    }

    private static readonly Regex Placeholder = new(@"\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}", RegexOptions.CultureInvariant);

    private static string Fmt(string template, Func<string, object?> lookup, Func<object?, string> literal) =>
        Placeholder.Replace(template, m =>
        {
            object? v = lookup(m.Groups[1].Value);
            return m.Groups[2].Value switch
            {
                "ident" => QuoteIdent(v),
                // A string literal through the driver's literal function.
                "literal" => literal(Text(v)),
                _ => Text(v),
            };
        });

    private static Func<string, object?> Lookup(JsonElement clause, IReadOnlyDictionary<string, object?>? row,
        IReadOnlyDictionary<string, object?> objRow, IReadOnlyDictionary<string, object?> pars,
        IReadOnlyDictionary<string, object?> extra, Func<object?, string> literal)
    {
        clause.TryGetProperty("parts", out var parts);
        object? Get(string name)
        {
            if (extra.TryGetValue(name, out var x)) return x;
            if (parts.ValueKind == JsonValueKind.Object && parts.TryGetProperty(name, out var p))
                return Fmt(Passes(p, Get) ? Str(p, "then") ?? "" : Str(p, "else") ?? "", Get, literal);
            foreach (var src in new[] { row, objRow, pars })
                if (src is not null && src.TryGetValue(name, out var v)) return v;
            throw new SmartWireException($"DDL field '{name}' is not in the row, the object row or the parameters");
        }
        return Get;
    }

    /// <summary>The source queries of a DDL object: source name and query key, in file order.</summary>
    internal static IReadOnlyList<(string Source, string Key)> DdlSources(JsonElement obj) =>
        obj.GetProperty("sources").EnumerateObject().Select(p => (p.Name, p.Value.GetString()!)).ToList();

    /// <summary>Apply the empty_means of the query: no row where it is 'not_found' is an error.</summary>
    internal static void CheckRows(JsonElement queryRow, int count)
    {
        if (count == 0 && Str(queryRow, "empty_means") == "not_found")
            throw new SmartWireException($"query '{Str(queryRow, "key")}' found no row: no such object");
    }

    /// <summary>Render the DDL statements of one object from the rows of
    /// its sources (each row a dictionary with lower-case keys). Returns
    /// the statements in order, each with its terminator.</summary>
    internal IReadOnlyList<string> RenderDdl(JsonElement obj, IReadOnlyDictionary<string, object?> pars,
        IReadOnlyDictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>> rows, Func<object?, string> literal)
    {
        string name = Str(obj, "object") ?? "?";
        string what = $"{name} ({string.Join(", ", pars.Where(p => p.Value is not null).Select(p => p.Key + "=" + Text(p.Value)))})";
        string term = Str(_doc.GetProperty("ddl"), "statement_terminator") ?? ";";
        var found = rows[Str(obj, "object_source")!];
        // Two object rows must not give the DDL of one of them.
        if (found.Count != 1) throw new SmartWireException($"{what}: {found.Count} object rows, not 1");
        var objRow = found[0];
        if (obj.TryGetProperty("guards", out var guards) && guards.ValueKind == JsonValueKind.Array)
            foreach (var g in guards.EnumerateArray())
            {
                string field = Str(g, "field")!;
                objRow.TryGetValue(field, out var v);
                bool bad = false;
                if (g.TryGetProperty("in", out var allowed))
                    bad = !allowed.EnumerateArray().Any(a => a.ValueKind == JsonValueKind.String && v is not null and not DBNull && a.GetString() == Text(v));
                if (Flag(g, "set") && !IsSet(v)) bad = true;
                if (bad) throw new SmartWireException($"{what}: {field} is '{Text(v)}': {Str(g, "reason")}");
            }
        var statements = new List<string>();
        int current = -1;
        var clauses = obj.GetProperty("clauses");
        var none = new Dictionary<string, object?>();
        foreach (var cn in obj.GetProperty("clause_order").EnumerateArray())
        {
            if (!clauses.TryGetProperty(cn.GetString()!, out var clause))
                throw new SmartWireException($"DDL object '{name}' has no clause '{cn.GetString()}'");
            string? source = Str(clause, "source");
            IEnumerable<IReadOnlyDictionary<string, object?>> all = source is not null
                ? rows.TryGetValue(source, out var sr) ? sr : throw new SmartWireException($"DDL object '{name}' has no source '{source}'")
                : new[] { objRow };
            var srcRows = all.Where(r => Passes(clause, f => r.TryGetValue(f, out var v) ? v : null)).ToList();
            string template = Str(clause, "template") ?? "";
            var items = new List<string>();
            if (Str(clause, "group_by") is { Length: > 0 } gb)
            {
                // Groups in the order of their first row.
                var groups = new List<(string Key, List<IReadOnlyDictionary<string, object?>> Rows)>();
                foreach (var r in srcRows)
                {
                    string k = gb == "*" ? "*" : (r.TryGetValue(gb, out var gv) && gv is not null and not DBNull ? "v" + Text(gv) : "n");
                    int at = groups.FindIndex(x => x.Key == k);
                    if (at < 0) { groups.Add((k, new())); at = groups.Count - 1; }
                    groups[at].Rows.Add(r);
                }
                foreach (var (_, grp) in groups)
                {
                    var extra = new Dictionary<string, object?>();
                    if (clause.TryGetProperty("lists", out var lists) && lists.ValueKind == JsonValueKind.Object)
                        foreach (var l in lists.EnumerateObject())
                            extra[l.Name] = string.Join(", ", grp.Select(r => QuoteIdent(
                                r.TryGetValue(l.Value.GetString()!, out var lv) ? lv
                                : throw new SmartWireException($"DDL field '{l.Value.GetString()}' is not in the row"))));
                    items.Add(Fmt(template, Lookup(clause, grp[0], objRow, pars, extra, literal), literal));
                }
            }
            else
                foreach (var r in srcRows)
                    items.Add(Fmt(template, Lookup(clause, r, objRow, pars, none, literal), literal));
            string prefix = Str(clause, "prefix") ?? "", suffix = Str(clause, "suffix") ?? "";
            bool newStatement = Flag(clause, "new_statement");
            string text;
            if (items.Count > 0)
            {
                if (source is not null && newStatement)
                {
                    statements.AddRange(items.Select(t => prefix + t + suffix));
                    current = -1;
                    continue;
                }
                text = prefix + string.Join(Str(clause, "separator") ?? "", items) + suffix;
            }
            else if (source is not null && Str(clause, "if_empty") is { } ifEmpty) text = ifEmpty;
            else continue;
            if (newStatement || current < 0)
            {
                statements.Add(text);
                current = statements.Count - 1;
            }
            else statements[current] += text;
        }
        return statements.Select(s => s.TrimEnd().EndsWith(term, StringComparison.Ordinal) ? s : s.TrimEnd('\n') + term).ToList();
    }
}
