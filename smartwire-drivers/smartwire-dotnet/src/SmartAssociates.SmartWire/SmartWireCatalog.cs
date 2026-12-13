using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Text.Json;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #1015: the catalog API and the DDL reconstruction of one open connection
/// (<see cref="SmartWireConnection.Catalog"/>). Every query and every DDL
/// rule comes from the embedded catalog-queries.json (a byte-equal copy of
/// the file that all SmartWire drivers share). Values go into the SQL as
/// literals through the driver's literal function; names that become
/// identifiers are quoted. A failed read throws; it never gives an empty
/// table. A lookup of one object that finds no row throws too.
///
/// Names follow the SQL rule (CATALOG-AND-LOAD.md 5.1). Every named function
/// (a list, Columns, the keys, ExternalTable, Ddl, ExportDdl) folds a plain
/// name and a plain LIKE pattern to the case that the server uses for an
/// unquoted name (<see cref="GetIdentifierCase"/>; upper case on both lab
/// appliances), so <c>ExportDdl("admin")</c> exports ADMIN. A name in double
/// quotes keeps its exact case: the C# text <c>"\"MixedCase\""</c> finds MixedCase, and
/// <c>""</c> inside the quotes is one quote. A name that starts with a double
/// quote must end with one. The generic <see cref="Query"/> and
/// <see cref="GetSchema"/> do not fold: they take a name as NPS stores it,
/// so a tool that lists objects and asks for each one passes the stored name.
/// A pattern is a LIKE pattern ('%' and '_'; a backslash escapes them);
/// null means every name. The column names of a result are those of the
/// file, in lower case.
/// </summary>
public sealed class SmartWireCatalog
{
    private readonly SmartWireConnection _conn;
    private readonly CatalogQueries _doc;

    internal SmartWireCatalog(SmartWireConnection conn, CatalogQueries? doc = null)
    {
        _conn = conn;
        _doc = doc ?? CatalogQueries.Shipped;
    }

    /// <summary>The query keys of the catalog file (for <see cref="Query"/>).</summary>
    public IReadOnlyList<string> QueryKeys => _doc.QueryKeys();

    /// <summary>The object kinds that <see cref="Ddl"/> can reconstruct.</summary>
    public IReadOnlyList<string> DdlKinds => _doc.DdlObjects();

    private int[] Version() => CatalogQueries.ParseVersion(_conn.ServerVersion);

    // ---- the generic read ------------------------------------------------------

    /// <summary>Run the catalog query <paramref name="key"/> with the given
    /// parameters (names as in the catalog file). An absent or null
    /// parameter takes its default.</summary>
    public DataTable Query(string key, IReadOnlyDictionary<string, object?>? parameters = null)
        => FetchA(Build(key, parameters), false, default).GetAwaiter().GetResult();

    /// <summary>The async form of <see cref="Query"/>.</summary>
    public Task<DataTable> QueryAsync(string key, IReadOnlyDictionary<string, object?>? parameters = null,
        CancellationToken cancellationToken = default)
        => FetchA(Build(key, parameters), true, cancellationToken).AsTask();

    /// <summary>The SQL text of a catalog query, with its values as literals.</summary>
    internal CatalogStatement Build(string key, IReadOnlyDictionary<string, object?>? parameters)
        => BuildFor(key, parameters, Version());

    internal CatalogStatement BuildFor(string key, IReadOnlyDictionary<string, object?>? parameters, int[] version)
        => CatalogQueries.Build(_doc.Query(key ?? throw new ArgumentNullException(nameof(key)), version), parameters, SmartWireCommand.Literal);

    /// <summary>Batch B2 (bulk load): the rows of the catalog 'columns'
    /// query for a relation, with the names as NPS stores them (the load
    /// folds before), or null when the relation does not exist. Any other
    /// failure throws.</summary>
    internal async ValueTask<DataTable?> ColumnsOrNullA(string schema, string relation, bool async, CancellationToken ct)
    {
        var t = await FetchA(Build("columns", P(("schema", schema), ("relation", relation))), async, ct, checkRows: false).ConfigureAwait(false);
        return t.Rows.Count == 0 ? null : t;
    }

    private async ValueTask<DataTable> FetchA(CatalogStatement st, bool async, CancellationToken ct, bool checkRows = true)
    {
        string key = CatalogQueries.Str(st.Row, "key") ?? "?";
        var t = new DataTable(key) { Locale = CultureInfo.InvariantCulture };
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = st.Sql;
        // An error of the read goes to the caller: never an empty table.
        DbDataReader r = async ? await cmd.ExecuteReaderAsync(ct).ConfigureAwait(false) : cmd.ExecuteReader();
        try
        {
            for (int i = 0; i < r.FieldCount; i++)
                t.Columns.Add(r.GetName(i).ToLowerInvariant(), Nullable.GetUnderlyingType(r.GetFieldType(i)) ?? r.GetFieldType(i));
            var row = new object[r.FieldCount];
            while (async ? await r.ReadAsync(ct).ConfigureAwait(false) : r.Read())
            {
                r.GetValues(row);
                t.Rows.Add(row);
            }
        }
        finally
        {
            if (async) await r.DisposeAsync().ConfigureAwait(false); else r.Dispose();
        }
        if (checkRows) CatalogQueries.CheckRows(st.Row, t.Rows.Count);
        t.AcceptChanges();
        return t;
    }

    // ---- names (CATALOG-AND-LOAD.md 5.1) ----------------------------------------

    /// <summary>The identifier_case of the server ("UPPERCASE" on both lab
    /// appliances), read once for each connection.</summary>
    public string GetIdentifierCase() => IdentifierCaseA(false, default).GetAwaiter().GetResult();

