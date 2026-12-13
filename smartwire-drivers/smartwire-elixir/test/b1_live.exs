# Live: batch B1 (names, render hardening, section 6 small API, and the full
# external table DDL) against a real NPS appliance. Not part of the offline CI
# step. Test objects are named ICX_ELIXIR_B1_* and dropped at the end.
#   1. Names: export_ddl of a plain lower-case schema exports it; the quoted
#      lower-case form finds no schema; a plain lower-case name with ß finds
#      the upper-case object; a quoted name keeps its case.
#   2. Render hardening: live catalog rows with one hostile field are refused;
#      nested block comments and the \r line end work on the server.
#   3. transaction/2: commit and rollback; on_connect; command_tag; callproc.
#   4. The FULL external table DDL text is printed and checked (ExtDdlShape).
# Tiny reads only. Never closes a client mid-query.
#
#   SMARTWIRE_TEST_HOSTS="hostA" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... \
#     elixir test/b1_live.exs
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/ext_ddl_shape.exs", __DIR__)

defmodule B1Live do
  alias SmartWire.Catalog

  @setup [
    "CREATE TABLE ICX_ELIXIR_B1_T (ID INTEGER NOT NULL, NAME NVARCHAR(20)) DISTRIBUTE ON RANDOM",
    "CREATE TABLE icx_elixir_b1_straße (id integer) DISTRIBUTE ON RANDOM",
    "CREATE TABLE \"ICX_ELIXIR_B1_Mixed\" (id integer) DISTRIBUTE ON RANDOM",
    "CREATE TABLE ICX_ELIXIR_B1_TX (ID INTEGER) DISTRIBUTE ON RANDOM",
    "CREATE EXTERNAL TABLE ICX_ELIXIR_B1_EXT (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT ('/tmp/icx_elixir_b1.csv') DELIMITER '|' NULLVALUE 'NULL' MAXERRORS 5 SKIPROWS 1 FILLRECORD TRUE)",
    "CREATE OR REPLACE PROCEDURE ICX_ELIXIR_B1_P(INTEGER) RETURNS INTEGER EXECUTE AS CALLER LANGUAGE NZPLSQL AS\nBEGIN_PROC\nDECLARE\n  n ALIAS FOR $1;\nBEGIN\n  RETURN n + 1;\nEND;\nEND_PROC"
  ]
  @drops [
    "DROP VIEW ICX_ELIXIR_B1_VOK",
    "DROP PROCEDURE ICX_ELIXIR_B1_P(INTEGER)",
    "DROP TABLE ICX_ELIXIR_B1_EXT",
    "DROP TABLE ICX_ELIXIR_B1_TX",
    "DROP TABLE \"ICX_ELIXIR_B1_Mixed\"",
    "DROP TABLE ICX_ELIXIR_B1_STRAßE",
    "DROP TABLE ICX_ELIXIR_B1_T"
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

  def opts(host, db, env), do: [host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD")]

  def count(c), do: SmartWire.query!(c, "SELECT COUNT(*) FROM ICX_ELIXIR_B1_TX").rows |> hd() |> hd() |> String.to_integer()

  def run(label, host, db, env) do
    {:ok, c} = SmartWire.connect(opts(host, db, env))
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
      IO.puts("#{label} identifier_case=#{Catalog.identifier_case(c)} current_schema=#{schema}")
      names(label, c, db, schema)
      hardening(label, c, schema)
      api(label, c, host, db, env, schema)
      ext(label, c, schema)
    after
      drop_all(c)
      left = Catalog.objects(c, object_pattern: "ICX_ELIXIR_B1%")
      check(label, "every test object dropped", left == [], inspect(left))
      SmartWire.close(c)
    end
  end

  def names(label, c, db, schema) do
    low = String.downcase(schema)
    mine = fn stm -> Enum.filter(stm, &String.contains?(&1, "ICX_ELIXIR_B1")) end
    plain = export(c, low, []) |> mine.()
    check(label, "export_ddl(conn, #{inspect(low)}) exports #{schema} (#{length(plain)} statements of the test objects)",
          Enum.any?(plain, &String.starts_with?(&1, "CREATE TABLE \"#{schema}\".\"ICX_ELIXIR_B1_T\"")), inspect(plain))
    check(label, "and with database: lower case", mine.(export(c, low, database: String.downcase(db))) == plain)
    m = raised(fn -> Catalog.export_ddl(c, ~s("#{low}")) end)
    check(label, "the quoted '\"#{low}\"' form is not found", is_binary(m) and m =~ "found no schema", inspect(m))

    t = Catalog.tables(c, schema_pattern: low, table_pattern: "icx_elixir_b1_straße")
    check(label, "a plain lower-case name with ß finds the upper-case table (#{inspect(Enum.map(t, & &1["tablename"]))})",
          Enum.map(t, & &1["tablename"]) == ["ICX_ELIXIR_B1_STRAßE"], inspect(t))
    cols = Catalog.columns(c, schema: low, relation: "icx_elixir_b1_straße")
    check(label, "columns/2 of it", Enum.map(cols, & &1["attname"]) == ["ID"], inspect(cols))
    check(label, "its DDL", match?([_ | _], Catalog.ddl(c, :table, schema: low, relation: "icx_elixir_b1_straße")))
    check(label, "ß is not folded to SS: the SS name is not found",
          is_binary(raised(fn -> Catalog.columns(c, schema: low, relation: "icx_elixir_b1_strasse") end)))
    check(label, "a quoted name keeps its case (finds ICX_ELIXIR_B1_Mixed)",
          match?([_ | _], Catalog.columns(c, schema: low, relation: ~s("ICX_ELIXIR_B1_Mixed"))))
    check(label, "the plain lower-case form of it is not found", is_binary(raised(fn -> Catalog.columns(c, schema: low, relation: "icx_elixir_b1_mixed") end)))
    check(label, "keys/2 of a table that is not there raises",
          raised(fn -> Catalog.keys(c, schema: low, relation: "icx_elixir_b1_nope") end) =~ "no such object")
    check(label, "keys/2 of a table with no key gives four empty lists",
          Catalog.keys(c, schema: low, relation: "icx_elixir_b1_t") == %{primary_key: [], unique_keys: [], foreign_keys: [], referencing_keys: []})
  end

  # The test database is shared with other test runs. An export reads every object of the
  # schema, so an object that another run drops while the export runs makes a
  # correct error. Retry such an error a few times; any other error is a failure.
  def export(c, schema, opts, tries \\ 5) do
    Catalog.export_ddl(c, schema, opts)
  rescue
    e in SmartWire.Error ->
      if tries > 1 and e.message =~ "DDL export of" and not (e.message =~ "ICX_ELIXIR_B1") do
        IO.puts("  (export retried: an object of another test run changed: #{String.slice(e.message, 0, 90)})")
        Process.sleep(2000)
        export(c, schema, opts, tries - 1)
      else
        reraise e, __STACKTRACE__
      end
  end

  def hardening(label, c, schema) do
    # The server strips comments from a view and refuses END_PROC inside a
    # body, so no real object holds hostile text. The proof is therefore the
    # real catalog rows (read live, no mock) with ONE field changed to hostile
    # text, as when another user owns the object: the render must refuse it.
    SmartWire.query!(c, "CREATE VIEW ICX_ELIXIR_B1_VOK AS SELECT 'a;b' AS A")
    version = Catalog.server_version(c)
    hostile = fn key, field, value ->
      fn k, p ->
        rows = Catalog.fetch(c, k, p)
        if k == key, do: Enum.map(rows, &Map.put(&1, field, value)), else: rows
      end
    end

    render = fn kind, params, fetch -> raised(fn -> Catalog.render(Catalog.doc(), kind, version, params, fetch) end) end
    t = %{"schema" => schema, "relation" => "ICX_ELIXIR_B1_T"}
    v = %{"schema" => schema, "view" => "ICX_ELIXIR_B1_VOK"}
    plain = fn k, p -> Catalog.fetch(c, k, p) end

    {:no_error, ok} = render.("table", t, plain)
    check(label, "control: the live rows of ICX_ELIXIR_B1_T render (#{length(ok)} statement)", is_list(ok) and length(ok) == 1)
    {:no_error, ok} = render.("view", v, plain)
    check(label, "control: the live view definition 'SELECT 'a;b' AS A;' renders; the ';' in the literal is data", is_list(ok) and Enum.at(ok, 0) =~ "SELECT 'a;b' AS A;", inspect(ok))

    for {what, kind, params, key, field, value, word} <- [
          {"a default '0; DROP TABLE X' (a second statement)", "table", t, "columns", "coldefault", "0; DROP TABLE X", "';'"},
          {"a default that ends in a -- comment", "table", t, "columns", "coldefault", "0 -- x", "comment"},
          {"a default '--c\r; DROP TABLE X' (the \r ends the comment)", "table", t, "columns", "coldefault", "0 --c\r; DROP TABLE X", "';'"},
          {"a default with a nested comment that does not end", "table", t, "columns", "coldefault", "0 /* a /* b */ c", "not complete"},
          {"a type text with a quote that does not end", "table", t, "columns", "format_type", "VARCHAR(5) 'x", "not complete"},
          {"a view definition with a second statement", "view", v, "view", "definition", "SELECT 1; DROP TABLE X;", "';'"}
        ] do
      m = render.(kind, params, hostile.(key, field, value))
      check(label, "the render refuses #{what}", is_binary(m) and m =~ word, inspect(m))
    end

    # A nested comment is one comment on this server (the scanners count the depth).
    r = SmartWire.query(c, "SELECT 1 AS a /* x /* y */ z */, 2 AS b")
    check(label, "the server nests block comments (2 columns)", match?({:ok, %{columns: [_, _]}}, r), inspect(r))
    r = SmartWire.query_params(c, "SELECT 1 AS a --c\r, ? AS b", [5])
    check(label, "a '?' after '--c\r' is bound and the server ends the comment at \r (2 columns)", match?({:ok, %{columns: [_, _], rows: [["1", "5"]]}}, r), inspect(r))
    r = SmartWire.query_params(c, "SELECT 1 AS a /* x /* ? */ ? */, ? AS b", [5])
    check(label, "a '?' inside a nested comment is not bound", match?({:ok, %{columns: [_, _], rows: [["1", "5"]]}}, r), inspect(r))
  end

  def api(label, c, host, db, env, _schema) do
    # transaction/2: commit
    {:ok, :done} = SmartWire.transaction(c, fn c ->
      SmartWire.execute!(c, "INSERT INTO ICX_ELIXIR_B1_TX VALUES (1)")
      SmartWire.execute!(c, "INSERT INTO ICX_ELIXIR_B1_TX VALUES (2)")
      :done
    end)
    check(label, "transaction/2 commit: 2 rows are there", count(c) == 2, inspect(count(c)))
    # rollback on an exception
    e = try do SmartWire.transaction(c, fn c -> SmartWire.execute!(c, "INSERT INTO ICX_ELIXIR_B1_TX VALUES (3)"); raise "boom" end) rescue e -> e end
    check(label, "transaction/2 rollback on an exception: the error goes on and the row is gone", match?(%RuntimeError{message: "boom"}, e) and count(c) == 2, inspect({e, count(c)}))
    # a failed statement that the block caught
    e = try do
      SmartWire.transaction(c, fn c ->
        SmartWire.execute!(c, "INSERT INTO ICX_ELIXIR_B1_TX VALUES (4)")
        {:error, _} = SmartWire.query(c, "SELECT * FROM ICX_ELIXIR_B1_NO_SUCH_TABLE")
        :caught
      end)
    rescue
      e in SmartWire.Error -> e
    end
    check(label, "a caught statement error raises at the end (40000) and nothing is committed",
          match?(%SmartWire.Error{sqlstate: "40000"}, e) and count(c) == 2, inspect({e, count(c)}))
    check(label, "the transaction is idle after it", SmartWire.transaction_status(c) == :idle)
    r = SmartWire.transaction(c, fn c -> SmartWire.query(c, "COMMIT") end)
    check(label, "COMMIT text inside the block is refused", match?({:ok, {:error, m}} when is_binary(m), r) and elem(elem(r, 1), 1) =~ "refused", inspect(r))
    check(label, "and the block rolled back (still 2 rows)", count(c) == 2)

    # command tag
    {:ok, res} = SmartWire.query(c, "INSERT INTO ICX_ELIXIR_B1_TX VALUES (9)")
    check(label, "command_tag of an INSERT is #{inspect(res.command_tag)}", res.command_tag == "INSERT 0 1")
    {:ok, res} = SmartWire.query(c, "SELECT 1")
    check(label, "command_tag of a SELECT is #{inspect(res.command_tag)}", res.command_tag == "SELECT")
    SmartWire.query!(c, "DELETE FROM ICX_ELIXIR_B1_TX WHERE ID = 9")

    # callproc
    {:ok, res} = SmartWire.callproc(c, "ICX_ELIXIR_B1_P", [41])
    check(label, "callproc/3 runs the procedure: #{inspect(res.rows)}", res.rows == [["42"]], inspect(res))
    check(label, "callproc/3 refuses a bad name", match?({:error, _}, SmartWire.callproc(c, "p(); DROP TABLE t", [1])))

    # on_connect
    parent = self()
    {:ok, c2} = SmartWire.connect(opts(host, db, env) ++ [on_connect: fn c2 -> send(parent, {:schema, SmartWire.query!(c2, "SELECT current_schema").rows}) end])
    got = receive do {:schema, r} -> r after 0 -> nil end
    check(label, "on_connect ran a statement after the login (#{inspect(got)})", match?([[_]], got))
    SmartWire.close(c2)
    r = SmartWire.connect(opts(host, db, env) ++ [on_connect: fn c2 -> send(parent, {:conn, c2}); SmartWire.query(c2, "SELECT * FROM ICX_ELIXIR_B1_NO_SUCH_TABLE") end])
    got = receive do {:conn, g} -> g after 0 -> nil end
    check(label, "a failing on_connect returns an error and closes the connection", match?({:error, "on_connect failed: " <> _}, r) and got != nil and not SmartWire.open?(got), inspect(r))
    r = SmartWire.connect(opts(host, db, env) ++ [on_connect: fn c2 -> send(parent, {:conn, c2}); SmartWire.query!(c2, "BEGIN") end])
    got = receive do {:conn, g} -> g after 0 -> nil end
    check(label, "an on_connect that leaves a transaction open is refused and the connection closed",
          match?({:error, "on_connect left a transaction open" <> _}, r) and got != nil and not SmartWire.open?(got), inspect(r))
  end

  def ext(label, c, schema) do
    stm = Catalog.ddl(c, :external_table, schema: schema, relation: "ICX_ELIXIR_B1_EXT")
    text = hd(stm)
    IO.puts("--- #{label}: external table DDL (full text, #{length(stm)} statement) ---\n" <> Enum.join(stm, "\n") <> "\n--- end ---")
    problems = ExtDdlShape.problems(text)
    check(label, "the external table DDL has a column list and a USING list (shape check)", problems == [], inspect(problems))
    check(label, "it names both columns and the options",
          Enum.all?(["\"ID\" INTEGER", "\"NAME\" CHARACTER VARYING(20)", "DATAOBJECT ('/tmp/icx_elixir_b1.csv')", "DELIMITER '|'", "MAXERRORS 5", "SKIPROWS 1"], &String.contains?(text, &1)), inspect(text))
  end
end

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)

if hosts == [] or env.("SMARTWIRE_TEST_DB") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

for {h, i} <- Enum.with_index(hosts, 1), do: B1Live.run("host#{i}", h, env.("SMARTWIRE_TEST_DB"), env)
fails = Process.get(:fails) || 0
IO.puts(if fails == 0, do: "pass b1 live", else: "FAIL #{fails}")
System.halt(if fails == 0, do: 0, else: 1)
