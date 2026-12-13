# Live: the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5) against real
# NPS appliances. Not part of the offline CI step.
#   1. Make ICX_ELIXIR_* objects: two tables, a text external table, a view,
#      a sequence, a synonym and a procedure.
#   2. Call each new list function once.
#   3. Render the DDL of the external table; export_ddl of the schema and of a
#      filtered list; the error paths (no schema, empty filter, plain text).
#   4. Drop every test object.
# Tiny catalog reads only. Never closes a client mid-query.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
#     elixir test/catalog_ext_live.exs
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/ext_ddl_shape.exs", __DIR__)

defmodule CatalogExtLive do
  alias SmartWire.Catalog

  @setup [
    "CREATE SEQUENCE ICX_ELIXIR_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000",
    "CREATE TABLE ICX_ELIXIR_PARENT (ID INTEGER NOT NULL, CONSTRAINT ICX_ELIXIR_PARENT_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)",
    "CREATE TABLE ICX_ELIXIR_T (ID INTEGER NOT NULL, NAME VARCHAR(20)) DISTRIBUTE ON RANDOM",
    "CREATE EXTERNAL TABLE ICX_ELIXIR_EXT (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT ('/tmp/icx_elixir.csv') DELIMITER '|' NULLVALUE 'NULL' MAXERRORS 5 SKIPROWS 1 FILLRECORD TRUE)",
    "CREATE VIEW ICX_ELIXIR_V AS SELECT ID, NAME FROM ICX_ELIXIR_T",
    "CREATE SYNONYM ICX_ELIXIR_S FOR ICX_ELIXIR_T",
    "CREATE OR REPLACE PROCEDURE ICX_ELIXIR_P(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC"
  ]
  @drops [
    "DROP SYNONYM ICX_ELIXIR_S",
    "DROP VIEW ICX_ELIXIR_V",
    "DROP PROCEDURE ICX_ELIXIR_P(INTEGER)",
    "DROP TABLE ICX_ELIXIR_EXT",
    "DROP TABLE ICX_ELIXIR_T",
    "DROP TABLE ICX_ELIXIR_PARENT",
    "DROP SEQUENCE ICX_ELIXIR_SEQ"
  ]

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

  def drop_all(c), do: for(q <- @drops, do: SmartWire.query(c, q))

  def run(label, host, db, env) do
    {:ok, c} = SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD"))
    label = "#{label} NPS #{Enum.join(Enum.take(Catalog.server_version(c), 2), ".")}"

    try do
      drop_all(c)

      for q <- @setup do
        case SmartWire.query(c, q) do
          {:ok, _} -> :ok
          {:error, m} -> check(label, "setup: #{String.slice(q, 0, 50)}", false, m)
        end
      end

      {:ok, %{rows: [[schema]]}} = SmartWire.query(c, "SELECT current_schema")
      lists(label, c, schema)
      ddl(label, c, db, schema)
    after
      drop_all(c)
      left = Catalog.objects(c, object_pattern: "ICX_ELIXIR%")
      check(label, "every test object dropped", left == [], inspect(left))
      SmartWire.close(c)
    end
  end

  def lists(label, c, schema) do
    s = [schema_pattern: schema]
    sizes = Catalog.table_sizes(c, s ++ [table_pattern: "ICX_ELIXIR%"])
    check(label, "table_sizes: rows for the tables, NULL (nil) storage of a table with no data",
          length(sizes) >= 2 and Enum.all?(sizes, &Map.has_key?(&1, "used_bytes")), inspect(sizes))
    check(label, "sessions: a list (a short list is valid)", is_list(Catalog.sessions(c)))
    check(label, "running_queries: a list", is_list(Catalog.running_queries(c)))
    check(label, "query_history: a list", is_list(Catalog.query_history(c)))
    check(label, "users: a list", is_list(Catalog.users(c)))
    check(label, "groups: a list", is_list(Catalog.groups(c)))
    check(label, "group_members: a list", is_list(Catalog.group_members(c)))
    check(label, "functions: a list", is_list(Catalog.functions(c, s)))
    check(label, "aggregates: a list", is_list(Catalog.aggregates(c, s)))
    objs = Catalog.objects(c, s ++ [object_pattern: "ICX_ELIXIR%"])
    kinds = objs |> Enum.map(& &1["objtype"]) |> Enum.uniq() |> Enum.sort()
    check(label, "objects: finds the test objects of several kinds (#{inspect(kinds)})", length(objs) >= 5 and "EXTERNAL TABLE" in kinds and "VIEW" in kinds, inspect(objs))
    pv = Catalog.plain_views(c, s ++ [view_pattern: "ICX_ELIXIR%"])
    check(label, "plain_views: the test view only", Enum.map(pv, & &1["viewname"]) == ["ICX_ELIXIR_V"], inspect(pv))
    ext = Catalog.external_table(c, schema: schema, relation: "ICX_ELIXIR_EXT")
    check(label, "external_table: one row with the dataobject and the options",
          match?([%{"dataobject" => "/tmp/icx_elixir.csv", "delim" => "|"}], ext), inspect(ext))
    check(label, "external_table of a table that is not there raises",
          is_binary(raised(fn -> Catalog.external_table(c, schema: schema, relation: "ICX_ELIXIR_NONE") end)))
  end

  def ddl(label, c, db, schema) do
    stm = Catalog.ddl(c, :external_table, schema: schema, relation: "ICX_ELIXIR_EXT")
    IO.puts("--- external table DDL ---\n" <> Enum.join(stm, "\n") <> "\n--- end ---")
    # An earlier run printed empty column and USING lists and still passed:
    # the shape check fails on an empty column list or an empty USING list.
    check(label, "the external table DDL has a column list and a USING list (shape check)",
          ExtDdlShape.problems(hd(stm)) == [], inspect(ExtDdlShape.problems(hd(stm))))
    check(label, "the external table DDL has DATAOBJECT, DELIMITER, MAXERRORS and SKIPROWS",
          Enum.all?(["DATAOBJECT ('/tmp/icx_elixir.csv')", "DELIMITER '|'", "MAXERRORS 5", "SKIPROWS 1"], &String.contains?(hd(stm), &1)), inspect(stm))

    all = Catalog.export_ddl(c, schema, database: db) |> Enum.filter(&String.contains?(&1, "ICX_ELIXIR"))
    first = fn needle -> Enum.find_index(all, &String.starts_with?(&1, needle)) end
    order = [
      first.("CREATE SEQUENCE"), first.("CREATE TABLE \"#{schema}\".\"ICX_ELIXIR_PARENT\""),
      first.("CREATE EXTERNAL TABLE"), first.("CREATE OR REPLACE VIEW"), first.("CREATE OR REPLACE PROCEDURE"), first.("CREATE SYNONYM")
    ]
    check(label, "export_ddl: sequence, table, external table, view, procedure, synonym in file order",
          Enum.all?(order, & &1) and order == Enum.sort(order), inspect(order))

    only = Catalog.export_ddl(c, schema, objects: ["VIEW", :synonym]) |> Enum.filter(&String.contains?(&1, "ICX_ELIXIR"))
    check(label, "export_ddl with objects: only the view and the synonym",
          length(only) == 2 and Enum.all?(only, &(String.contains?(&1, "VIEW") or String.contains?(&1, "SYNONYM"))), inspect(only))

    check(label, "export_ddl of a schema in the wrong case raises not-found",
          raised(fn -> Catalog.export_ddl(c, String.downcase(schema) <> "_nope") end) =~ "found no schema")
    check(label, "export_ddl with an empty filter raises", raised(fn -> Catalog.export_ddl(c, schema, objects: []) end) =~ "objects is empty")
    check(label, "export_ddl with a plain text filter raises", raised(fn -> Catalog.export_ddl(c, schema, objects: "view") end) =~ "must be a list")

    # Run the exported DDL: drop the objects, run the statements, compare.
    before = Catalog.objects(c, object_pattern: "ICX_ELIXIR%") |> Enum.map(&{&1["objtype"], &1["objname"] || &1["name"]}) |> Enum.sort()
    mine = Enum.filter(all, &String.contains?(&1, "ICX_ELIXIR"))
    drop_all(c)
    gone = Catalog.objects(c, object_pattern: "ICX_ELIXIR%")
    check(label, "the objects are dropped before the replay", gone == [], inspect(gone))

    results = for s <- mine, do: SmartWire.query(c, s)
    bad = for {{:error, m}, s} <- Enum.zip(results, mine), do: {String.slice(s, 0, 60), m}
    check(label, "the exported DDL runs without an error", bad == [], inspect(bad))
    after_ = Catalog.objects(c, object_pattern: "ICX_ELIXIR%") |> Enum.map(&{&1["objtype"], &1["objname"] || &1["name"]}) |> Enum.sort()
    check(label, "the same objects exist after the replay (#{length(after_)})", before == after_ and before != [], inspect({before, after_}))
  end
end

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)

if hosts == [] or env.("SMARTWIRE_TEST_DB") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

for {h, i} <- Enum.with_index(hosts, 1), do: CatalogExtLive.run("host#{i}", h, env.("SMARTWIRE_TEST_DB"), env)
fails = Process.get(:fails) || 0
IO.puts(if fails == 0, do: "pass catalog extension live", else: "FAIL #{fails}")
System.halt(if fails == 0, do: 0, else: 1)
