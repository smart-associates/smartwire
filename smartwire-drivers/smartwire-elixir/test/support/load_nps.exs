# A loopback fake NPS appliance for the bulk-load tests (CATALOG-AND-LOAD.md
# section 7), on top of ScriptedNps. It keeps tables and a transaction, and
# it answers the catalog queries of the load (version, identifier_case,
# CURRENT_SCHEMA, columns) and the external-table INSERT:
#   - it sends the 'l' request with the file of the SQL text (or the file of
#     the option :ask_file), reads the client blocks, checks each record by
#     the column types (an integer column takes only digits), and answers
#     with an 'e' log frame (.nzlog with the "Found bad records" lines) and
#     "INSERT 0 n";
#   - when the bad rows reach MAXERRORS (> 0) it sends 'x', 'e', 'E', 'Z'
#     (the PARSER ABORT order of the live server).
# Options (LoadNps.set/2): :ask_file, :log_dir (send the log to another
# directory), :unload (send an unload request first), :tag (another command
# tag), :ignore_maxerrors, :no_read (answer with no 'l' request), :error_after
# ({text, bad_rows}: after the file an 'e' frame with that many bad rows and
# the error text), :wait_cancel (after the file wait for the cancel, then
# send the log frame and the error), :fail_sql (a regex: that statement
# gets an error), :identifier_case.
Code.require_file("scripted_nps.exs", __DIR__)