    /// <summary>The async form of <see cref="GetIdentifierCase"/>.</summary>
    public Task<string> GetIdentifierCaseAsync(CancellationToken cancellationToken = default)
        => IdentifierCaseA(true, cancellationToken).AsTask();

    internal async ValueTask<string> IdentifierCaseA(bool async, CancellationToken ct)
    {
        if (_conn.IdentifierCaseCache is { } cached) return cached;
        var t = await FetchA(Build(_doc.IdentifierCaseQuery(), null), async, ct).ConfigureAwait(false);
        if (t.Rows.Count != 1)
            throw new SmartWireException($"the server gave {t.Rows.Count} identifier_case rows, not 1");
        string? value = t.Rows[0].IsNull("identifier_case") ? null : Convert.ToString(t.Rows[0]["identifier_case"], CultureInfo.InvariantCulture);
        _doc.FoldFor(value); // an unknown case is an error now, and is not kept
        _conn.IdentifierCaseCache = value;
        return value!;
    }

    /// <summary>The name as an SQL statement reads it: a plain name folds to
    /// the identifier_case of the server (<c>admin</c> gives ADMIN) and a
    /// name in double quotes keeps its case (the C# text <c>"\"MixedCase\""</c> gives
    /// MixedCase; <c>""</c> inside is one quote). This is the one fold
    /// function of the driver: the catalog and the bulk load both use it.</summary>
    public string FoldName(string name) => FoldNameA(name, false, default).GetAwaiter().GetResult();

    /// <summary>The async form of <see cref="FoldName"/>.</summary>
    public Task<string> FoldNameAsync(string name, CancellationToken cancellationToken = default)
        => FoldNameA(name, true, cancellationToken).AsTask();

    internal async ValueTask<string> FoldNameA(string name, bool async, CancellationToken ct)
    {
        ArgumentNullException.ThrowIfNull(name);
        // A quoted name keeps its case and needs no identifier_case: a fully
        // quoted call sends no extra query.
        string? ic = name.StartsWith('"') ? null : await IdentifierCaseA(async, ct).ConfigureAwait(false);
        return _doc.FoldName(ic, name);
    }

    /// <summary>The parameters of a named function, with each name and LIKE
    /// pattern read by the fold (the lists of identifier_folds). A number, an
    /// object type, the arguments of a procedure and a null stay as they are.
    /// The identifier_case is read only for a plain name.</summary>
    private async ValueTask<Dictionary<string, object?>?> FoldParamsA(IReadOnlyDictionary<string, object?>? parameters, bool async, CancellationToken ct)
    {
        if (parameters is null) return null;
        var names = _doc.FoldedParams();
        var result = new Dictionary<string, object?>(parameters);
        string? ic = null;
        foreach (var (k, v) in parameters)
        {
            if (v is null or DBNull || !names.Contains(k)) continue;
            if (v is not string text) throw new SmartWireException($"a name must be text, not {v.GetType().Name} (parameter '{k}')");
            if (ic is null && !text.StartsWith('"')) ic = await IdentifierCaseA(async, ct).ConfigureAwait(false);
            result[k] = _doc.FoldName(ic, text);
        }
        return result;
    }

    /// <summary>A named function: the plain names fold first, then the query runs.</summary>
    private DataTable Named(string key, IReadOnlyDictionary<string, object?>? parameters = null)
        => NamedA(key, parameters, false, default).GetAwaiter().GetResult();

    private Task<DataTable> NamedAsync(string key, IReadOnlyDictionary<string, object?>? parameters, CancellationToken ct)
        => NamedA(key, parameters, true, ct).AsTask();

    private async ValueTask<DataTable> NamedA(string key, IReadOnlyDictionary<string, object?>? parameters, bool async, CancellationToken ct)
    {
        var folded = await FoldParamsA(parameters, async, ct).ConfigureAwait(false);
        return await FetchA(Build(key, folded), async, ct).ConfigureAwait(false);
    }

    // A key query gives no row for a table with no key AND for a table that
    // does not exist. The 'table' query tells the two cases apart: it throws
    // when the table is not there, so "no keys" never hides a wrong name.
    private async ValueTask<DataTable> KeyReadA(string key, string? database, string schema, string table, bool async, CancellationToken ct)
    {
        var p = await FoldParamsA(P(("database", database), ("schema", schema), ("relation", table)), async, ct).ConfigureAwait(false);
        await CheckTableA(p!, async, ct).ConfigureAwait(false);
        return await FetchA(Build(key, p), async, ct).ConfigureAwait(false);
    }

    private async ValueTask CheckTableA(IReadOnlyDictionary<string, object?> folded, bool async, CancellationToken ct)
    {
        try { await FetchA(Build("table", folded), async, ct).ConfigureAwait(false); }
        catch (SmartWireException e) when (e.Message.Contains("found no row", StringComparison.Ordinal))
        {
            throw new SmartWireException($"no table ({Describe(folded)}): {e.Message}", e);
        }
    }

    private DataTable KeyRead(string key, string? database, string schema, string table)
        => KeyReadA(key, database, schema, table, false, default).GetAwaiter().GetResult();

    /// <summary>The keys of one table: the four key lists in one call. The
    /// table must exist: with no such table the call throws, so "no keys"
    /// never hides a wrong name.</summary>
    public TableKeys Keys(string schema, string table, string? database = null)
    {
        var p = FoldParamsA(P(("database", database), ("schema", schema), ("relation", table)), false, default).GetAwaiter().GetResult()!;
        CheckTableA(p, false, default).GetAwaiter().GetResult();
        DataTable Read(string key) => FetchA(Build(key, p), false, default).GetAwaiter().GetResult();
        return new TableKeys(Read("primary_key"), Read("unique_keys"), Read("foreign_keys"), Read("referencing_keys"));
    }

