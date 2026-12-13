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

    internal static bool InRange(JsonElement row, int[] version)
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

    // ---- names: the section identifier_folds (CATALOG-AND-LOAD.md 5.1) -------------

    private JsonElement Folds()
    {
        if (_doc.TryGetProperty("identifier_folds", out var f) && f.ValueKind == JsonValueKind.Object
            && f.TryGetProperty("rows", out var rows) && rows.ValueKind == JsonValueKind.Array
            && Str(f, "query") is not null)
            return f;
        throw new SmartWireException("the catalog file has no identifier_folds section");
    }

    /// <summary>The key of the query that gives the identifier_case of the server.</summary>
    internal string IdentifierCaseQuery() => Str(Folds(), "query")!;

    /// <summary>The names of the parameters that hold a name or a LIKE
    /// pattern: the lists name_params and pattern_params of identifier_folds.
    /// Any other parameter (a number, an object type, the arguments of a
    /// procedure) keeps its value.</summary>
    internal HashSet<string> FoldedParams()
    {
        var f = Folds();
        var set = new HashSet<string>(StringComparer.Ordinal);
        foreach (var list in new[] { "name_params", "pattern_params" })
            if (f.TryGetProperty(list, out var a) && a.ValueKind == JsonValueKind.Array)
                foreach (var e in a.EnumerateArray()) if (e.ValueKind == JsonValueKind.String) set.Add(e.GetString()!);
        return set;
    }

    /// <summary>The fold ("upper" or "lower") of the first active row of
    /// identifier_folds.rows, in rule_order, for the identifier_case of the
    /// server. An identifier_case with no active row is an error, never a
    /// guess.</summary>
    internal string FoldFor(string? identifierCase)
    {
        var rows = Folds().GetProperty("rows").EnumerateArray()
            .Where(r => r.TryGetProperty("is_active", out var a) && a.ValueKind == JsonValueKind.True && identifierCase is not null && Str(r, "identifier_case") == identifierCase)
            .OrderBy(r => r.GetProperty("rule_order").GetDouble()).ToList();
        if (rows.Count == 0)
            throw new SmartWireException($"no active identifier_folds row for identifier_case {(identifierCase is null ? "null" : "'" + identifierCase + "'")}");
        string? fold = Str(rows[0], "fold");
        if (fold is not ("upper" or "lower"))
            throw new SmartWireException($"identifier_folds row '{identifierCase}' has the unknown fold '{fold}'");
        return fold;
    }

    // The characters that a fold must leave as they are although .NET maps
    // them, and the one that .NET leaves although SQL maps it. NPS folds each
    // character on its own and keeps a character that has no single-character
    // form (ß stays ß). The Python driver keeps a character whose full upper
    // or lower form is longer than one character, and so does this fold: the
    // Greek letters with iota subscript (U+1F80..1F87, U+1F90..1F97,
    // U+1FA0..1FA7, U+1FB3, U+1FC3, U+1FF3) have a 2-character full upper
    // form, so they stay. The dotless i (U+0131) has the single-character
    // upper form I, which .NET invariant case mapping does not give.
    private static bool KeepsUpper(int cp) =>
        cp is (>= 0x1F80 and <= 0x1F87) or (>= 0x1F90 and <= 0x1F97) or (>= 0x1FA0 and <= 0x1FA7) or 0x1FB3 or 0x1FC3 or 0x1FF3;

    /// <summary>Fold each character on its own. A lone surrogate stays.</summary>
    private static string FoldEach(string text, bool upper)
    {
        var sb = new StringBuilder(text.Length);
        for (int i = 0; i < text.Length; i++)
        {
            Rune r;
            if (char.IsHighSurrogate(text[i]) && i + 1 < text.Length && char.IsLowSurrogate(text[i + 1]))
            { r = new Rune(text[i], text[i + 1]); i++; }
            else if (Rune.TryCreate(text[i], out var single)) r = single;
            else { sb.Append(text[i]); continue; }
            Rune f;
            if (upper) f = r.Value == 0x131 ? new Rune('I') : KeepsUpper(r.Value) ? r : Rune.ToUpperInvariant(r);
            else f = Rune.ToLowerInvariant(r);
            sb.Append(f.ToString());
        }
        return sb.ToString();
    }

    /// <summary>The name without the SQL blanks (space, tab, CR, LF, FF, VT)
    /// around it.</summary>
    internal static string TrimName(string text) => text.Trim(' ', '\t', '\r', '\n', '\f', '\v');

    /// <summary>A name as an SQL statement reads it. A plain name folds the
    /// way the server folds an unquoted name (the fold row of
    /// <paramref name="identifierCase"/>). A name in double quotes keeps its
    /// case: the quotes go away and a doubled quote is one quote. A name
    /// that starts with a double quote must end with one, with every quote
    /// inside doubled; else it is an error. A quoted name needs no
    /// identifier_case.</summary>
    internal string FoldName(string? identifierCase, string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        // NAME TRIM (review of jdbc #1117): blanks around a name are not part
        // of it, as in SQL ("id, name" gives NAME). A quoted name keeps the
        // blanks inside its quotes.
        text = TrimName(text);
        if (text.StartsWith('"'))
        {
            string? body = text.Length >= 2 && text.EndsWith('"') ? text[1..^1] : null;
            if (body is null || body.Replace("\"\"", "").Contains('"'))
                throw new SmartWireException($"the quoted name {text} is not complete: a quote inside must be doubled");
            return body.Replace("\"\"", "\"");
        }
        return FoldEach(text, FoldFor(identifierCase) == "upper");
    }

    // ---- SQL building ----------------------------------------------------------

    /// <summary>A quoted identifier. The name is as NPS stores it; the
    /// reader never folds its case. A NUL byte cannot be in a name, and a
    /// name cannot be empty: an empty database name must not silently mean
    /// "the current database".</summary>
    internal static string QuoteIdent(object? name)
    {
        string s = Text(name);
        if (s.Length == 0) throw new SmartWireException("an identifier must not be empty");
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

    /// <summary>The value lookup of a clause, and the names whose text the
    /// reader built itself from checked pieces (a part, a list of quoted
    /// names). The text of a composed name is not checked again.</summary>
    private sealed record Getter(Func<string, object?> Get, HashSet<string> Composed);

    // #944: the words that open and close a procedure body in NPS DDL. The
    // server reads the body as raw text up to the closing word.
    private const string BodyOpen = "BEGIN_PROC", BodyClose = "END_PROC";

    /// <summary>#944: a procedure body ({field} right after BEGIN_PROC in a
    /// template). The body is raw catalog text that the owner of the
    /// procedure wrote. The closing word inside the body would end it
    /// early, and the rest would run as SQL of the person who runs the DDL.
    /// So the word is refused in any letter case and in any place, also
    /// inside a literal or a comment: the server does not lex the body.</summary>
    internal static string CheckBody(string name, string text)
    {
        if (text.Contains('\0')) throw new SmartWireException($"the DDL field '{name}' holds a NUL character");
        if (text.Contains(BodyClose, StringComparison.OrdinalIgnoreCase))
            throw new SmartWireException(
                $"the DDL field '{name}' holds the word {BodyClose}, which would close the procedure body early: the driver does not render this DDL");
        return text;
    }

    /// <summary>#944: a raw SQL fragment of the catalog ({field} with no
    /// :ident and no :literal): a column default, a view definition, a type
    /// text. Another user can own the object, so the text is not trusted.
    /// It must stay ONE piece of ONE statement: the SQL scanner of the
    /// driver must find no ';' outside a literal, a quoted name or a
    /// comment, no literal, name or block comment that does not end, and no
    /// "--" comment that runs to the end of the text (it would take the rest
    /// of the DDL line with it). <paramref name="final"/> is true for a
    /// fragment that ends its statement (a view definition): the catalog
    /// text may end with one ';'.</summary>
    internal static string CheckFragment(string name, string text, bool final)
    {
        if (text.Contains('\0')) throw new SmartWireException($"the DDL field '{name}' holds a NUL character");
        // The mark is a code character after the text. When it is not the
        // last code position, a comment or a literal swallowed it.
        string probe = text + " \u0001";
        List<int> code;
        try { code = SqlText.CodePositions(probe); }
        catch (SmartWireException e)
        {
            throw new SmartWireException($"the DDL field '{name}' is not complete SQL text ({e.Message}): the driver does not render this DDL", e);
        }
        if (code.Count == 0 || code[^1] != probe.Length - 1)
            throw new SmartWireException($"the DDL field '{name}' ends inside a '--' comment: the driver does not render this DDL");
        code.RemoveAt(code.Count - 1);
        if (final && code.Count > 0 && probe[code[^1]] == ';') code.RemoveAt(code.Count - 1);
        if (code.Any(i => probe[i] == ';'))
            throw new SmartWireException(
                $"the DDL field '{name}' holds a ';' outside a literal: it would start a second statement, so the driver does not render this DDL");
        return text;
    }

    /// <summary>Fill the placeholders of a DDL template. A NULL in a
    /// {f:ident} or {f:literal} placeholder is an error: it must never
    /// become a quoted empty name or an empty literal in DDL (a rule that can
    /// meet a NULL uses if_set and leaves the clause out). A raw {f} is
    /// checked as a fragment or, after BEGIN_PROC, as a procedure body.
    /// <paramref name="endsStatement"/> is true only for the template of a
    /// clause whose text is the end of its statement: a raw fragment at the
    /// end of such a template may end with one ';' (a view definition).</summary>
    private static string Fmt(string template, Getter g, Func<object?, string> literal, bool endsStatement = false) =>
        Placeholder.Replace(template, m =>
        {
            string name = m.Groups[1].Value, mode = m.Groups[2].Value;
            object? v = g.Get(name);
            if ((v is null or DBNull) && mode.Length > 0)
                throw new SmartWireException($"DDL field '{name}' is NULL and cannot be {(mode == "ident" ? "an identifier" : "a literal")}");
            if (mode == "ident") return QuoteIdent(v);
            string text = Text(v);
            if (mode == "literal")
            {
                if (text.Contains('\0')) throw new SmartWireException("a catalog text holds a NUL character");
                // A string literal through the driver's literal function.
                return literal(text);
            }
            if (g.Composed.Contains(name)) return text;
            if (template[..m.Index].TrimEnd().EndsWith(BodyOpen, StringComparison.OrdinalIgnoreCase))
                return CheckBody(name, text);
            return CheckFragment(name, text, endsStatement && template[(m.Index + m.Length)..].Trim().Length == 0);
        });

    private static Getter Lookup(JsonElement clause, IReadOnlyDictionary<string, object?>? row,
        IReadOnlyDictionary<string, object?> objRow, IReadOnlyDictionary<string, object?> pars,
        IReadOnlyDictionary<string, object?> extra, Func<object?, string> literal)
    {
        clause.TryGetProperty("parts", out var parts);
        var composed = new HashSet<string>(extra.Keys, StringComparer.Ordinal);
        if (parts.ValueKind == JsonValueKind.Object)
            foreach (var p in parts.EnumerateObject()) composed.Add(p.Name);
        Getter? self = null;
        object? Get(string name)
        {
            if (extra.TryGetValue(name, out var x)) return x;
            if (parts.ValueKind == JsonValueKind.Object && parts.TryGetProperty(name, out var p))
                return Fmt(Passes(p, Get) ? Str(p, "then") ?? "" : Str(p, "else") ?? "", self!, literal);
            foreach (var src in new[] { row, objRow, pars })
                if (src is not null && src.TryGetValue(name, out var v)) return v;
            throw new SmartWireException($"DDL field '{name}' is not in the row, the object row or the parameters");
        }
        return self = new Getter(Get, composed);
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
            // Only the text of a clause that starts a statement, with nothing
            // put after it, can be the end of that statement.
            bool ends = Flag(clause, "new_statement") && string.IsNullOrEmpty(Str(clause, "suffix")) && string.IsNullOrEmpty(Str(clause, "separator"));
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
                    items.Add(Fmt(template, Lookup(clause, grp[0], objRow, pars, extra, literal), literal, ends));
                }
            }
            else
                foreach (var r in srcRows)
                    items.Add(Fmt(template, Lookup(clause, r, objRow, pars, none, literal), literal, ends));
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
            else
            {
                if (statements[current].TrimEnd().EndsWith(term, StringComparison.Ordinal))
                    // A fragment with a final ';' ended the statement (a view
                    // definition). Text after it would be a second statement.
                    throw new SmartWireException($"{what}: the clause '{cn.GetString()}' adds text after the end of a statement");
                statements[current] += text;
            }
        }
        return statements.Select(s => s.TrimEnd().EndsWith(term, StringComparison.Ordinal) ? s : s.TrimEnd('\n') + term).ToList();
    }
}