defmodule LoadNps do
  import ScriptedNps

  def start_load(opts \\ []) do
    {:ok, ag} = Agent.start(fn -> %{tables: %{}, snap: nil, failed: false, files: [], inserts: [], opts: Map.new(opts)} end)
    {port, st} = ScriptedNps.start(fn _ -> {:send, ""} end)
    ScriptedNps.script(st, fn sql -> answer(ag, st, sql) end)
    {port, st, ag}
  end

  def set(ag, kv), do: Agent.update(ag, &%{&1 | opts: Map.merge(&1.opts, Map.new(kv))})
  def tables(ag), do: Agent.get(ag, & &1.tables)
  def files(ag), do: Agent.get(ag, &Enum.reverse(&1.files))
  def inserts(ag), do: Agent.get(ag, &Enum.reverse(&1.inserts))
  def put_table(ag, key, cols, kind \\ "TABLE"), do: Agent.update(ag, &put_in(&1, [:tables, key], %{cols: cols, rows: [], kind: kind}))
  def modes(ag), do: Agent.get(ag, &Map.get(&1, :modes))
  def dir_at_log(ag), do: Agent.get(ag, &Map.get(&1, :dir_at_log))
  def rows(ag, key), do: Agent.get(ag, &get_in(&1, [:tables, key, :rows]))

  # A result with text columns.
  def result(names, rows) do
    t = msg("T", <<length(names)::16>> <> Enum.map_join(names, &(&1 <> <<0, 25::signed-32, -1::16, -1::signed-32, 0>>)))
    d = Enum.map_join(rows, fn r -> msg("D", row_bytes(r)) end)
    msg("P", "") <> t <> d <> ctag("SELECT")
  end

  defp row_bytes(r) do
    n = length(r)
    bits = for {v, i} <- Enum.with_index(r), v != nil, reduce: 0, do: (acc -> Bitwise.bor(acc, Bitwise.bsl(1, 8 * div(n + 7, 8) - 1 - i)))
    bm = <<bits::size(8 * div(n + 7, 8))>>
    bm <> Enum.map_join(r, fn v -> if v == nil, do: "", else: <<byte_size(v) + 4::signed-32>> <> v end)
  end

  defp opt(ag, k), do: Agent.get(ag, &Map.get(&1.opts, k))

  defp answer(ag, st, sql) do
    up = String.upcase(sql)
    fail = opt(ag, :fail_sql)

    cond do
      fail && Regex.match?(fail, sql) ->
        Agent.update(ag, &if(&1.snap, do: %{&1 | failed: true}, else: &1))
        {:send, err("injected failure")}

      sql == "SELECT version() AS version" ->
        {:send, result(["VERSION"], [["Release 11.2.1.10 [Build 1]"]])}

      up == "SELECT IDENTIFIER_CASE" ->
        {:send, result(["IDENTIFIER_CASE"], [[opt(ag, :identifier_case) || "UPPERCASE"]])}

      up == "SELECT CURRENT_SCHEMA" ->
        {:send, result(["CURRENT_SCHEMA"], [["ADMIN"]])}

      up in ["BEGIN"] ->
        Agent.update(ag, &%{&1 | snap: &1.tables, failed: false})
        {:send, ctag("BEGIN")}

      up in ["COMMIT"] ->
        failed = Agent.get_and_update(ag, &{&1.failed, if(&1.failed, do: %{&1 | tables: &1.snap}, else: &1) |> Map.merge(%{snap: nil, failed: false})})
        {:send, ctag(if failed, do: "ROLLBACK", else: "COMMIT")}

      up in ["ROLLBACK"] ->
        Agent.update(ag, &%{&1 | tables: &1.snap || &1.tables, snap: nil, failed: false})
        {:send, ctag("ROLLBACK")}

      String.contains?(sql, "FROM _v_relation_column") or String.contains?(sql, "_v_relation_column") ->
        columns_answer(ag, sql)

      String.starts_with?(up, "CREATE TABLE") ->
        [_, s, t, body] = Regex.run(~r/\ACREATE TABLE "((?:[^"]|"")*)"\."((?:[^"]|"")*)" \((.*)\) DISTRIBUTE ON RANDOM\z/s, sql)
        cols = for [_, n, ty] <- Regex.scan(~r/"((?:[^"]|"")*)" ([A-Z][A-Z0-9 (),]*?)(?:, (?=")|$)/, body), do: {un(n), ty}
        put_table(ag, {un(s), un(t)}, cols)
        {:send, ctag("CREATE TABLE")}

      String.starts_with?(up, "DROP TABLE") ->
        [_, s, t] = Regex.run(~r/\ADROP TABLE "((?:[^"]|"")*)"\."((?:[^"]|"")*)"\z/, sql)
        Agent.update(ag, &%{&1 | tables: Map.delete(&1.tables, {un(s), un(t)})})
        {:send, ctag("DROP TABLE")}

      String.starts_with?(up, "INSERT INTO") and String.contains?(up, "EXTERNAL") ->
        Agent.update(ag, &%{&1 | inserts: [sql | &1.inserts]})
        insert(ag, st, sql)

      true ->
        {:send, ScriptedNps.select1("1")}
    end
  end

  defp un(n), do: String.replace(n, "\"\"", "\"")

  defp columns_answer(ag, sql) do
    [_, s] = Regex.run(~r/schema = '((?:[^']|'')*)'/, sql)
    [_, t] = Regex.run(~r/name = '((?:[^']|'')*)'/, sql)
    key = {String.replace(s, "''", "'"), String.replace(t, "''", "'")}
    names = ~w(DATABASE SCHEMA RELATION RELATION_TYPE ATTNUM ATTNAME FORMAT_TYPE ATTNOTNULL COLDEFAULT DESCRIPTION ATTTYPID ATTCOLLENG)

    rows =
      case Map.get(tables(ag), key) do
        nil -> []
        tb -> for {{n, ty}, i} <- Enum.with_index(tb.cols, 1), do: ["DB", elem(key, 0), elem(key, 1), tb.kind, "#{i}", n, ty, "f", nil, nil, "23", "4"]
      end

    {:send, result(names, rows)}
  end

  defp insert(ag, st, sql) do
    [_, s, t] = Regex.run(~r/\AINSERT INTO "((?:[^"]|"")*)"\."((?:[^"]|"")*)"/, sql)
    key = {un(s), un(t)}
    [_, file] = Regex.run(~r/EXTERNAL '((?:[^']|'')*)'/, sql)
    file = String.replace(file, "''", "'")
    [_, logdir] = Regex.run(~r/LOGDIR '((?:[^']|'')*)'/, sql)
    logdir = String.replace(logdir, "''", "'")
    [_, maxerr] = Regex.run(~r/MAXERRORS ([0-9]+)/, sql)
    maxerr = String.to_integer(maxerr)
    [_, ext] = Regex.run(~r/EXTERNAL '(?:[^']|'')*' \((.*?)\) USING/s, sql)
    types = for [_, ty] <- Regex.scan(~r/"(?:[^"]|"")*" ([A-Z][A-Z0-9 (),]*?)(?:, (?=")|$)/, ext), do: ty
    o = Agent.get(ag, & &1.opts)

    if o[:no_read] do
      {:send, ctag(o[:tag] || "INSERT 0 3")}
    else
      ask = o[:ask_file] || file

      {:exchange, unload_req(o) <> <<?l, 0::32, 0::32>> <> ask <> <<0, 1::32, 0::32, 8192::32>>,
       fn sock ->
         try do
           exchange(ag, st, sock, o, key, file, logdir, maxerr, types)
         rescue
           e -> IO.puts("LoadNps exchange crashed: " <> Exception.format(:error, e, __STACKTRACE__))
         end
       end}
    end
  end

  defp exchange(ag, st, sock, o, key, file, logdir, maxerr, types) do
         # The mode of the load file and of its directory while the load runs.
         Agent.update(ag, &Map.put(&1, :modes, {File.stat(file), File.stat(logdir)}))
         if o[:unload], do: unload_rest(sock)
         {:ok, <<1::signed-32>>} = :gen_tcp.recv(sock, 4, 5_000)

         case read_blocks(sock, []) do
           {:error_frame} ->
             :gen_tcp.send(sock, "x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>> <> err("Transaction rolled back by client") <> z())

           {:ok, data} ->
             Agent.update(ag, &%{&1 | files: [data | &1.files]})
             records = if data == "", do: [], else: String.split(String.trim_trailing(data, "\n"), ~r/(?<!\\)\n/)
             # (the test data has no escaped LF at a record end)
             bad = for {r, i} <- Enum.with_index(records, 1), why = bad_why(r, types), do: {i, why}
             dir = o[:log_dir] || logdir
             log = "Found bad records\n\n" <> Enum.map_join(bad, "", fn {i, {col, ty, why}} -> "     #{i}: #{i}(1) [#{col}, #{ty}] #{why}\n" end)
             logf = log_frame(dir, "ICX", 1, log) <> log_frame(dir, "ICX", 2, "raw bad rows\n")

             cond do
               o[:wait_cancel] ->
                 wait_cancel(st, 50)
                 # CANCEL CLEANUP: the work directory must still be there now.
                 Agent.update(ag, &Map.put(&1, :dir_at_log, File.dir?(logdir)))
                 :gen_tcp.send(sock, log_frame(dir, "ICX", 1, "Found bad records\n\n     1: 1(1) [1, INT8] bad\n") <> err("Query was cancelled.") <> z())

               o[:error_after] ->
                 {text, nbad} = o[:error_after]
                 l = "Found bad records\n\n" <> Enum.map_join(1..nbad//1, "", fn i -> "     #{i}: #{i}(1) [1, INT8] bad integer, \"x#{i}\"\n" end)
                 :gen_tcp.send(sock, log_frame(dir, "ICX", 1, l) <> err(text) <> z())

               maxerr > 0 and length(bad) >= maxerr and o[:ignore_maxerrors] != true ->
                 Agent.update(ag, &if(&1.snap, do: %{&1 | failed: true}, else: &1))
                 :gen_tcp.send(sock, "x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>> <> logf <>
                                       err("External Table : count of bad input rows reached maxerrors limit") <> z())

               true ->
                 good = for {r, i} <- Enum.with_index(records, 1), not List.keymember?(bad, i, 0), do: r
                 Agent.update(ag, fn a -> update_in(a, [:tables, key], &(&1 && %{&1 | rows: &1.rows ++ good})) end)
                 :gen_tcp.send(sock, logf <> ctag(o[:tag] || "INSERT 0 #{length(good)}") <> z())
             end
         end
  end

  defp wait_cancel(_st, 0), do: :timeout
  defp wait_cancel(st, n) do
    if "CANCEL" in ScriptedNps.seen(st), do: :ok, else: (Process.sleep(100); wait_cancel(st, n - 1))
  end

  defp unload_req(%{unload: path}) when is_binary(path),
    do: "u" <> <<0xFF, 0xFF, 0xFF, 0xFF>> <> :binary.copy(<<0>>, 26) <> <<byte_size(path)::32>> <> path <>
          "U" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>> <> <<1::32, 5::32>> <> "STOLE" <> <<3::32>>

  defp unload_req(_), do: ""

  defp unload_rest(sock), do: {:ok, <<0::32>>} = :gen_tcp.recv(sock, 4, 5_000)

  def log_frame(dir, name, type, text) do
    "e" <> <<0xFF, 0xFF, 0xFF, 0xFF, byte_size(dir)::32>> <> dir <> name <> <<0, type::32, byte_size(text)::32>> <> text <> <<0::32>>
  end

  defp read_blocks(sock, acc) do
    {:ok, <<status::signed-32>>} = :gen_tcp.recv(sock, 4, 5_000)

    case status do
      1 ->
        {:ok, <<n::signed-32>>} = :gen_tcp.recv(sock, 4, 5_000)
        {:ok, data} = if n > 0, do: :gen_tcp.recv(sock, n, 5_000), else: {:ok, ""}
        read_blocks(sock, [acc, data])

      3 ->
        {:ok, IO.iodata_to_binary(acc)}

      2 ->
        {:ok, _} = :gen_tcp.recv(sock, 8, 5_000)
        {:error_frame}
    end
  end

  # The fields of one record: '|' delimiter, '\' escape, \N is NULL.
  def fields(record) do
    {fs, cur, _} =
      record
      |> String.codepoints()
      |> Enum.reduce({[], [], false}, fn
        c, {fs, cur, true} -> {fs, [c | cur], false}
        "\\", {fs, cur, false} -> {fs, ["\\" | cur], true}
        "|", {fs, cur, false} -> {[cur | fs], [], false}
        c, {fs, cur, false} -> {fs, [c | cur], false}
      end)

    [cur | fs]
    |> Enum.reverse()
    |> Enum.map(fn f ->
      raw = f |> Enum.reverse() |> Enum.join()
      if raw == "\\N", do: nil, else: Regex.replace(~r/\\(.)/s, raw, "\\1")
    end)
  end

  defp bad_why(record, types) do
    fs = fields(record)

    Enum.zip(fs, types)
    |> Enum.with_index(1)
    |> Enum.find_value(fn {{v, ty}, i} ->
      cond do
        v == nil -> nil
        # A letters-only value comes back unquoted inside the reason (SERVER
        # REASON CLASS v2): no prefix of the reason is safe to show.
        ty in ["BIGINT", "INTEGER", "INT8", "INT4"] and Regex.match?(~r/\A[A-Za-z]+\z/, v) -> {i, "INT8", "Bad numeric value #{v} in column #{i}"}
        ty in ["BIGINT", "INTEGER", "INT8", "INT4"] and not Regex.match?(~r/\A-?[0-9]+\z/, v) -> {i, "INT8", "bad integer, \"#{v}\""}
        ty == "DATE" and not match?({:ok, _}, Date.from_iso8601(v)) -> {i, "DATE", "month greater than 12, \"#{v}\""}
        true -> nil
      end
    end)
  end
end