    private static Dictionary<string, object?> P(params (string Name, object? Value)[] p)
        => p.ToDictionary(x => x.Name, x => x.Value);

    // ---- lists -----------------------------------------------------------------

    /// <summary>The databases of the system.</summary>
    public DataTable Databases(string? databasePattern = null)
        => Named("databases", P(("database_pattern", databasePattern)));

    /// <summary>The schemas of a database (null: the current database).</summary>
    public DataTable Schemas(string? database = null, string? schemaPattern = null)
        => Named("schemas", P(("database", database), ("schema_pattern", schemaPattern)));

    /// <summary>The tables of a database. <paramref name="objTypePattern"/>
    /// selects TABLE, EXTERNAL TABLE or TEMP TABLE.</summary>
    public DataTable Tables(string? database = null, string? schemaPattern = null, string? tablePattern = null, string? objTypePattern = null)
        => Named("tables", P(("database", database), ("schema_pattern", schemaPattern), ("table_pattern", tablePattern), ("objtype_pattern", objTypePattern)));

    /// <summary>The views of a database.</summary>
    public DataTable Views(string? database = null, string? schemaPattern = null, string? viewPattern = null)
        => Named("views", P(("database", database), ("schema_pattern", schemaPattern), ("view_pattern", viewPattern)));

    /// <summary>The columns of one table, view or sequence, in order.
    /// Throws when no such relation exists.</summary>
    public DataTable Columns(string schema, string relation, string? database = null)
        => Named("columns", P(("database", database), ("schema", schema), ("relation", relation)));

    /// <summary>The stored procedures of a database, one row per overload.</summary>
    public DataTable Procedures(string? database = null, string? schemaPattern = null, string? procedurePattern = null)
        => Named("procedures", P(("database", database), ("schema_pattern", schemaPattern), ("procedure_pattern", procedurePattern)));

    /// <summary>The synonyms of a database.</summary>
    public DataTable Synonyms(string? database = null, string? schemaPattern = null, string? synonymPattern = null)
        => Named("synonyms", P(("database", database), ("schema_pattern", schemaPattern), ("synonym_pattern", synonymPattern)));

    /// <summary>The sequences of a database.</summary>
    public DataTable Sequences(string? database = null, string? schemaPattern = null, string? sequencePattern = null)
        => Named("sequences", P(("database", database), ("schema_pattern", schemaPattern), ("sequence_pattern", sequencePattern)));

    /// <summary>The primary key of a table, one row per key column. No row: no
    /// key. A table that does not exist throws (see <see cref="Keys"/>).</summary>
    public DataTable PrimaryKey(string schema, string table, string? database = null)
        => KeyRead("primary_key", database, schema, table);

    /// <summary>The unique keys of a table, one row per key column.</summary>
    public DataTable UniqueKeys(string schema, string table, string? database = null)
        => KeyRead("unique_keys", database, schema, table);

    /// <summary>The foreign keys of a table (the keys that refer to other tables).</summary>
    public DataTable ForeignKeys(string schema, string table, string? database = null)
        => KeyRead("foreign_keys", database, schema, table);

    /// <summary>The foreign keys of other tables that refer to this table.</summary>
    public DataTable ReferencingKeys(string schema, string table, string? database = null)
        => KeyRead("referencing_keys", database, schema, table);

    // ---- wave 2: storage, sessions, accounts, routines, search ------------------

    private static Dictionary<string, object?> Sys(Dictionary<string, object?> p, bool includeSystem)
    {
        // min_objid 0 lists the system objects too.
        if (includeSystem) p["min_objid"] = 0;
        return p;
    }

