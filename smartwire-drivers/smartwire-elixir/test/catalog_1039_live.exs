# Live #1039: the catalog API and the DDL reconstruction against real NPS
# appliances.
#   1. Make the test objects (names I1039_*): tables with keys, DISTRIBUTE ON
#      and ORGANIZE ON, NOT NULL and DEFAULT, a RANDOM table, views, a
#      procedure, a sequence, a synonym, and quoted names.
#   2. Run each catalog function and check its rows against the objects.
#   3. Give the DDL of each object, drop the objects, run the DDL, and
#      compare the catalog rows before and after.
#   4. Drop every test object.
# Small catalog reads only. Never closes a client mid-query.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
#     elixir test/catalog_1039_live.exs
# SMARTWIRE_TEST_DDL_OUT=<file prefix> also writes the DDL of each host to
# <prefix>.<n>.txt, for a comparison with the reference reader.
Code.require_file("../lib/smart_wire.ex", __DIR__)

defmodule Catalog1039Live do
  alias SmartWire.Catalog

  @setup [
    "CREATE TABLE I1039_PARENT (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL," <>
      " CONSTRAINT I1039_PARENT_PK PRIMARY KEY (ID), CONSTRAINT I1039_PARENT_UQ UNIQUE (CODE)) DISTRIBUTE ON (ID)",
    "CREATE TABLE I1039_T (ID INTEGER NOT NULL, CUST VARCHAR(20) NOT NULL DEFAULT 'x'," <>
      " AMT NUMERIC(12,3) DEFAULT 0, CREATED TIMESTAMP DEFAULT NOW(), PID INTEGER," <>
      " NOTE NATIONAL CHARACTER VARYING(30), CONSTRAINT I1039_T_PK PRIMARY KEY (ID, CUST)," <>
      " CONSTRAINT I1039_T_UQ UNIQUE (AMT, CREATED), CONSTRAINT I1039_T_FK FOREIGN KEY (PID)" <>
      " REFERENCES I1039_PARENT (ID) ON DELETE CASCADE) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (CREATED, AMT)",
    "CREATE TABLE I1039_R (X INTEGER) DISTRIBUTE ON RANDOM",
    ~s|CREATE TABLE "I1039_Mixed" ("select" INTEGER NOT NULL, "Col Q-x" VARCHAR(20) NOT NULL, "lower_c" INTEGER,| <>
      ~s| CONSTRAINT "i1039_mixed_fk" FOREIGN KEY ("select", "Col Q-x") REFERENCES I1039_T (ID, CUST))| <>
      ~s| DISTRIBUTE ON ("Col Q-x") ORGANIZE ON ("lower_c")|,
    ~s|CREATE TABLE "I1039 Q-T" ("A b" INTEGER) DISTRIBUTE ON RANDOM|,
    ~s|CREATE VIEW "I1039_vMixed" AS SELECT "select", "Col Q-x" FROM "I1039_Mixed"|,
    "CREATE SYNONYM I1039_S FOR I1039_T",
    "COMMENT ON TABLE I1039_T IS 'issue 1039 table'",
    "COMMENT ON COLUMN I1039_T.CUST IS 'customer''s name'",
    "CREATE VIEW I1039_V AS SELECT ID, CUST FROM I1039_T WHERE AMT > 0",
    "COMMENT ON VIEW I1039_V IS 'issue 1039 view'",
    "CREATE SEQUENCE I1039_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE",
    "CREATE OR REPLACE PROCEDURE I1039_P(INTEGER, VARCHAR(20)) RETURNS INTEGER EXECUTE AS CALLER" <>
      " LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC",
    "COMMENT ON PROCEDURE I1039_P(INTEGER, VARCHAR(20)) IS 'issue 1039 procedure'"
  ]
  # Dependants first.
  @drops ["DROP SYNONYM I1039_S", "DROP VIEW I1039_V", ~s|DROP VIEW "I1039_vMixed"|,
          "DROP PROCEDURE I1039_P(INTEGER, VARCHAR(20))", "DROP SEQUENCE I1039_SEQ", ~s|DROP TABLE "I1039_Mixed"|,
          ~s|DROP TABLE "I1039 Q-T"|, "DROP TABLE I1039_T", "DROP TABLE I1039_PARENT", "DROP TABLE I1039_R"]
  @tables ["I1039_PARENT", "I1039_R", "I1039_T", "I1039_Mixed", "I1039 Q-T"]
  @args "(INTEGER, CHARACTER VARYING(20))"
  # A re-create changes the object ids. PROCEDURESIGNATURE keeps the name as
  # the CREATE wrote it: the DDL quotes it.
  @volatile ["objid", "createdate", "schemaid", "proceduresignature"]

  def check(label, what, ok?, detail \\ "") do
    IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{label} #{what} #{if ok?, do: "", else: detail}")
    unless ok?, do: Process.put(:fails, (Process.get(:fails) || 0) + 1)
  end

  def raised(fun) do
    try do
      {:no_error, fun.()}
    rescue
      e in SmartWire.Error -> e.message
    end
  end

  def col(rows, f), do: Enum.map(rows, & &1[f])
  def yes?(v), do: String.downcase(to_string(v)) in ["t", "true", "1"]

  def drop_all(c), do: for(q <- @drops, do: SmartWire.query(c, q))

  def snapshot(c, db, schema) do
    s = [database: db, schema: schema]
    calls =
      for(n <- @tables, do: {:table, :relation, n}) ++
        for(k <- [:columns, :distribution_columns, :organize_columns, :primary_key, :unique_keys, :foreign_keys,
                  :referencing_keys], n <- @tables, do: {k, :relation, n}) ++
        [{:columns, :relation, "I1039_V"}, {:view, :view, "I1039_V"}, {:columns, :relation, "I1039_vMixed"},
         {:view, :view, "I1039_vMixed"}, {:synonym, :synonym, "I1039_S"}]

    snap =
      Map.new(calls, fn {key, pname, name} ->
        {{key, name}, Enum.map(Catalog.fetch(c, key, s ++ [{pname, name}]), &Map.drop(&1, @volatile))}
      end)

    snap
    |> Map.put({:procedure_definition, "I1039_P"},
               Enum.map(Catalog.fetch(c, "procedure_definition", s ++ [procedure: "I1039_P", arguments: @args]), &Map.drop(&1, @volatile)))
    |> Map.put({:sequence_attributes, "I1039_SEQ"}, Catalog.fetch(c, "sequence_attributes", s ++ [sequence: "I1039_SEQ"]))
  end

  def run(label, host, db, env, out) do
    {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD"))
    version = Catalog.server_version(c)
    label = "#{label} NPS #{Enum.join(Enum.take(version, 2), ".")}"

    try do
      drop_all(c)

      for q <- @setup do
        case SmartWire.query(c, q) do
          {:ok, _} -> :ok
          {:error, m} -> check(label, "setup: #{String.slice(q, 0, 50)}", false, m)
        end
      end

      {:ok, %{rows: [[schema]]}} = SmartWire.query(c, "SELECT current_schema")
      queries(label, c, db, schema)
      quoted(label, c, db, schema)
      round_trip(label, c, db, schema, out)
    after
      drop_all(c)
      left = Catalog.tables(c, table_pattern: "I1039%") ++ Catalog.views(c, view_pattern: "I1039%") ++
               Catalog.synonyms(c, synonym_pattern: "I1039%") ++ Catalog.sequences(c, sequence_pattern: "I1039%") ++
               Catalog.procedures(c, procedure_pattern: "I1039%")
      check(label, "every test object dropped", left == [], inspect(left))
      SmartWire.close(c)
    end
  end

  def queries(label, c, db, schema) do
    s = [schema: schema]
    t = s ++ [relation: "I1039_T"]

    tests = [
      {"databases", [database_pattern: db], &(col(&1, "database") == [db])},
      {"schemas", [schema_pattern: schema], &(col(&1, "schema") == [schema])},
      {"tables", [schema_pattern: schema, table_pattern: "I1039%"], &(Enum.sort(col(&1, "tablename")) == Enum.sort(@tables))},
      {"table", t, &match?([%{"description" => "issue 1039 table"}], &1)},
      {"views", [schema_pattern: schema, view_pattern: "I1039%"],
       &(Enum.sort(col(&1, "viewname")) == ["I1039_V", "I1039_vMixed"] and
           (for x <- &1, x["viewname"] == "I1039_V", do: x["description"]) == ["issue 1039 view"])},
      {"view", s ++ [view: "I1039_V"], &(match?([_], &1) and hd(&1)["definition"] =~ "I1039_T")},
      {"columns", t,
       &(col(&1, "attname") == ["ID", "CUST", "AMT", "CREATED", "PID", "NOTE"] and
           Enum.map(col(&1, "attnotnull"), fn v -> yes?(v) end) == [true, true, false, false, false, false] and
           Enum.at(&1, 1)["coldefault"] =~ "'x'" and Enum.at(&1, 2)["coldefault"] == "0" and
           Enum.at(&1, 2)["format_type"] == "NUMERIC(12,3)" and Enum.at(&1, 1)["description"] == "customer's name")},
      {"distribution_columns", t, &(col(&1, "attname") == ["CUST", "ID"])},
      {"organize_columns", t, &(col(&1, "attname") == ["CREATED", "AMT"])},
      {"primary_key", t, &(col(&1, "attname") == ["ID", "CUST"] and Enum.uniq(col(&1, "constraintname")) == ["I1039_T_PK"])},
      {"unique_keys", t, &(col(&1, "attname") == ["AMT", "CREATED"])},
      {"foreign_keys", t,
       &(Enum.map(&1, fn x -> {x["attname"], x["pkrelation"], x["pkattname"], x["del_type"]} end) == [{"PID", "I1039_PARENT", "ID", "CASCADE"}])},
      {"referencing_keys", s ++ [relation: "I1039_PARENT"], &(col(&1, "constraintname") == ["I1039_T_FK"])},
      {"procedures", [schema_pattern: schema, procedure_pattern: "I1039%"],
       &(col(&1, "proceduresignature") == ["I1039_P" <> @args] and not yes?(hd(&1)["executedasowner"]))},
      {"procedure_definition", s ++ [procedure: "I1039_P", arguments: @args],
       &(match?([_], &1) and hd(&1)["proceduresource"] =~ "RETURN n + 1;")},
      {"synonyms", [schema_pattern: schema, synonym_pattern: "I1039%"], &(col(&1, "refobjname") == ["I1039_T"])},
      {"synonym", s ++ [synonym: "I1039_S"],
       &(Enum.map(&1, fn x -> {x["refdatabase"], x["refschema"], x["refobjname"]} end) == [{db, schema, "I1039_T"}])},
      {"sequences", [schema_pattern: schema, sequence_pattern: "I1039%"], &(col(&1, "seqname") == ["I1039_SEQ"])},
      {"sequence_attributes", [database: db, schema: schema, sequence: "I1039_SEQ"],
       &(Enum.map(&1, fn x -> {x["data_type"], x["start_with"], x["increment_by"], x["min_value"], x["max_value"], yes?(x["is_cycled"])} end) ==
           [{"BIGINT", "5", "3", "1", "1000", true}])}
    ]

    keys = Catalog.doc()["queries"] |> Enum.map(& &1["key"]) |> Enum.uniq() |> Enum.sort()
    have = Enum.sort(["nps_version" | Enum.map(tests, &elem(&1, 0))])
    check(label, "every key of the file has a live check", keys == have, inspect({keys -- have, have -- keys}))

    for {key, params, ok?} <- tests do
      row = Catalog.query_row(key, Catalog.server_version(c))

      case raised(fn -> Catalog.fetch(c, key, params) end) do
        {:no_error, rows} ->
          # The names of the result columns are the names that the file lists.
          {sql, _} = Catalog.build(row, Map.new(params, fn {k, v} -> {to_string(k), v} end))
          {:ok, raw} = SmartWire.query(c, sql)
          names = Enum.map(raw.columns, fn col -> col |> elem(0) |> String.downcase() end)
          check(label, "#{key}: the values", ok?.(rows), inspect(Enum.take(rows, 4)))
          check(label, "#{key}: the column names of the file", names == row["columns"], inspect(names))

          if row["sql"] =~ "{FROM}" and not Keyword.has_key?(params, :database) do
            same = raised(fn -> Catalog.fetch(c, key, params ++ [database: db]) end)
            check(label, "#{key}: \"db\"..view gives the same rows", same == {:no_error, rows}, inspect(same))
          end

        m ->
          check(label, key, false, m)
      end
    end

    # The named functions call the same queries.
    check(label, "tables/2, columns/2 and keys/2", length(Catalog.tables(c, table_pattern: "I1039%")) == 5 and
            length(Catalog.columns(c, t)) == 6 and length(Catalog.keys(c, t).primary_key) == 2)

    # The cross-database read: this user sees the rows of the test database,
    # by the cross-database view or by the fallback.
    case raised(fn -> Catalog.all_databases(c, "tables", table_pattern: "I1039%") end) do
      {:no_error, r} ->
        mine = for x <- r.rows, x["database"] == db, do: x["tablename"]
        check(label, "all_databases/3 gives the tables of the test database (#{length(r.denied)} databases refused)",
              Enum.sort(mine) == Enum.sort(@tables) and db not in r.denied, inspect(mine))

      m ->
        check(label, "all_databases/3", false, m)
    end
  end

  def quoted(label, c, _db, schema) do
    s = [schema: schema]
    cols = Catalog.columns(c, s ++ [relation: "I1039_Mixed"])
    check(label, "columns of a mixed-case quoted table", col(cols, "attname") == ["select", "Col Q-x", "lower_c"], inspect(cols))
    fk = Catalog.foreign_keys(c, s ++ [relation: "I1039_Mixed"])
    got = Enum.map(fk, &{&1["constraintname"], &1["conseq"], &1["attname"], &1["pkrelation"], &1["pkattname"]})
    check(label, "foreign key of two columns",
          got == [{"i1039_mixed_fk", "1", "select", "I1039_T", "ID"}, {"i1039_mixed_fk", "2", "Col Q-x", "I1039_T", "CUST"}], inspect(got))
    check(label, "DISTRIBUTE ON a quoted column", col(Catalog.distribution_columns(c, s ++ [relation: "I1039_Mixed"]), "attname") == ["Col Q-x"])
    check(label, "table with a space and a hyphen in its name", col(Catalog.table(c, s ++ [relation: "I1039 Q-T"]), "tablename") == ["I1039 Q-T"])
    plain = col(Catalog.tables(c, schema_pattern: schema, table_pattern: "I1039_Q_T"), "tablename")
    lit = col(Catalog.tables(c, schema_pattern: schema, table_pattern: Catalog.like_escape("I1039_Q_T")), "tablename")
    check(label, "like_escape/1: an escaped _ matches only _", plain == ["I1039 Q-T"] and lit == [], inspect({plain, lit}))
    any = col(Catalog.tables(c, schema_pattern: nil, table_pattern: "I1039%", min_objid: nil), "tablename")
    check(label, "nil takes the default", Enum.sort(any) == Enum.sort(@tables), inspect(any))
    m = raised(fn -> Catalog.table(c, s ++ [relation: "I1039_NONE"]) end)
    check(label, "a lookup of a missing table raises", is_binary(m) and m =~ "no such object", inspect(m))
    m = raised(fn -> Catalog.ddl(c, :table, s ++ [relation: "I1039_NONE"]) end)
    check(label, "the DDL of a missing table raises", is_binary(m) and m =~ "no table", inspect(m))
    m = raised(fn -> Catalog.tables(c, database: "I1039_NO_SUCH_DB") end)
    check(label, "a read of a database that does not exist raises, never []", is_binary(m), inspect(m))
    {:ok, r} = SmartWire.query(c, "SELECT 1")
    check(label, "after the errors the connection runs a query", r.rows == [["1"]])
  end

  def round_trip(label, c, db, schema, out) do
    base = [database: db, schema: schema]
    plan =
      for(n <- @tables, do: {:table, base ++ [relation: n]}) ++
        [{:view, base ++ [view: "I1039_V"]}, {:view, base ++ [view: "I1039_vMixed"]},
         {:procedure, base ++ [procedure: "I1039_P", arguments: @args]},
         {:sequence, base ++ [sequence: "I1039_SEQ"]}, {:synonym, base ++ [synonym: "I1039_S"]}]

    before = snapshot(c, db, schema)
    scripts = for {obj, params} <- plan, do: {obj, params, Catalog.ddl(c, obj, params)}
    text = Enum.map_join(scripts, "\n", fn {_, _, st} -> Enum.join(st, "\n") end)
    if out, do: File.write!(out, text <> "\n")
    check(label, "the table DDL has DISTRIBUTE ON, ORGANIZE ON, the keys, DEFAULT and NOT NULL",
          text =~ ~s|DISTRIBUTE ON ("CUST", "ID")| and text =~ ~s|ORGANIZE ON ("CREATED", "AMT")| and
            text =~ ~s|CONSTRAINT "I1039_T_PK" PRIMARY KEY ("ID", "CUST")| and text =~ "DISTRIBUTE ON RANDOM" and
            text =~ ~s|FOREIGN KEY ("PID") REFERENCES| and text =~ "NOT NULL" and text =~ "DEFAULT", text)

    for q <- @drops do
      r = SmartWire.query(c, q)
      check(label, "drop before the re-create: #{q}", match?({:ok, _}, r), inspect(r))
    end

    for {obj, params, stmts} <- scripts do
      r = Enum.find(Enum.map(stmts, &SmartWire.query(c, &1)), &match?({:error, _}, &1))
      check(label, "the DDL of #{obj} #{inspect(elem(List.last(params), 1))} runs (#{length(stmts)} statements)", r == nil, inspect(r))
    end

    after_ = snapshot(c, db, schema)

    for {k, v} <- before do
      check(label, "round trip #{inspect(k)}", after_[k] == v, "before #{inspect(v)} after #{inspect(after_[k])}")
    end
  end
end

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
db = env.("SMARTWIRE_TEST_DB")

if hosts == [] or db == "" or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

Logger.configure(level: :error)

for {host, i} <- Enum.with_index(hosts, 1) do
  out = if env.("SMARTWIRE_TEST_DDL_OUT") != "", do: "#{env.("SMARTWIRE_TEST_DDL_OUT")}.#{i}.txt", else: nil
  Catalog1039Live.run("host#{i}", host, db, env, out)
end

case Process.get(:fails) do
  nil -> IO.puts("LIVE #1039 OK")
  n -> IO.puts("#{n} checks failed"); System.halt(1)
end
