defmodule SmartWire.Catalog do
  @moduledoc """
  The catalog API and the DDL reconstruction (#1039).

  Every catalog query and every DDL rule is DATA: the driver reads them from
  its copy of `catalog-queries.json` (`priv/catalog-queries.json`, byte-equal
  to the file that all SmartWire drivers share). This module holds no catalog
  SQL. A change of a query or of a DDL rule is a change of that file.

      {:ok, conn} = SmartWire.connect(host: "nps", database: "SALES", user: "u", password: "p")
      SmartWire.Catalog.tables(conn, schema_pattern: "ADMIN", table_pattern: "ORD%")
      SmartWire.Catalog.columns(conn, schema: "ADMIN", relation: "ORDERS")
      SmartWire.Catalog.ddl(conn, :table, schema: "ADMIN", relation: "ORDERS")

  Rules:

  - A list function returns a list of rows. A row is a map from the column
    name in lower case to the text that `SmartWire.query/2` gives (`nil` is
    SQL NULL). The column names are the `columns` of the query row.
  - A failed read raises `SmartWire.Error`. It never returns an empty list.
    An empty list means that the catalog holds no such row. An exact lookup
    (`table/2`, `view/2`, `columns/2`, ...) of an object that does not exist
    raises too: the file says so with `empty_means: "not_found"`.
  - Parameters have the names of the file. A name is the text that NPS
    stores: `ORDERS` for an unquoted name, the exact text for a quoted name.
    The driver does not fold the case. A value goes to the server as a
    literal of `SmartWire.literal/1`; a name that becomes an identifier is
    put in double quotes, with each double quote doubled. An empty
    identifier is an error. A parameter that the query does not have is an
    error.
  - A `*_pattern` parameter is a LIKE pattern (default `%`). NPS takes the
    backslash as the LIKE escape character: `like_escape/1` makes a pattern
    that matches one name as it is.
  - The driver picks, for each query, the first active row in `rule_order`
    whose version range holds the version of the server.
  """

  alias SmartWire.Error

  @path Path.expand("../../priv/catalog-queries.json", __DIR__)
  @external_resource @path
  @text File.read!(@path)

  @doc "The bytes of the shipped catalog file."
  def shipped_text, do: @text

  @doc false
  def doc do
    case :persistent_term.get({__MODULE__, :doc}, nil) do
      nil ->
        d = check_doc(decode(@text))
        :persistent_term.put({__MODULE__, :doc}, d)
        d

      d ->
        d
    end
  end

  defp decode(text) do
    case SmartWire.Json.decode(text) do
      {:ok, d} -> d
      {:error, why} -> fail("catalog-queries.json is not valid JSON: #{why}")
    end
  end

  # The gate of the repository validates the whole file. The driver checks
  # the parts that it relies on, so a damaged copy is an error at the first
  # use and never half a catalog.
  defp check_doc(d) do
    ok =
      is_map(d) and is_list(d["queries"]) and d["queries"] != [] and is_map(d["ddl"]) and
        is_list(d["ddl"]["objects"]) and is_binary(d["ddl"]["statement_terminator"]) and
        Enum.all?(d["queries"], fn r ->
          is_map(r) and is_binary(r["key"]) and is_integer(r["rule_order"]) and is_boolean(r["is_active"]) and
            is_binary(r["sql"]) and is_list(r["params"]) and is_list(r["columns"]) and
            r["empty_means"] in ["not_found", "empty"]
        end) and
        Enum.all?(d["ddl"]["objects"], fn o ->
          is_map(o) and is_binary(o["object"]) and is_integer(o["rule_order"]) and is_boolean(o["is_active"]) and
            is_map(o["sources"]) and is_list(o["clause_order"]) and is_map(o["clauses"])
        end)

    if ok, do: d, else: fail("catalog-queries.json does not have the structure that the driver reads")
  end

  defp fail(msg), do: raise(Error, message: "catalog: " <> msg)

  # ------------------------------------------------------------------ API

  @doc "The databases. Parameter: `database_pattern`."
  def databases(conn, params \\ []), do: fetch(conn, "databases", params)

  @doc "The schemas. Parameters: `database`, `schema_pattern`, `min_schemaid`."
  def schemas(conn, params \\ []), do: fetch(conn, "schemas", params)

  @doc "The tables. Parameters: `database`, `schema_pattern`, `table_pattern`, `objtype_pattern`, `min_objid`."
  def tables(conn, params \\ []), do: fetch(conn, "tables", params)

  @doc "One table. Parameters: `schema` and `relation` (required), `database`, `min_objid`. No such table raises."
  def table(conn, params), do: fetch(conn, "table", params)

  @doc "The views. Parameters: `database`, `schema_pattern`, `view_pattern`, `min_objid`."
  def views(conn, params \\ []), do: fetch(conn, "views", params)

  @doc "One view with its definition. Parameters: `schema` and `view` (required), `database`. No such view raises."
  def view(conn, params), do: fetch(conn, "view", params)

  @doc "The columns of a table or a view. Parameters: `schema` and `relation` (required), `database`. No such relation raises."
  def columns(conn, params), do: fetch(conn, "columns", params)

  @doc "The procedures. Parameters: `database`, `schema_pattern`, `procedure_pattern`."
  def procedures(conn, params \\ []), do: fetch(conn, "procedures", params)

  @doc "The synonyms. Parameters: `database`, `schema_pattern`, `synonym_pattern`."
  def synonyms(conn, params \\ []), do: fetch(conn, "synonyms", params)

  @doc "The sequences. Parameters: `database`, `schema_pattern`, `sequence_pattern`, `min_objid`."
  def sequences(conn, params \\ []), do: fetch(conn, "sequences", params)

  @doc "The storage of each table and external table: `allocated_bytes`, `used_bytes` and `skew`. They are `nil` for a table with no data on disk: `nil` means no storage, never 0. Parameters: `database`, `schema_pattern`, `table_pattern`, `min_objid`."
  def table_sizes(conn, params \\ []), do: fetch(conn, "table_sizes", params)

  @doc "The sessions. Parameters: `user_pattern`, `database_pattern`. A user without the ADMIN privilege sees only its own sessions: a short list is a valid answer, not an error."
  def sessions(conn, params \\ []), do: fetch(conn, "sessions", params)

  @doc "The queries that run now. No parameter. An empty list is a valid answer."
  def running_queries(conn, params \\ []), do: fetch(conn, "running_queries", params)

  @doc "The recent queries, newest first. Parameters: `user_pattern`, `database_pattern`. For a user without the ADMIN privilege, NPS gives the rows of other users with the user, database and SQL columns `nil`; a pattern skips them."
  def query_history(conn, params \\ []), do: fetch(conn, "query_history", params)

  @doc "The users. Parameter: `user_pattern`. Without the ADMIN privilege: only the own user."
  def users(conn, params \\ []), do: fetch(conn, "users", params)

  @doc "The groups that the user may see. Parameter: `group_pattern`."
  def groups(conn, params \\ []), do: fetch(conn, "groups", params)

  @doc "The group and user pairs of the groups. Parameters: `group_pattern`, `user_pattern`."
  def group_members(conn, params \\ []), do: fetch(conn, "group_members", params)

  @doc "The user-defined functions, one row for each signature. Parameters: `database`, `schema_pattern`, `function_pattern`, `min_objid` (0 also lists the built-in functions)."
  def functions(conn, params \\ []), do: fetch(conn, "functions", params)

  @doc "The user-defined aggregates, one row for each signature. Parameters: `database`, `schema_pattern`, `aggregate_pattern`, `min_objid` (0 also lists the built-in aggregates)."
  def aggregates(conn, params \\ []), do: fetch(conn, "aggregates", params)

  @doc "A search across the object types of a database (the `objtype` column). Parameters: `database`, `schema_pattern`, `object_pattern`, `objtype_pattern`, `min_objid`."
  def objects(conn, params \\ []), do: fetch(conn, "objects", params)

  @doc "The plain views only (`objtype` VIEW): never a materialized, system or management view. The DDL export lists views with it. Parameters: `database`, `schema_pattern`, `view_pattern`."
  def plain_views(conn, params \\ []), do: fetch(conn, "plain_views", params)

  @doc "The options of one external table: a list with one row (`dataobject` and each option of the USING clause). Parameters: `schema` and `relation` (required), `database`. No such external table raises."
  def external_table(conn, params), do: fetch(conn, "external_table", params)

  @doc "The primary key columns of a table. Parameters: `schema` and `relation` (required), `database`."
  def primary_key(conn, params), do: fetch(conn, "primary_key", params)

  @doc "The unique key columns of a table. Parameters as `primary_key/2`."
  def unique_keys(conn, params), do: fetch(conn, "unique_keys", params)

  @doc "The foreign key columns of a table. Parameters as `primary_key/2`."
  def foreign_keys(conn, params), do: fetch(conn, "foreign_keys", params)

  @doc "The foreign keys of other tables that name this table. Parameters as `primary_key/2`."
  def referencing_keys(conn, params), do: fetch(conn, "referencing_keys", params)

  @doc """
  The keys of a table: a map with `:primary_key`, `:unique_keys`,
  `:foreign_keys` and `:referencing_keys`. Parameters as `primary_key/2`.
  """
  def keys(conn, params) do
    %{
      primary_key: primary_key(conn, params),
      unique_keys: unique_keys(conn, params),
      foreign_keys: foreign_keys(conn, params),
      referencing_keys: referencing_keys(conn, params)
    }
  end

  @doc "The distribution columns of a table; `[]` is DISTRIBUTE ON RANDOM. Parameters as `primary_key/2`."
  def distribution_columns(conn, params), do: fetch(conn, "distribution_columns", params)

  @doc "The ORGANIZE ON columns of a table. Parameters as `primary_key/2`."
  def organize_columns(conn, params), do: fetch(conn, "organize_columns", params)

  @doc "The NPS version of the server as a list of integers: `[11, 2, 1, 10]`."
  def server_version(conn) do
    key = {__MODULE__, :version, conn.state}

    case Process.get(key) do
      nil ->
        # The version picks the rows, so the version row itself is the first
        # active one in rule_order with no range check.
        row =
          doc()["queries"]
          |> Enum.filter(&(&1["key"] == "nps_version" and &1["is_active"]))
          |> Enum.sort_by(& &1["rule_order"])
          |> List.first() || fail("the file has no active row for the query \"nps_version\"")

        {sql, _} = build(row, %{})

        v =
          case run(conn, sql) do
            [[text | _] | _] when is_binary(text) -> parse_version(text)
            other -> fail("the version query gave #{inspect(other)}, not one text")
          end

        Process.put(key, v)
        v

      v ->
        v
    end
  end

  @doc """
  Run the catalog query `key` of the file (`"tables"`, `"columns"`, ...) and
  return its rows. The named functions of this module call it. Use it for a
  query that a later version of the file adds.
  """
  def fetch(conn, key, params \\ []) do
    row = query_row(to_string(key), server_version(conn))
    {sql, cols} = build(row, norm(params))
    check_rows(row, rows_as_maps(run(conn, sql), cols, row))
  end

  @doc """
  The rows of a list query for ALL databases (`"schemas"`, `"tables"`,
  `"views"`, `"synonyms"`, `"sequences"`: the queries with an `xdb_view`).
  Returns `%{rows: rows, denied: databases}`.

  The driver first reads the cross-database view. NPS refuses that view to a
  user without the right ("Permission denied"). Then the driver reads the
  view of each database. `denied` names each database whose view the server
  refused to this user: its rows are NOT in `rows`. Any other error raises.
  """
  def all_databases(conn, key, params \\ []) do
    key = to_string(key)
    version = server_version(conn)
    row = query_row(key, version)
    p = norm(params)

    if row["xdb_view"] in [nil, ""], do: fail("query #{inspect(key)} has no cross-database view")
    if Map.get(p, "database") != nil, do: fail("all_databases/3 takes no database parameter")

    {sql, cols} = build(%{row | "view" => row["xdb_view"]}, p)

    case SmartWire.query(conn, sql) do
      {:ok, res} ->
        %{rows: rows_as_maps(res.rows, cols, row), denied: []}

      {:error, msg} ->
        if denied?(msg) and SmartWire.open?(conn) and SmartWire.transaction_status(conn) != :failed do
          each_database(conn, row, p, cols)
        else
          fail("query #{inspect(key)} failed: #{msg}")
        end
    end
  end

  defp each_database(conn, row, p, cols) do
    names = for d <- fetch(conn, "databases"), do: d["database"]

    {rows, denied} =
      Enum.reduce(names, {[], []}, fn db, {rows, denied} ->
        {sql, _} = build(row, Map.put(p, "database", db))

        case SmartWire.query(conn, sql) do
          {:ok, res} ->
            {[rows_as_maps(res.rows, cols, row) | rows], denied}

          {:error, msg} ->
            if denied?(msg) and SmartWire.open?(conn) and SmartWire.transaction_status(conn) != :failed,
              do: {rows, [db | denied]},
              else: fail("query #{inspect(row["key"])} failed in database #{inspect(db)}: #{msg}")
        end
      end)

    %{rows: rows |> Enum.reverse() |> Enum.concat(), denied: Enum.reverse(denied)}
  end

  defp denied?(msg), do: String.contains?(String.downcase(to_string(msg)), "permission denied")

  @doc """
  A LIKE pattern that matches `name` as it is: a backslash goes before each
  `_`, `%` and backslash (the `like_escape` of the file).
  """
  def like_escape(name) when is_binary(name) do
    esc = get_in(doc(), ["parameter_contract", "like_escape"]) || "\\"
    String.replace(name, [esc, "_", "%"], fn c -> esc <> c end)
  end

  @doc """
  The DDL of one object as a list of statements, each with its terminator.
  `kind` is `:table`, `:view`, `:procedure`, `:synonym` or `:sequence` (an
  `object` of the file).

      ddl(conn, :table, schema: "ADMIN", relation: "ORDERS")
      ddl(conn, :external_table, schema: "ADMIN", relation: "EXT1")
      ddl(conn, :view, schema: "ADMIN", view: "V1")
      ddl(conn, :procedure, schema: "ADMIN", procedure: "P1", arguments: "(INTEGER)")
      ddl(conn, :synonym, schema: "ADMIN", synonym: "S1")
      ddl(conn, :sequence, database: "SALES", schema: "ADMIN", sequence: "SEQ1")

  A table gives its columns, types, NOT NULL, DEFAULT, constraints,
  DISTRIBUTE ON and ORGANIZE ON, and its comments. An object that does not
  exist, or an object that the rule does not cover (an external table, for
  example), raises `SmartWire.Error`.
  """
  def ddl(conn, kind, params) do
    version = server_version(conn)
    render(doc(), to_string(kind), version, norm(params), fn key, p ->
      row = query_row(key, version)
      {sql, cols} = build(row, p)
      rows_as_maps(run(conn, sql), cols, row)
    end)
  end

  @doc """
  The DDL of the objects of one schema: a list of statements, in the order
  in which they must run (the `ddl.export` order of the file).

      SmartWire.Catalog.export_ddl(conn, "ADMIN")
      SmartWire.Catalog.export_ddl(conn, "ADMIN", objects: [:table, :view], database: "SALES")

  The export holds six kinds: sequence, table, external_table, view,
  procedure and synonym, in the order of the file. It does not export
  functions, aggregates, libraries or materialized views, and a schema that
  holds them is not an error.

  `schema` is the name as NPS stores it (upper case unless it was quoted).
  A schema that does not exist, or a name in the wrong case, raises
  `SmartWire.Error`. `:database` nil is the current database. `:objects`
  limits the kinds (atoms or texts, case does not matter). A plain text, an
  empty list and an unknown kind raise. A rule that refuses a listed object
  (a guard), or a listed object that is gone, raises an error that names the
  object: the call never returns a partial export. An existing schema with
  no object of the six kinds gives `[]`.
  """
  def export_ddl(conn, schema, opts \\ []) do
    if not Keyword.keyword?(opts), do: fail("export_ddl/3 options must be a keyword list, got #{inspect(opts)}")

    case Keyword.keys(opts) -- [:database, :objects] do
      [] -> :ok
      other -> fail("export_ddl/3 has no option #{Enum.join(other, ", ")} (it has: database, objects)")
    end

    version = server_version(conn)

    export(doc(), version, schema, opts[:database], opts[:objects], fn key, p ->
      row = query_row(key, version)
      {sql, cols} = build(row, p)
      rows_as_maps(run(conn, sql), cols, row)
    end)
  end

  @doc false
  # fetch.(key, params) runs a catalog query and returns its rows as maps.
  def export(d, version, schema, database, objects, fetch) do
    if not (is_binary(schema) and schema != ""), do: fail("the DDL export needs a schema name")
    rows = export_rows(d, version, objects)
    export = d["ddl"]["export"]
    check = (is_map(export) && export["schema_check"]) || fail("the catalog file has no ddl.export schema_check")
    args = %{"schema" => schema, "database" => database}

    found = fetch.(check["list_query"], list_params(d, version, check, args))

    # The list query matches with LIKE; the check needs the exact name, so an
    # empty export never stands for a schema that is not there.
    if not Enum.any?(found, &(&1[check["match_field"]] == schema)) do
      fail(
        "the DDL export found no schema #{inspect(schema)}#{if database, do: " in database " <> inspect(database), else: ""}: " <>
          "no such schema (NPS keeps names in upper case unless they were quoted)"
      )
    end

    Enum.flat_map(rows, fn row ->
      listed = fetch.(row["list_query"], list_params(d, version, row, args))

      listed =
        case row["sort_field"] do
          f when f in [nil, ""] -> listed
          f -> sort_listed(row, listed, f)
        end

      Enum.flat_map(listed, fn item ->
        ddl_params = Map.new(row["ddl_params"], fn {p, f} -> {p, Map.fetch!(item, f)} end)

        try do
          render(d, row["object"], version, ddl_params, fetch)
        rescue
          # A refused or vanished object stops the export and names the
          # object: a skip would give a schema with a hole.
          e in Error -> fail("DDL export of #{row["object"]} #{inspect(ddl_params)}: #{e.message}")
        end
      end)
    end)
  end

  # The driver reads every column as text, so "99" would sort after
  # "300001". A sort column that holds whole numbers sorts as numbers (OBJID,
  # the creation order). Enum.sort_by/2 is stable: equal values keep the order
  # of the list query.
  defp sort_listed(row, listed, field) do
    Enum.sort_by(listed, fn r ->
      case r[field] do
        n when is_integer(n) ->
          n

        t when is_binary(t) ->
          case Integer.parse(t) do
            {n, ""} -> n
            _ -> fail("the sort column #{inspect(field)} of the export row #{inspect(row["object"])} holds #{inspect(t)}, not a number")
          end

        other ->
          fail("the sort column #{inspect(field)} of the export row #{inspect(row["object"])} holds #{inspect(other)}, not a number")
      end
    end)
  end

  defp export_rows(d, version, objects) do
    export = d["ddl"]["export"]

    if not (is_map(export) and is_list(export["order"])), do: fail("the catalog file has no ddl.export order")

    rows =
      export["order"]
      |> Enum.sort_by(& &1["rule_order"])
      |> Enum.filter(&(&1["is_active"] and in_range?(&1, version)))

    cond do
      objects == nil ->
        rows

      not is_list(objects) or not Enum.all?(objects, &(is_binary(&1) or is_atom(&1))) or Enum.any?(objects, &(&1 in [nil, true, false])) ->
        fail("objects must be a list of DDL kinds, for example [:table, :view]")

      objects == [] ->
        # An empty filter exports nothing: a caller error, not an empty schema.
        fail("objects is empty: give at least one DDL kind, or nil for every kind")

      true ->
        wanted = Enum.map(objects, &(&1 |> to_string() |> String.downcase()))

        case Enum.sort(Enum.uniq(wanted -- Enum.map(rows, & &1["object"]))) do
          [] -> Enum.filter(rows, &(&1["object"] in wanted))
          missing -> fail("the DDL export has no active row for #{Enum.join(missing, ", ")} on NPS #{Enum.join(version, ".")}")
        end
    end
  end

  # The parameters of the list query of an export row or of the schema_check.
  defp list_params(d, version, row, args) do
    kinds = Map.new(query_row(row["list_query"], version, d)["params"], &{&1["name"], &1["kind"]})

    Enum.reduce(row["list_args"] || %{}, row["list_values"] || %{}, fn {pname, arg}, acc ->
      case args[arg] do
        nil ->
          acc

        v ->
          # A like parameter gets the schema escaped, so MY_S does not also
          # list the objects of MYXS.
          Map.put(acc, pname, if(kinds[pname] == "like", do: like_escape(v), else: v))
      end
    end)
  end

  @doc "As `ddl/3`, as one text: the statements joined by a blank line."
  def ddl_text(conn, kind, params), do: ddl(conn, kind, params) |> Enum.join("\n\n")

  # ------------------------------------------------------------------ rows

  defp run(conn, sql) do
    case SmartWire.query(conn, sql) do
      {:ok, res} -> res.rows
      {:error, msg} -> fail("the catalog query failed: #{msg}")
    end
  end

  # The file lists the result columns of each query. A result with another
  # number of columns is a contract fault, not data.
  defp rows_as_maps(rows, cols, row) do
    n = length(cols)

    Enum.map(rows, fn r ->
      if length(r) != n,
        do: fail("query #{inspect(row["key"])} gave #{length(r)} columns; the file lists #{n}")

      Map.new(Enum.zip(cols, r))
    end)
  end

  defp check_rows(row, rows) do
    if rows == [] and row["empty_means"] == "not_found",
      do: fail("query #{inspect(row["key"])} found no row: no such object")

    rows
  end

  defp norm(params) when is_list(params) or is_map(params) do
    Map.new(params, fn
      {k, v} when is_atom(k) or is_binary(k) -> {to_string(k), v}
      other -> fail("a parameter must be a name and a value, got #{inspect(other)}")
    end)
  end

  defp norm(params), do: fail("the parameters must be a keyword list or a map, got #{inspect(params)}")

  # ------------------------------------------------------------------ picking

  @doc false
  def parse_version(text) do
    tail = text |> to_string() |> String.split("Release", parts: 2) |> List.last()

    case Regex.run(~r/\d+(?:\.\d+)*/, tail) do
      [m] -> m |> String.split(".") |> Enum.map(&String.to_integer/1)
      _ -> fail("no NPS version in #{inspect(text)}")
    end
  end

  # A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11.
  defp in_range?(row, version) do
    not_below?(version, row["min_nps"]) and not_above?(version, row["max_nps"])
  end

  defp not_below?(_version, nil), do: true
  defp not_below?(version, bound), do: (b = parse_version(bound); Enum.take(version, length(b)) >= b)
  defp not_above?(_version, nil), do: true
  defp not_above?(version, bound), do: (b = parse_version(bound); Enum.take(version, length(b)) <= b)

  defp pick(rows, version, what) do
    rows
    |> Enum.sort_by(& &1["rule_order"])
    |> Enum.find(&(&1["is_active"] and in_range?(&1, version))) ||
      fail("no active row for #{what} on NPS #{Enum.join(version, ".")}")
  end

  @doc false
  def query_row(key, version, d \\ nil),
    do: pick(Enum.filter((d || doc())["queries"], &(&1["key"] == key)), version, "query #{inspect(key)}")

  defp ddl_object(d, name, version),
    do: pick(Enum.filter(d["ddl"]["objects"], &(&1["object"] == name)), version, "DDL object #{inspect(name)}")

  # ------------------------------------------------------------------ SQL

  @doc false
  def quote_ident(name), do: "\"" <> String.replace(to_string(name), "\"", "\"\"") <> "\""

  # {FROM}, {FROM:_v_view} and {IDENT:name} are found in ONE pass: a value
  # that one placeholder put in is never scanned again, so a database named
  # "{IDENT:schema}" stays inside its quotes.
  @placeholder ~r/\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}/

  @doc """
  The SQL text of a query row with its parameters, and the column names.
  `{sql, columns}`. No I/O.
  """
  def build(row, params) do
    key = row["key"]
    defs = Map.new(row["params"], &{&1["name"], &1})

    case params |> Map.keys() |> Enum.reject(&Map.has_key?(defs, &1)) |> Enum.sort() do
      [] -> :ok
      unknown -> fail("query #{inspect(key)} has no parameter #{Enum.join(unknown, ", ")}")
    end

    values =
      Map.new(defs, fn {name, p} ->
        # nil means "not given". A NULL bind would give "schema LIKE NULL":
        # zero rows, read as "no tables".
        v = Map.get(params, name)
        v = if v == nil, do: p["default"], else: v
        if v == nil and p["required"] == true, do: fail("query #{inspect(key)} needs the parameter #{inspect(name)}")
        {name, param_value(key, name, p["kind"], v)}
      end)

    sql =
      Regex.replace(@placeholder, row["sql"], fn whole, view, ident ->
        cond do
          String.starts_with?(whole, "{FROM") ->
            db = values["database"]
            view = if view == "", do: row["view"], else: view
            if view in [nil, ""], do: fail("query #{inspect(key)} uses {FROM} and has no view")
            if(db != nil, do: quote_ident(db) <> "..", else: "") <> view

          true ->
            v = values[ident]
            if v == nil, do: fail("query #{inspect(key)} needs the identifier #{inspect(ident)}")
            quote_ident(v)
        end
      end)

    {bind_named(sql, key, defs, values), row["columns"]}
  end

  defp param_value(_key, _name, _kind, nil), do: nil

  defp param_value(key, name, "identifier", v) do
    if not is_binary(v), do: fail("query #{inspect(key)}: the identifier #{inspect(name)} must be a text, got #{inspect(v)}")
    # An empty database name must not silently mean "the current database".
    if v == "", do: fail("query #{inspect(key)}: the identifier #{inspect(name)} is empty")
    # The server reads the query as a NUL-terminated text.
    if String.contains?(v, <<0>>), do: fail("query #{inspect(key)}: the identifier #{inspect(name)} holds a NUL byte")
    if not String.valid?(v), do: fail("query #{inspect(key)}: the identifier #{inspect(name)} is not valid UTF-8")
    v
  end

  defp param_value(key, name, "int", v) do
    cond do
      is_integer(v) -> v
      is_binary(v) and Regex.match?(~r/\A[+-]?\d+\z/, v) -> String.to_integer(v)
      true -> fail("query #{inspect(key)}: the parameter #{inspect(name)} must be an integer, got #{inspect(v)}")
    end
  end

  defp param_value(key, name, kind, v) when kind in ["value", "like"] do
    if not (is_binary(v) and String.valid?(v)),
      do: fail("query #{inspect(key)}: the parameter #{inspect(name)} must be a text, got #{inspect(v)}")

    v
  end

  defp param_value(key, name, kind, _v),
    do: fail("query #{inspect(key)}: the parameter #{inspect(name)} has the unknown kind #{inspect(kind)}")

  # Each :name outside a literal, a quoted name and a :: cast becomes the
  # literal of its value (SmartWire.literal/1: quotes doubled, NUL refused).
  defp bind_named(sql, key, defs, values), do: bind_named(sql, key, defs, values, [])

  defp bind_named(<<>>, _key, _defs, _values, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp bind_named(<<q, rest::binary>>, key, defs, values, acc) when q in [?', ?"] do
    {inside, rest} = quoted(rest, q, [])
    bind_named(rest, key, defs, values, [[q, inside] | acc])
  end

  defp bind_named(<<"::", rest::binary>>, key, defs, values, acc),
    do: bind_named(rest, key, defs, values, ["::" | acc])

  defp bind_named(<<":", rest::binary>>, key, defs, values, acc) do
    case Regex.run(~r/\A[A-Za-z_][A-Za-z0-9_]*/, rest) do
      [name] ->
        if not Map.has_key?(defs, name), do: fail("query #{inspect(key)} uses :#{name}, which is not in its params")
        v = values[name]
        # A missing value must never become a NULL bind.
        if v == nil, do: fail("query #{inspect(key)} needs the parameter #{inspect(name)}")
        rest = binary_part(rest, byte_size(name), byte_size(rest) - byte_size(name))
        bind_named(rest, key, defs, values, [SmartWire.literal(v) | acc])

      nil ->
        bind_named(rest, key, defs, values, [":" | acc])
    end
  end

  defp bind_named(<<c, rest::binary>>, key, defs, values, acc), do: bind_named(rest, key, defs, values, [c | acc])

  # The text up to the closing quote, with the quote. '' and "" stay inside.
  defp quoted(<<q, q, rest::binary>>, q, acc), do: quoted(rest, q, [[q, q] | acc])
  defp quoted(<<q, rest::binary>>, q, acc), do: {[Enum.reverse(acc), q], rest}
  defp quoted(<<c, rest::binary>>, q, acc), do: quoted(rest, q, [c | acc])
  defp quoted(<<>>, _q, acc), do: {Enum.reverse(acc), <<>>}

  # ------------------------------------------------------------------ DDL

  @false_texts ["", "f", "false", "0", "no"]

  defp true?(nil), do: false
  defp true?(v) when is_boolean(v), do: v
  defp true?(v) when is_number(v), do: v != 0
  defp true?(v), do: (v |> to_string() |> String.trim() |> String.downcase()) not in @false_texts

  # 'if_set': a value is there. DEFAULT 0 is set although "0" is not true.
  defp set?(v), do: v != nil and to_string(v) != ""

  # The test of a clause or a part: 'if' is a BOOLEAN test, 'if_set' a presence test.
  defp passes?(spec, get) do
    (spec["if"] in [nil, ""] or true?(get.(spec["if"]))) and
      (spec["if_set"] in [nil, ""] or set?(get.(spec["if_set"])))
  end

  @field ~r/\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}/

  defp fmt(template, lookup) do
    Regex.replace(@field, template, fn _whole, name, how ->
      v = lookup.(name)

      case how do
        "ident" ->
          if v == nil, do: fail("DDL field #{inspect(name)} is NULL and cannot be an identifier")
          quote_ident(v)

        "literal" ->
          if v == nil, do: fail("DDL field #{inspect(name)} is NULL and cannot be a literal")
          text = to_string(v)
          if String.contains?(text, <<0>>), do: fail("DDL field #{inspect(name)} holds a NUL byte")
          "'" <> String.replace(text, "'", "''") <> "'"

        _ ->
          if v == nil, do: "", else: to_string(v)
      end
    end)
  end

  defp lookup(clause, row, obj_row, params, extra) do
    parts = clause["parts"] || %{}
    get = fn get, name -> field(name, parts, [row, obj_row, params], extra, get) end
    fn name -> get.(get, name) end
  end

  defp field(name, parts, sources, extra, get) do
    cond do
      Map.has_key?(extra, name) ->
        extra[name]

      Map.has_key?(parts, name) ->
        p = parts[name]
        g = fn n -> get.(get, n) end
        fmt(if(passes?(p, g), do: p["then"], else: p["else"] || ""), g)

      true ->
        case Enum.find(sources, &(&1 != nil and Map.has_key?(&1, name))) do
          nil -> fail("DDL field #{inspect(name)} is not in the row, the object row or the parameters")
          src -> src[name]
        end
    end
  end

  @doc false
  # fetch.(key, params) runs a catalog query and returns its rows as maps.
  def render(d, name, version, params, fetch) do
    obj = ddl_object(d, name, version)
    term = d["ddl"]["statement_terminator"]
    known = for p <- obj["params"] || [], do: p["name"]

    case params |> Map.keys() |> Enum.reject(&(&1 in known)) |> Enum.sort() do
      [] -> :ok
      unknown -> fail("DDL object #{inspect(name)} has no parameter #{Enum.join(unknown, ", ")}")
    end

    rows =
      Map.new(obj["sources"], fn {src, key} ->
        row = query_row(key, version, d)
        names = for p <- row["params"], do: p["name"]

        got =
          try do
            check_rows(row, fetch.(key, Map.take(params, names)))
          rescue
            e in Error -> fail("no #{name} #{inspect(params)}: #{e.message}")
          end

        {src, got}
      end)

    obj_row =
      case rows[obj["object_source"]] do
        [one] -> one
        # Two object rows must not give the DDL of one of them.
        found -> fail("#{name} #{inspect(params)}: #{length(found || [])} object rows, not 1")
      end

    for g <- obj["guards"] || [] do
      v = obj_row[g["field"]]

      if (is_list(g["in"]) and v not in g["in"]) or (g["set"] == true and not set?(v)),
        do: fail("#{name} #{inspect(params)}: #{g["field"]} is #{inspect(v)}: #{g["reason"]}")
    end

    {statements, _} =
      Enum.reduce(obj["clause_order"], {[], false}, fn cname, {st, open?} ->
        clause = obj["clauses"][cname] || fail("DDL object #{inspect(name)} has no clause #{inspect(cname)}")
        from_source = clause["source"] not in [nil, ""]
        src = if from_source, do: rows[clause["source"]] || fail("clause #{inspect(cname)} names an unknown source"), else: [obj_row]
        src_rows = Enum.filter(src, fn r -> passes?(clause, &Map.get(r, &1)) end)
        items = clause_items(clause, src_rows, obj_row, params)
        prefix = clause["prefix"] || ""
        suffix = clause["suffix"] || ""
        new? = clause["new_statement"] == true

        cond do
          items != [] and from_source and new? ->
            {Enum.reverse(Enum.map(items, &(prefix <> &1 <> suffix))) ++ st, false}

          items != [] ->
            add_text(st, open?, new?, prefix <> Enum.join(items, clause["separator"] || "") <> suffix)

          from_source and Map.has_key?(clause, "if_empty") ->
            add_text(st, open?, new?, clause["if_empty"])

          true ->
            {st, open?}
        end
      end)

    statements
    |> Enum.reverse()
    |> Enum.map(fn s ->
      if String.ends_with?(String.trim_trailing(s), term), do: s, else: String.trim_trailing(s, "\n") <> term
    end)
  end

  # A clause text starts a statement or goes on the open one (the head of
  # the reversed list).
  defp add_text(st, open?, new?, text) do
    if new? or not open?, do: {[text | st], true}, else: {[hd(st) <> text | tl(st)], true}
  end

  defp clause_items(clause, src_rows, obj_row, params) do
    case clause["group_by"] do
      gb when gb in [nil, ""] ->
        for r <- src_rows, do: fmt(clause["template"], lookup(clause, r, obj_row, params, %{}))

      gb ->
        # The groups keep the order of their first row.
        src_rows
        |> Enum.reduce([], fn r, groups ->
          k = if gb == "*", do: "*", else: Map.get(r, gb)

          case List.keyfind(groups, k, 0) do
            nil -> groups ++ [{k, [r]}]
            {^k, rs} -> List.keyreplace(groups, k, 0, {k, rs ++ [r]})
          end
        end)
        |> Enum.map(fn {_k, grp} ->
          extra =
            Map.new(clause["lists"] || %{}, fn {list_name, f} ->
              {list_name,
               Enum.map_join(grp, ", ", fn r ->
                 v = Map.get(r, f)
                 if v == nil, do: fail("DDL list field #{inspect(f)} is NULL")
                 quote_ident(v)
               end)}
            end)

          fmt(clause["template"], lookup(clause, hd(grp), obj_row, params, extra))
        end)
    end
  end
end