    /// <summary>The storage of each table and external table: ALLOCATED_BYTES,
    /// USED_BYTES and SKEW. They are NULL for a table with no data on disk:
    /// NULL means "no storage", never 0.</summary>
    public DataTable TableSizes(string? tablePattern = null, string? schemaPattern = null, string? database = null, bool includeSystem = false)
        => Named("table_sizes", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("table_pattern", tablePattern)), includeSystem));

    /// <summary>The async form of <see cref="TableSizes"/>.</summary>
    public Task<DataTable> TableSizesAsync(string? tablePattern = null, string? schemaPattern = null, string? database = null, bool includeSystem = false, CancellationToken cancellationToken = default)
        => NamedAsync("table_sizes", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("table_pattern", tablePattern)), includeSystem), cancellationToken);

    /// <summary>The sessions. A user without the ADMIN privilege sees only its
    /// own sessions: a short list is a valid answer, not an error.</summary>
    public DataTable Sessions(string? userPattern = null, string? databasePattern = null)
        => Named("sessions", P(("user_pattern", userPattern), ("database_pattern", databasePattern)));

    /// <summary>The async form of <see cref="Sessions"/>.</summary>
    public Task<DataTable> SessionsAsync(string? userPattern = null, string? databasePattern = null, CancellationToken cancellationToken = default)
        => NamedAsync("sessions", P(("user_pattern", userPattern), ("database_pattern", databasePattern)), cancellationToken);

    /// <summary>The queries that run now. An empty table is a valid answer.</summary>
    public DataTable RunningQueries() => Named("running_queries");

    /// <summary>The async form of <see cref="RunningQueries"/>.</summary>
    public Task<DataTable> RunningQueriesAsync(CancellationToken cancellationToken = default)
        => NamedAsync("running_queries", null, cancellationToken);

    /// <summary>The recent queries, newest first. NPS keeps only the recent
    /// ones. For a user without the ADMIN privilege, NPS gives the rows of
    /// other users with QH_USER, QH_DATABASE and QH_SQL NULL; a pattern skips them.</summary>
    public DataTable QueryHistory(string? userPattern = null, string? databasePattern = null)
        => Named("query_history", P(("user_pattern", userPattern), ("database_pattern", databasePattern)));

    /// <summary>The async form of <see cref="QueryHistory"/>.</summary>
    public Task<DataTable> QueryHistoryAsync(string? userPattern = null, string? databasePattern = null, CancellationToken cancellationToken = default)
        => NamedAsync("query_history", P(("user_pattern", userPattern), ("database_pattern", databasePattern)), cancellationToken);

    /// <summary>The users. Without the ADMIN privilege: only the own user.</summary>
    public DataTable Users(string? userPattern = null) => Named("users", P(("user_pattern", userPattern)));

    /// <summary>The async form of <see cref="Users"/>.</summary>
    public Task<DataTable> UsersAsync(string? userPattern = null, CancellationToken cancellationToken = default)
        => NamedAsync("users", P(("user_pattern", userPattern)), cancellationToken);

    /// <summary>The groups that the user may see.</summary>
    public DataTable Groups(string? groupPattern = null) => Named("groups", P(("group_pattern", groupPattern)));

    /// <summary>The async form of <see cref="Groups"/>.</summary>
    public Task<DataTable> GroupsAsync(string? groupPattern = null, CancellationToken cancellationToken = default)
        => NamedAsync("groups", P(("group_pattern", groupPattern)), cancellationToken);

    /// <summary>The (GROUPNAME, USERNAME) pairs of the groups.</summary>
    public DataTable GroupMembers(string? groupPattern = null, string? userPattern = null)
        => Named("group_members", P(("group_pattern", groupPattern), ("user_pattern", userPattern)));

    /// <summary>The async form of <see cref="GroupMembers"/>.</summary>
    public Task<DataTable> GroupMembersAsync(string? groupPattern = null, string? userPattern = null, CancellationToken cancellationToken = default)
        => NamedAsync("group_members", P(("group_pattern", groupPattern), ("user_pattern", userPattern)), cancellationToken);

    /// <summary>The user-defined functions, one row for each signature.
    /// <paramref name="includeSystem"/> also lists the built-in functions.</summary>
    public DataTable Functions(string? functionPattern = null, string? schemaPattern = null, string? database = null, bool includeSystem = false)
        => Named("functions", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("function_pattern", functionPattern)), includeSystem));

    /// <summary>The async form of <see cref="Functions"/>.</summary>
    public Task<DataTable> FunctionsAsync(string? functionPattern = null, string? schemaPattern = null, string? database = null, bool includeSystem = false, CancellationToken cancellationToken = default)
        => NamedAsync("functions", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("function_pattern", functionPattern)), includeSystem), cancellationToken);

    /// <summary>The user-defined aggregates, one row for each signature.
    /// <paramref name="includeSystem"/> also lists the built-in aggregates.</summary>
    public DataTable Aggregates(string? aggregatePattern = null, string? schemaPattern = null, string? database = null, bool includeSystem = false)
        => Named("aggregates", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("aggregate_pattern", aggregatePattern)), includeSystem));

    /// <summary>The async form of <see cref="Aggregates"/>.</summary>
    public Task<DataTable> AggregatesAsync(string? aggregatePattern = null, string? schemaPattern = null, string? database = null, bool includeSystem = false, CancellationToken cancellationToken = default)
        => NamedAsync("aggregates", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("aggregate_pattern", aggregatePattern)), includeSystem), cancellationToken);

    /// <summary>A search across the object types of a database: tables,
    /// external tables, views, sequences, synonyms, procedures and more (OBJTYPE).</summary>
    public DataTable Objects(string? objectPattern = null, string? schemaPattern = null, string? objTypePattern = null, string? database = null, bool includeSystem = false)
        => Named("objects", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("object_pattern", objectPattern), ("objtype_pattern", objTypePattern)), includeSystem));

    /// <summary>The async form of <see cref="Objects"/>.</summary>
    public Task<DataTable> ObjectsAsync(string? objectPattern = null, string? schemaPattern = null, string? objTypePattern = null, string? database = null, bool includeSystem = false, CancellationToken cancellationToken = default)
        => NamedAsync("objects", Sys(P(("database", database), ("schema_pattern", schemaPattern), ("object_pattern", objectPattern), ("objtype_pattern", objTypePattern)), includeSystem), cancellationToken);

    /// <summary>The plain views only (OBJTYPE 'VIEW'): never a materialized,
    /// system or management view. The DDL export lists views with it.</summary>
    public DataTable PlainViews(string? viewPattern = null, string? schemaPattern = null, string? database = null)
        => Named("plain_views", P(("database", database), ("schema_pattern", schemaPattern), ("view_pattern", viewPattern)));

    /// <summary>The async form of <see cref="PlainViews"/>.</summary>
    public Task<DataTable> PlainViewsAsync(string? viewPattern = null, string? schemaPattern = null, string? database = null, CancellationToken cancellationToken = default)
        => NamedAsync("plain_views", P(("database", database), ("schema_pattern", schemaPattern), ("view_pattern", viewPattern)), cancellationToken);

    /// <summary>The options of one external table: a table with one row
    /// (DATAOBJECT and each option of the USING clause). Throws when no such
    /// external table exists.</summary>
    public DataTable ExternalTable(string schema, string table, string? database = null)
        => Named("external_table", P(("database", database), ("schema", schema), ("relation", table)));

    /// <summary>The async form of <see cref="ExternalTable"/>.</summary>
    public Task<DataTable> ExternalTableAsync(string schema, string table, string? database = null, CancellationToken cancellationToken = default)
        => NamedAsync("external_table", P(("database", database), ("schema", schema), ("relation", table)), cancellationToken);

    // ---- DDL -------------------------------------------------------------------

    /// <summary>Reconstruct the DDL of one object. <paramref name="kind"/>
    /// is one of <see cref="DdlKinds"/> (table, view, procedure, synonym,
    /// sequence); the parameters are those of the catalog file for that
    /// kind. Returns the statements in order, each with its terminator.
    /// Throws when the object does not exist or the rule refuses it (an
    /// external table, for example).</summary>
    public IReadOnlyList<string> Ddl(string kind, IReadOnlyDictionary<string, object?> parameters)
        => DdlA(kind, parameters, false, default).GetAwaiter().GetResult();

    /// <summary>The async form of <see cref="Ddl"/>.</summary>
    public Task<IReadOnlyList<string>> DdlAsync(string kind, IReadOnlyDictionary<string, object?> parameters,
        CancellationToken cancellationToken = default)
        => DdlA(kind, parameters, true, cancellationToken).AsTask();

    private async ValueTask<IReadOnlyList<string>> DdlA(string kind, IReadOnlyDictionary<string, object?> parameters, bool async, CancellationToken ct)
    {
        ArgumentNullException.ThrowIfNull(kind);
        ArgumentNullException.ThrowIfNull(parameters);
        var version = Version();
        var obj = _doc.DdlObject(kind, version);
        var known = CatalogQueries.Params(obj);
        var unknown = parameters.Keys.Where(k => known.All(p => p.Name != k)).OrderBy(k => k, StringComparer.Ordinal).ToList();
        if (unknown.Count > 0)
            throw new SmartWireException($"DDL object '{kind}' has no parameter {string.Join(", ", unknown)}");
        // The names of the caller fold like an SQL name (5.1); the rows that
        // the export lists come back as NPS stores them and never pass here.
        parameters = (await FoldParamsA(parameters, async, ct).ConfigureAwait(false))!;
        var rows = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>();
        foreach (var (source, key) in CatalogQueries.DdlSources(obj))
        {
            var qrow = _doc.Query(key, version);
            var names = CatalogQueries.Params(qrow).Select(p => p.Name).ToHashSet();
            var own = parameters.Where(p => names.Contains(p.Key)).ToDictionary(p => p.Key, p => p.Value);
            DataTable t;
            try { t = await FetchA(CatalogQueries.Build(qrow, own, SmartWireCommand.Literal), async, ct).ConfigureAwait(false); }
            catch (SmartWireException e) when (e.Message.Contains("found no row", StringComparison.Ordinal))
            {
                throw new SmartWireException($"no {kind} ({Describe(parameters)}): {e.Message}", e);
            }
            rows[source] = ToRows(t);
        }
        return _doc.RenderDdl(obj, parameters, rows, SmartWireCommand.Literal);
    }

    private static string Describe(IReadOnlyDictionary<string, object?> p)
        => string.Join(", ", p.Where(x => x.Value is not null).Select(x => x.Key + "=" + Convert.ToString(x.Value, CultureInfo.InvariantCulture)));

    internal static IReadOnlyList<IReadOnlyDictionary<string, object?>> ToRows(DataTable t)
    {
        var list = new List<IReadOnlyDictionary<string, object?>>(t.Rows.Count);
        foreach (DataRow r in t.Rows)
        {
            var d = new Dictionary<string, object?>(t.Columns.Count);
            foreach (DataColumn c in t.Columns) d[c.ColumnName] = r.IsNull(c) ? null : r[c];
            list.Add(d);
        }
        return list;
    }

    private static string Join(IReadOnlyList<string> statements) => string.Join("\n", statements);

    /// <summary>The CREATE TABLE text of a permanent table: columns, types,
    /// NOT NULL, DEFAULT, constraints, DISTRIBUTE ON, ORGANIZE ON, and the
    /// COMMENT statements.</summary>
    public string TableDdl(string schema, string table, string? database = null)
        => Join(Ddl("table", P(("database", database), ("schema", schema), ("relation", table))));

    /// <summary>The CREATE OR REPLACE VIEW text of a view.</summary>
    public string ViewDdl(string schema, string view, string? database = null)
        => Join(Ddl("view", P(("database", database), ("schema", schema), ("view", view))));

    /// <summary>The CREATE OR REPLACE PROCEDURE text of one overload.
    /// <paramref name="arguments"/> is the ARGUMENTS text as NPS stores it,
    /// for example "(INTEGER, CHARACTER VARYING(20))" (see <see cref="Procedures"/>).</summary>
    public string ProcedureDdl(string schema, string procedure, string arguments, string? database = null)
        => Join(Ddl("procedure", P(("database", database), ("schema", schema), ("procedure", procedure), ("arguments", arguments))));

    /// <summary>The CREATE SYNONYM text of a synonym.</summary>
    public string SynonymDdl(string schema, string synonym, string? database = null)
        => Join(Ddl("synonym", P(("database", database), ("schema", schema), ("synonym", synonym))));

    /// <summary>The CREATE SEQUENCE text of a sequence (null database: the
    /// current database).</summary>
    public string SequenceDdl(string schema, string sequence, string? database = null)
        // The default database is a name as NPS stores it: quote it, so that the
        // fold keeps its case.
        => Join(Ddl("sequence", P(("database", database ?? "\"" + _conn.Database.Replace("\"", "\"\"") + "\""), ("schema", schema), ("sequence", sequence))));

    /// <summary>The CREATE EXTERNAL TABLE text of an external table. Throws
    /// when the rule cannot rebuild it (a fixed-length, compressed or cloud table).</summary>
    public string ExternalTableDdl(string schema, string table, string? database = null)
        => Join(Ddl("external_table", P(("database", database), ("schema", schema), ("relation", table))));

    /// <summary>The DDL of the objects of one schema, as statements in the
    /// order in which they must run (the ddl.export order of the catalog file).
    /// The export holds six kinds: sequence, table, external_table, view,
    /// procedure and synonym. It does not export functions, aggregates,
    /// libraries or materialized views, and a schema that holds them is not
    /// an error. <paramref name="schema"/> is the name as NPS stores it (upper
    /// case unless quoted). A schema that does not exist, or a name in the wrong
    /// case, throws. <paramref name="objects"/> limits the kinds (case does
    /// not matter); an empty list or an unknown kind throws. A rule that
    /// refuses a listed object, or a listed object that is gone, throws an
    /// error that names the object: the call never gives a partial export.
    /// An existing schema with no object of the six kinds gives an empty list.</summary>
    public IReadOnlyList<string> ExportDdl(string schema, string? database = null, IReadOnlyList<string>? objects = null)
        => ExportA(schema, database, objects, false, default).GetAwaiter().GetResult();

    /// <summary>The async form of <see cref="ExportDdl"/>.</summary>
    public Task<IReadOnlyList<string>> ExportDdlAsync(string schema, string? database = null, IReadOnlyList<string>? objects = null,
        CancellationToken cancellationToken = default)
        => ExportA(schema, database, objects, true, cancellationToken).AsTask();

    private async ValueTask<IReadOnlyList<string>> ExportA(string schema, string? database, IReadOnlyList<string>? objects, bool async, CancellationToken ct)
    {
        if (string.IsNullOrEmpty(schema)) throw new SmartWireException("the DDL export needs a schema name");
        var version = Version();
        // The schema and the database fold like an SQL name (5.1): export_ddl
        // with "admin" exports ADMIN, and a quoted "admin" finds no schema.
        var folded = (await FoldParamsA(P(("schema", schema), ("database", database)), async, ct).ConfigureAwait(false))!;
        return await Export(_doc, version, (string)folded["schema"]!, (string?)folded["database"], objects, async ? 1 : 0, ct).ConfigureAwait(false);
    }

    // The fetch that the export uses: one catalog query, run on this connection.
    private async ValueTask<IReadOnlyList<IReadOnlyDictionary<string, object?>>> FetchRows(string key, IReadOnlyDictionary<string, object?> p,
        int[] version, bool async, CancellationToken ct)
        => ToRows(await FetchA(CatalogQueries.Build(_doc.Query(key, version), p, SmartWireCommand.Literal), async, ct).ConfigureAwait(false));

    private ValueTask<IReadOnlyList<string>> Export(CatalogQueries doc, int[] version, string schema, string? database,
        IReadOnlyList<string>? kinds, int mode, CancellationToken ct)
        => ExportCore(doc, version, schema, database, kinds,
            (key, p) => FetchRows(key, p, version, mode == 1, ct), (obj, kind, pars, fetch) => RenderOne(doc, version, obj, kind, pars, fetch));

    // Render one DDL object from rows that fetch(key, params) gives.
    private static async ValueTask<IReadOnlyList<string>> RenderOne(CatalogQueries doc, int[] version, JsonElement obj, string kind,
        IReadOnlyDictionary<string, object?> parameters,
        Func<string, IReadOnlyDictionary<string, object?>, ValueTask<IReadOnlyList<IReadOnlyDictionary<string, object?>>>> fetch)
    {
        var known = CatalogQueries.Params(obj);
        var unknown = parameters.Keys.Where(k => known.All(p => p.Name != k)).OrderBy(k => k, StringComparer.Ordinal).ToList();
        if (unknown.Count > 0)
            throw new SmartWireException($"DDL object '{kind}' has no parameter {string.Join(", ", unknown)}");
        var rows = new Dictionary<string, IReadOnlyList<IReadOnlyDictionary<string, object?>>>();
        foreach (var (source, key) in CatalogQueries.DdlSources(obj))
        {
            var qrow = doc.Query(key, version);
            var names = CatalogQueries.Params(qrow).Select(p => p.Name).ToHashSet();
            var own = parameters.Where(p => names.Contains(p.Key)).ToDictionary(p => p.Key, p => p.Value);
            rows[source] = await fetch(key, own).ConfigureAwait(false);
        }
        return doc.RenderDdl(obj, parameters, rows, SmartWireCommand.Literal);
    }

    /// <summary>A LIKE pattern that matches the name and nothing else: a
    /// backslash before each '_', '%' and backslash (the like_escape of the file).</summary>
    internal static string EscapeLike(string name)
    {
        var sb = new System.Text.StringBuilder(name.Length + 4);
        foreach (char c in name)
        {
            if (c is '_' or '%' or '\\') sb.Append('\\');
            sb.Append(c);
        }
        return sb.ToString();
    }

    private static object? JsonValue(JsonElement e) => e.ValueKind switch
    {
        JsonValueKind.String => e.GetString(),
        JsonValueKind.Number => e.TryGetInt64(out var l) ? (object)l : e.GetDouble(), // (object): a plain ?: would widen the long to double
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        _ => null,
    };

    // The parameters of the list query of an export row or of the schema_check.
    private static Dictionary<string, object?> ListParams(CatalogQueries doc, int[] version, JsonElement row, IReadOnlyDictionary<string, string?> args)
    {
        var kindOf = CatalogQueries.Params(doc.Query(CatalogQueries.Str(row, "list_query")!, version)).ToDictionary(p => p.Name, p => p.Kind);
        var pars = new Dictionary<string, object?>();
        if (row.TryGetProperty("list_values", out var lv) && lv.ValueKind == JsonValueKind.Object)
            foreach (var v in lv.EnumerateObject()) pars[v.Name] = JsonValue(v.Value);
        if (row.TryGetProperty("list_args", out var la) && la.ValueKind == JsonValueKind.Object)
            foreach (var a in la.EnumerateObject())
            {
                string? value = args[a.Value.GetString()!];
                if (value is null) continue; // an argument that is null is not given
                // The schema goes to a LIKE parameter: escape it, so that the
                // schema MY_S does not also list the objects of MYXS.
                pars[a.Name] = kindOf[a.Name] == "like" ? EscapeLike(value) : value;
            }
        return pars;
    }

    // The active rows of ddl.export.order for the server version, in rule_order.
    internal static List<JsonElement> ExportRows(CatalogQueries doc, int[] version, IReadOnlyList<string>? kinds)
    {
        var rows = doc.ExportOrder(version);
        if (kinds is null) return rows;
        if (kinds.Any(k => k is null))
            throw new SmartWireException("objects must be a list of DDL kinds, for example [\"table\", \"view\"]");
        var lower = kinds.Select(k => k.ToLowerInvariant()).ToList();
        // An empty filter exports nothing: that is a caller error, not an empty schema.
        if (lower.Count == 0)
            throw new SmartWireException("objects is empty: give at least one DDL kind, or null for every kind");
        var missing = lower.Except(rows.Select(r => CatalogQueries.Str(r, "object")!)).OrderBy(k => k, StringComparer.Ordinal).ToList();
        if (missing.Count > 0)
            throw new SmartWireException($"the DDL export has no active row for {string.Join(", ", missing)} on NPS {string.Join(".", version)}");
        return rows.Where(r => lower.Contains(CatalogQueries.Str(r, "object")!)).ToList();
    }

    /// <summary>The export algorithm of ddl.export, on the rows that
    /// <paramref name="fetch"/> gives. The same algorithm as the Python reference.</summary>
    internal static async ValueTask<IReadOnlyList<string>> ExportCore(CatalogQueries doc, int[] version, string schema, string? database,
        IReadOnlyList<string>? kinds,
        Func<string, IReadOnlyDictionary<string, object?>, ValueTask<IReadOnlyList<IReadOnlyDictionary<string, object?>>>> fetch,
        Func<JsonElement, string, IReadOnlyDictionary<string, object?>,
            Func<string, IReadOnlyDictionary<string, object?>, ValueTask<IReadOnlyList<IReadOnlyDictionary<string, object?>>>>,
            ValueTask<IReadOnlyList<string>>> render)
    {
        if (string.IsNullOrEmpty(schema)) throw new SmartWireException("the DDL export needs a schema name");
        var args = new Dictionary<string, string?> { ["schema"] = schema, ["database"] = database };
        var rows = ExportRows(doc, version, kinds);
        var check = doc.ExportSchemaCheck();
        var found = await fetch(CatalogQueries.Str(check, "list_query")!, ListParams(doc, version, check, args)).ConfigureAwait(false);
        string field = CatalogQueries.Str(check, "match_field")!;
        // The list query matches with LIKE; the check needs the exact name, so an
        // empty export never stands for a schema that is not there.
        if (!found.Any(r => r.TryGetValue(field, out var v) && v is not null && Convert.ToString(v, CultureInfo.InvariantCulture) == schema))
            throw new SmartWireException(
                $"the DDL export found no schema '{schema}'{(database is null ? "" : $" in database '{database}'")}: no such schema (NPS keeps names in upper case unless they were quoted)");
        var statements = new List<string>();
        foreach (var row in rows)
        {
            string kind = CatalogQueries.Str(row, "object")!;
            var listed = await fetch(CatalogQueries.Str(row, "list_query")!, ListParams(doc, version, row, args)).ConfigureAwait(false);
            if (CatalogQueries.Str(row, "sort_field") is { } sf)
                // OrderBy is stable: equal values keep the order of the list.
                listed = listed.OrderBy(r => r[sf], Comparer<object?>.Default).ToList();
            var obj = doc.DdlObject(kind, version);
            foreach (var item in listed)
            {
                var ddlParams = new Dictionary<string, object?>();
                foreach (var p in row.GetProperty("ddl_params").EnumerateObject()) ddlParams[p.Name] = item.TryGetValue(p.Value.GetString()!, out var cell) ? cell
                        : throw new SmartWireException($"the list of {kind} has no column '{p.Value.GetString()}' (ddl.export ddl_params)");
                try { statements.AddRange(await render(obj, kind, ddlParams, fetch).ConfigureAwait(false)); }
                catch (SmartWireException e)
                {
                    // A refused or vanished object stops the export and names the
                    // object: a skip would give a schema with a hole.
                    throw new SmartWireException($"DDL export of {kind} {Describe(ddlParams)}: {e.Message}", e);
                }
            }
        }
        return statements;
    }

    // ---- DbConnection.GetSchema ---------------------------------------------

    // The ADO.NET names of the collections whose name is not the query key.
    // Every other query key of the file is a collection under its own name,
    // so a new row of the file is a new collection with no code change.
    private static readonly (string Collection, string Key)[] s_standard =
    {
        ("Databases", "databases"), ("Schemas", "schemas"), ("Tables", "tables"), ("Views", "views"),
        ("Columns", "columns"), ("Procedures", "procedures"), ("Synonyms", "synonyms"), ("Sequences", "sequences"),
        ("PrimaryKeys", "primary_key"), ("UniqueKeys", "unique_keys"), ("ForeignKeys", "foreign_keys"),
        ("ReferencingKeys", "referencing_keys"),
    };

    private IEnumerable<(string Collection, string Key)> Collections()
    {
        var keys = _doc.QueryKeys();
        foreach (var s in s_standard) if (keys.Contains(s.Key)) yield return s;
        foreach (var k in keys) if (s_standard.All(s => s.Key != k)) yield return (k, k);
    }

    /// <summary>The restrictions of a collection: the parameters of its
    /// query, in file order, without the numeric filters.</summary>
    private static List<string> Restrictions(JsonElement row)
        => CatalogQueries.Params(row).Where(p => p.Kind != "int").Select(p => p.Name).ToList();

    internal DataTable GetSchema(string? collection, string?[]? restrictions)
    {
        collection = string.IsNullOrEmpty(collection) ? DbMetaDataCollectionNames.MetaDataCollections : collection;
        var version = Version();
        if (collection.Equals(DbMetaDataCollectionNames.MetaDataCollections, StringComparison.OrdinalIgnoreCase))
        {
            NoRestrictions(collection, restrictions);
            var t = new DataTable(DbMetaDataCollectionNames.MetaDataCollections) { Locale = CultureInfo.InvariantCulture };
            t.Columns.Add(DbMetaDataColumnNames.CollectionName, typeof(string));
            t.Columns.Add(DbMetaDataColumnNames.NumberOfRestrictions, typeof(int));
            t.Columns.Add(DbMetaDataColumnNames.NumberOfIdentifierParts, typeof(int));
            t.Rows.Add(DbMetaDataCollectionNames.MetaDataCollections, 0, 0);
            t.Rows.Add(DbMetaDataCollectionNames.Restrictions, 0, 0);
            t.Rows.Add(DbMetaDataCollectionNames.DataSourceInformation, 0, 0);
            foreach (var (name, key) in Collections())
            {
                var row = _doc.Query(key, version);
                var rs = Restrictions(row);
                t.Rows.Add(name, rs.Count, rs.Count(r => !r.EndsWith("_pattern", StringComparison.Ordinal)));
            }
            t.AcceptChanges();
            return t;
        }
        if (collection.Equals(DbMetaDataCollectionNames.Restrictions, StringComparison.OrdinalIgnoreCase))
        {
            NoRestrictions(collection, restrictions);
            var t = new DataTable(DbMetaDataCollectionNames.Restrictions) { Locale = CultureInfo.InvariantCulture };
            t.Columns.Add("CollectionName", typeof(string));
            t.Columns.Add("RestrictionName", typeof(string));
            t.Columns.Add("RestrictionNumber", typeof(int));
            foreach (var (name, key) in Collections())
            {
                int n = 0;
                foreach (var r in Restrictions(_doc.Query(key, version))) t.Rows.Add(name, r, ++n);
            }
            t.AcceptChanges();
            return t;
        }
        if (collection.Equals(DbMetaDataCollectionNames.DataSourceInformation, StringComparison.OrdinalIgnoreCase))
        {
            NoRestrictions(collection, restrictions);
            var t = new DataTable(DbMetaDataCollectionNames.DataSourceInformation) { Locale = CultureInfo.InvariantCulture };
            t.Columns.Add(DbMetaDataColumnNames.DataSourceProductName, typeof(string));
            t.Columns.Add(DbMetaDataColumnNames.DataSourceProductVersion, typeof(string));
            t.Columns.Add(DbMetaDataColumnNames.DataSourceProductVersionNormalized, typeof(string));
            t.Columns.Add(DbMetaDataColumnNames.IdentifierCase, typeof(int));
            t.Columns.Add(DbMetaDataColumnNames.QuotedIdentifierCase, typeof(int));
            t.Columns.Add(DbMetaDataColumnNames.ParameterMarkerFormat, typeof(string));
            // An unquoted name is stored in upper case and matches in any
            // case; a quoted name keeps its case.
            t.Rows.Add("IBM Netezza Performance Server", _conn.ServerVersion, string.Join(".", version),
                (int)IdentifierCase.Insensitive, (int)IdentifierCase.Sensitive, "@{0}");
            t.AcceptChanges();
            return t;
        }
        var match = Collections().Where(c => c.Collection.Equals(collection, StringComparison.OrdinalIgnoreCase)).ToList();
        if (match.Count == 0)
            throw new ArgumentException(
                $"GetSchema: no collection '{collection}'. The collections are: MetaDataCollections, Restrictions, DataSourceInformation, "
                + string.Join(", ", Collections().Select(c => c.Collection)), nameof(collection));
        var qrow = _doc.Query(match[0].Key, version);
        var names = Restrictions(qrow);
        if (restrictions is not null && restrictions.Length > names.Count)
            throw new ArgumentException(
                $"GetSchema: the collection '{match[0].Collection}' has {names.Count} restrictions ({string.Join(", ", names)}), not {restrictions.Length}",
                nameof(restrictions));
        var pars = new Dictionary<string, object?>();
        for (int i = 0; restrictions is not null && i < restrictions.Length; i++) pars[names[i]] = restrictions[i];
        var result = FetchA(CatalogQueries.Build(qrow, pars, SmartWireCommand.Literal), false, default).GetAwaiter().GetResult();
        result.TableName = match[0].Collection;
        return result;
    }

    private static void NoRestrictions(string collection, string?[]? restrictions)
    {
        if (restrictions is { Length: > 0 })
            throw new ArgumentException($"GetSchema: the collection '{collection}' takes no restrictions", nameof(restrictions));
    }
}

/// <summary>The four key lists of one table (see <see cref="SmartWireCatalog.Keys"/>).
/// <see cref="ForeignKeys"/> holds the keys of this table that refer to other
/// tables. <see cref="ReferencingKeys"/> holds the keys of other tables that
/// refer to this table. Each list has one row for each key column.</summary>
public sealed record TableKeys(DataTable PrimaryKey, DataTable UniqueKeys, DataTable ForeignKeys, DataTable ReferencingKeys);
