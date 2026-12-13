# Test for #237 (the #153 defect class): statements after an error in a
# transaction, empty SQL, and multi-statement SQL.
#
# NPS sends ReadyForQuery ('Z') with no transaction-status byte. After an error
# inside a transaction it answers every statement with a notice and the tag
# "*ABORT STATE*" and no error, and it answers COMMIT with the tag "COMMIT"
# while it rolls back. The driver must keep the transaction state itself.
# An empty or blank SQL text gets 'I' (length 1, a NUL body) and then 'Z'.
#
# Offline: a loopback fake appliance answers like live NPS 7.2 and 11.2.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

defmodule FakeNps237 do
  # #889: a path inside a fresh temporary directory that is never created, so
  # no other process on a shared host can have a file there.
  @missing Path.join([System.tmp_dir!(), "sw237-" <> Base.encode16(:crypto.strong_rand_bytes(8)), "x.dat"])
  def missing, do: @missing
  def msg(t, body \\ ""), do: t <> <<0xFF, 0xFF, 0xFF, 0xFF, byte_size(body)::32>> <> body
  def ctag(t), do: msg("C", t <> <<0>>)

  def select1(name, value) do
    msg("P", "") <>
      msg("T", <<1::16>> <> name <> <<0, 23::signed-32, 4::16, -1::signed-32, 0>>) <>
      msg("D", <<0x80, byte_size(value) + 4::signed-32>> <> value) <> ctag("SELECT")
  end

  # 'u' with its marker, 10 + 16 header bytes, and the file name
  def unload_start(path),
    do: "u" <> <<0xFF, 0xFF, 0xFF, 0xFF>> <> :binary.copy(<<0>>, 26) <> <<byte_size(path)::signed-32>> <> path

  def notice(t), do: msg("N", "NOTICE:  " <> t <> "\n" <> <<0>>)
  def err(t), do: msg("E", "ERROR:  " <> t <> "\n" <> <<0>>)

  def start do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    {:ok, st} = Agent.start(fn -> %{seen: [], in_tx: false, aborted: false, rows: 0, pending: 0} end)
    spawn(fn -> accept(l, st) end)
    {port, st}
  end

  def seen(st), do: Agent.get(st, &Enum.reverse(&1.seen))
  def clear(st), do: Agent.update(st, &%{&1 | seen: []})

  defp accept(l, st) do
    case :gen_tcp.accept(l, 60_000) do
      {:ok, s} ->
        pid = spawn(fn -> main(s, st) end)
        :gen_tcp.controlling_process(s, pid)
        accept(l, st)

      _ ->
        :ok
    end
  end

  defp main(s, st) do
    {:ok, head} = :gen_tcp.recv(s, 8, 30_000)

    case head do
      <<16::signed-32, 80_877_102::signed-32>> ->
        # CancelRequest: record it, then close (the server's sign that it is applied)
        {:ok, _} = :gen_tcp.recv(s, 8, 5_000)
        Agent.update(st, &%{&1 | seen: ["CANCEL" | &1.seen]})
        :gen_tcp.close(s)

      _ ->
        main_conn(s, st, head)
    end
  end

  defp main_conn(s, st, head) do
    login(s, head)
    :ok = :gen_tcp.send(s, "R" <> <<0::32>> <> msg("K", <<1::signed-32, 2::signed-32>>) <> msg("Z"))
    loop(s, st, "")
  end

  defp login(s, buf) do
    buf = if byte_size(buf) < 4, do: buf <> elem(:gen_tcp.recv(s, 4 - byte_size(buf), 30_000), 1), else: buf
    <<n::32, rest::binary>> = buf
    {:ok, more} = if n - 4 - byte_size(rest) > 0, do: :gen_tcp.recv(s, n - 4 - byte_size(rest), 30_000), else: {:ok, ""}
    <<op::16, _::binary>> = rest <> more
    if op == 1000, do: :ok, else: (:gen_tcp.send(s, "N"); login(s, ""))
  end

  defp loop(s, st, <<0, 0, 0, 0, rest::binary>>), do: loop(s, st, rest)

  defp loop(s, st, buf) do
    case :binary.match(buf, <<0>>) do
      {i, 1} ->
        <<"P", _::binary-size(4), sql::binary-size(i - 5), 0, rest::binary>> = buf
        unless String.starts_with?(sql, "set "), do: Agent.update(st, &%{&1 | seen: [sql | &1.seen]})
        # "xstuck": an 'x' frame and then nothing (the drain cannot reach 'Z')
        out = if sql == "xstuck", do: "x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>>, else: answer(st, sql) <> msg("Z")
        :gen_tcp.send(s, out)
        loop(s, st, rest)

      :nomatch ->
        case :gen_tcp.recv(s, 0, 60_000) do
          {:ok, more} -> loop(s, st, buf <> more)
          _ -> :ok
        end
    end
  end

  # The whole SQL text: an empty or blank text gets 'I'; else one answer per
  # statement, and nothing after the first error (as live NPS).
  defp answer(st, sql) do
    if String.trim(sql) == "" do
      msg("I", <<0>>)
    else
      sql
      |> String.split(";")
      |> Enum.map(&(&1 |> String.replace(~r{/\*.*?\*/|--[^\n]*}s, "") |> String.trim()))
      |> Enum.reject(&(&1 == ""))
      |> stmts(st, "")
    end
  end

  defp stmts([], _st, acc), do: acc

  defp stmts([one | more], st, acc) do
    {out, ok} = stmt(st, String.downcase(one))
    if ok, do: stmts(more, st, acc <> out), else: acc <> out
  end

  defp stmt(st, sql) do
    s = Agent.get(st, & &1)
    set = fn kv -> Agent.update(st, &Map.merge(&1, kv)) end

    cond do
      String.starts_with?(sql, "set ") -> {ctag("SET VARIABLE"), true}
      sql == "emptyi" -> {msg("I", <<0>>), true}
      # 'x' (parser abort) with its marker and int32, then the E and Z that
      # follow it on the wire: a driver that does not close reads them later
      sql == "xframe" -> {"x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>> <> err("parser abort"), false}
      # 'x', then a frame with a negative length: the drain itself fails
      sql == "xbad" -> {"x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>> <> "N" <> <<0xFF, 0xFF, 0xFF, 0xFF, -5::signed-32>>, false}
      # a row descriptor that says 1 column and has no column: a MatchError
      sql == "badt" -> {msg("T", <<1::16>>) <> ctag("SELECT"), true}
      # 'U' before 'u': the position in the stream is unknown
      sql == "ubefore" -> {"U" <> <<0xFF, 0xFF, 0xFF, 0xFF>> <> ctag("SELECT"), true}
      # 'u' with a negative file-name length: a non-Error exception mid-message
      sql == "ubadlen" -> {"u" <> <<0xFF, 0xFF, 0xFF, 0xFF>> <> :binary.copy(<<0>>, 26) <> <<-5::signed-32>>, true}
      # a frame of an unknown type with a length that cannot be right
      sql == "unknownbad" -> {"q" <> <<0xFF, 0xFF, 0xFF, 0xFF, -1::signed-32>>, true}
      # an unload whose data block stream ends with an error block, then E
      sql == "unloadfail" ->
        {unload_start("/dev/null") <> "U" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32, 2::signed-32, 3::16>> <> "bad" <>
           <<3::16>> <> "obj" <> err("unload failed"), false}
      # (F1) an unload to a file that cannot be opened: the data still streams
      sql == "unloadbad" ->
        {unload_start(@missing) <> "U" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32, 1::signed-32, 3::signed-32>> <>
           "abc" <> <<3::signed-32>> <> ctag("SELECT"), true}
      # a whole frame of an unknown type, then the normal end
      sql == "unknownq" -> {msg("q", "zz") <> ctag("SELECT"), true}
      # a row before its row descriptor, then the normal end
      sql == "dfirst" -> {msg("D", <<0x80, 5::signed-32>> <> "7") <> ctag("SELECT"), true}
      sql == "aborttag" -> {notice("current transaction is aborted") <> ctag("*ABORT STATE*"), true}
      String.starts_with?(sql, "rollback") ->
        set.(%{in_tx: false, aborted: false, pending: 0})
        {ctag("ROLLBACK"), true}
      String.starts_with?(sql, "commit failme") ->
        # the server answers this COMMIT with an error; the transaction stays open
        set.(%{aborted: s.in_tx})
        {err("commit failed"), false}
      String.starts_with?(sql, "commit") ->
        if s.aborted do
          set.(%{in_tx: false, aborted: false, pending: 0})
          {notice("transaction is aborted, COMMIT ignored; now accepting queries") <> ctag("COMMIT"), true}
        else
          set.(%{in_tx: false, rows: s.rows + s.pending, pending: 0})
          {ctag("COMMIT"), true}
        end
      s.aborted -> {notice("current transaction is aborted, queries ignored") <> ctag("*ABORT STATE*"), true}
      sql == "begin" -> set.(%{in_tx: true, aborted: false}); {ctag("BEGIN"), true}
      String.contains?(sql, "nosuch") or String.contains?(sql, "1/0") ->
        set.(%{aborted: s.in_tx})
        {err("relation does not exist"), false}
      String.starts_with?(sql, "insert") ->
        if s.in_tx, do: set.(%{pending: s.pending + 1}), else: set.(%{rows: s.rows + 1})
        {ctag("INSERT 0 1"), true}
      sql == "select count" -> {select1("COUNT", Integer.to_string(s.rows)), true}
      true ->
        # "select 7 as x" -> column X, value 7
        case Regex.run(~r/^select (\d+) as (\w+)$/, sql) do
          [_, v, n] -> {select1(String.upcase(n), v), true}
          _ -> {ctag("SELECT"), true}
        end
    end
  end
end

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end
spawn(fn -> Process.sleep(120_000); IO.puts("FAILED: watchdog"); System.halt(1) end)

{port, st} = FakeNps237.start()
{:ok, c} = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p")
q = fn sql -> SmartWire.query(c, sql) end
val = fn sql -> case q.(sql) do {:ok, %{rows: r}} -> r; e -> e end end
aborted? = fn res -> match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), "25P02") end

# 1. Statements after an error in a transaction fail; COMMIT reports the rollback.
check.(SmartWire.transaction_status(c) == :idle, "status must start :idle")
check.(match?({:ok, _}, q.("begin")), "begin")
check.(SmartWire.transaction_status(c) == :active, "status after begin must be :active")
check.(match?({:error, "ERROR:  relation does not exist"}, q.("select * from sw237_nosuch")), "the bad select must fail")
check.(SmartWire.transaction_status(c) == :failed, "status after the error must be :failed")
FakeNps237.clear(st)
r = q.("insert into t values (1,'a')")
check.(aborted?.(r), "INSERT in a failed transaction must return a 25P02 error, got #{inspect(r)}")
r = q.("select 99 as a")
check.(aborted?.(r), "SELECT in a failed transaction must return a 25P02 error, got #{inspect(r)}")
check.(FakeNps237.seen(st) == [], "the refused statements must not reach the server: #{inspect(FakeNps237.seen(st))}")
r = SmartWire.execute(c, "insert into t values (2,'b')")
check.(aborted?.(r), "execute/2 in a failed transaction must return a 25P02 error, got #{inspect(r)}")
r = q.("commit")
check.(match?({:error, _}, r) and String.contains?(elem(r, 1), "rolled back, not committed") and
         String.contains?(elem(r, 1), "40000"),
       "COMMIT of a failed transaction must return an error, got #{inspect(r)}")
check.(FakeNps237.seen(st) == ["ROLLBACK"], "the driver must send ROLLBACK in place of COMMIT: #{inspect(FakeNps237.seen(st))}")
check.(SmartWire.transaction_status(c) == :idle, "status after the failed COMMIT must be :idle")
check.(val.("select count") == [["0"]], "no row may be stored")
check.(val.("select 5 as a") == [["5"]], "the connection must work after the failed COMMIT")
IO.puts("ok #237 failed transaction: later statements 25P02, COMMIT returns 40000, nothing stored")

# 2. ROLLBACK (after comments, blanks and ';') ends a failed transaction.
{:ok, _} = q.("begin")
{:error, _} = q.("select 1/0")
check.(match?({:ok, _}, q.("  /* why */ -- note\n ; ROLLBACK")), "ROLLBACK must pass in a failed transaction")
check.(SmartWire.transaction_status(c) == :idle, "status after ROLLBACK must be :idle")
check.(val.("select 6 as a") == [["6"]], "the statement after ROLLBACK must run")
IO.puts("ok #237 ROLLBACK after comments ends a failed transaction")

# 3. BEGIN and an error in ONE call: the state follows the tags in order.
check.(match?({:error, "ERROR:  " <> _}, q.("begin; select 1/0")), "begin; 1/0 must fail")
check.(SmartWire.transaction_status(c) == :failed, "status after 'begin; 1/0' must be :failed")
check.(aborted?.(q.("select 7 as a")), "the next statement must be refused")
{:ok, _} = q.("rollback")
IO.puts("ok #237 'begin; select 1/0' in one call leaves a failed transaction")

# 4. A '*ABORT STATE*' tag is an error even when the driver saw no failure.
r = q.("aborttag")
check.(aborted?.(r), "the tag *ABORT STATE* must be an error, got #{inspect(r)}")
check.(SmartWire.transaction_status(c) == :failed, "status after *ABORT STATE* must be :failed")
{:ok, _} = q.("rollback")
IO.puts("ok #237 the tag *ABORT STATE* reads as an error")

# 5. The server answers COMMIT itself with an error: the driver rolls back.
{:ok, _} = q.("begin")
FakeNps237.clear(st)
r = q.("commit failme")
check.(match?({:error, _}, r) and String.contains?(elem(r, 1), "commit failed"), "COMMIT error expected, got #{inspect(r)}")
check.(FakeNps237.seen(st) == ["commit failme", "ROLLBACK"], "ROLLBACK must follow the failed COMMIT: #{inspect(FakeNps237.seen(st))}")
check.(SmartWire.transaction_status(c) == :idle, "status after the failed COMMIT must be :idle")
IO.puts("ok #237 a COMMIT that the server refused is followed by ROLLBACK")

# 6. Empty and blank SQL: refused, nothing sent, later calls get their own results.
FakeNps237.clear(st)
for blank <- ["", "   ", "\n\t "] do
  r = q.(blank)
  check.(match?({:error, "empty SQL" <> _}, r), "blank SQL #{inspect(blank)} must return an error, got #{inspect(r)}")
end
check.(FakeNps237.seen(st) == [], "blank SQL must not reach the server: #{inspect(FakeNps237.seen(st))}")
check.(val.("select 1 as a") == [["1"]], "after empty SQL: select 1 must return 1")
check.(val.("select 2 as a") == [["2"]], "after empty SQL: select 2 must return 2")
IO.puts("ok #237 empty and blank SQL refused before the send; later results in step")

# 7. An 'I' answer (EmptyQueryResponse) keeps the stream in step.
r = q.("emptyi")
check.(match?({:ok, %{rows: [], columns: []}}, r), "'I' must give an empty result, got #{inspect(r)}")
check.(val.("select 3 as a") == [["3"]], "after 'I': select 3 must return 3")
check.(val.("select 4 as a") == [["4"]], "after 'I': select 4 must return 4")
IO.puts("ok #237 'I' answer read to 'Z'; later results in step")

# 8. Multi-statement SQL: query_multi/2 returns every result in order.
r = SmartWire.query_multi(c, "select 1 as a; select 2 as b")
check.(match?({:ok, [%{columns: [{"A", _}], rows: [["1"]]}, %{columns: [{"B", _}], rows: [["2"]]}]}, r),
       "query_multi must return both results in order, got #{inspect(r)}")
r = SmartWire.query_multi(c, "insert into t values (1,'a'); select 8 as c")
check.(match?({:ok, [%{update_count: 1, rows: []}, %{rows: [["8"]], update_count: -1}]}, r),
       "query_multi must keep each statement's count, got #{inspect(r)}")
r = SmartWire.query_multi(c, "select 1 as a; select 1/0; select 3 as c")
check.(match?({:error, "ERROR:  " <> _}, r), "an error in the middle must return an error, got #{inspect(r)}")
check.(match?({:ok, []}, SmartWire.query_multi(c, ";")), "';' must give no results")
check.(match?({:error, "empty SQL" <> _}, SmartWire.query_multi(c, " ")), "query_multi must refuse blank SQL")
# query/2 keeps its documented rule: the last result with columns.
r = q.("select 1 as a; select 2 as b")
check.(match?({:ok, %{columns: [{"B", _}], rows: [["2"]]}}, r), "query/2 must return the last result with columns, got #{inspect(r)}")
r = q.("select 9 as a; insert into t values (1,'a')")
check.(match?({:ok, %{rows: [["9"]], update_count: 1}}, r), "query/2: rows of the SELECT and the INSERT count, got #{inspect(r)}")
check.(val.("select 5 as a") == [["5"]], "the connection must stay in step")
IO.puts("ok #237 query_multi returns every result in order; an error in the middle is an error")

SmartWire.close(c)

# 9. A failure before 'Z' that is not a cancel. At a message boundary ('x'
# parser abort, a whole frame of an unknown type, a row before its
# descriptor) the driver sends the cancel, drains to 'Z' and keeps the
# connection. Inside a message (a malformed frame) it closes. The next call
# must get its own answer or "connection is closed", NEVER an older answer.
next_ok = fn c, what ->
  for v <- ["1", "2"] do
    r = SmartWire.query(c, "select #{v} as a")
    check.(r == {:error, "connection is closed"} or match?({:ok, %{rows: [[^v]]}}, r),
           "after #{what}: select #{v} must return #{v} or 'connection is closed', got #{inspect(r)}")
  end
end

# (B2 PARSER ABORT, live in the Rust B2 run) An 'x' frame is no longer a
# failure of the driver: the server sends 'e', 'E' and 'Z' after it, so the
# driver reads on to 'Z' with NO cancel and raises the server error.
{:ok, c} = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p")
{:ok, _} = SmartWire.query(c, "begin")
FakeNps237.clear(st)
r = SmartWire.query(c, "xframe")
check.(r == {:error, "ERROR:  parser abort"}, "an 'x' frame: the server error expected, got #{inspect(r)}")
check.("CANCEL" not in FakeNps237.seen(st), "an 'x' frame: no cancel expected: #{inspect(FakeNps237.seen(st))}")
check.(SmartWire.transaction_status(c) == :failed, "an 'x' frame: the open transaction must be :failed")
{:ok, _} = SmartWire.query(c, "rollback")
next_ok.(c, "an 'x' frame")
SmartWire.close(c)
IO.puts("ok #237 an 'x' frame: read to 'Z' with no cancel, the server error, connection kept")

for {bad, what, want, keep} <- [
      {"unknownq", "an unknown frame", "unexpected message type 113", true},
      {"dfirst", "'D' before 'T'", "'D' before 'T'", true},
      {"badt", "a malformed whole 'T' frame (MatchError)", "malformed server message: 'T'", true},
      {"unloadfail", "an unload error block", "external table unload failed: bad (obj)", true},
      {"ubefore", "'U' before 'u'", "'U' before 'u'", false},
      {"unknownbad", "an unknown frame with a bad length", "unexpected message type 113 with length -1", false},
      {"ubadlen", "a 'u' frame with a negative length (not an Error)", "", false}
    ] do
  {:ok, c} = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p")
  {:ok, _} = SmartWire.query(c, "begin")
  FakeNps237.clear(st)
  r = SmartWire.query(c, bad)
  check.(match?({:error, m} when is_binary(m), r), "#{what}: an error expected, got #{inspect(r)}")

  check.(String.starts_with?(elem(r, 1), want), "#{what}: an error that starts with #{inspect(want)} expected, got #{inspect(r)}")
  # S1: the cancel goes out before any close, and before any drain
  check.("CANCEL" in FakeNps237.seen(st), "#{what}: the driver must send the cancel request: #{inspect(FakeNps237.seen(st))}")

  if keep do
    check.(not String.ends_with?(elem(r, 1), "closed"), "#{what}: the connection must stay open, got #{inspect(r)}")
    check.(SmartWire.transaction_status(c) == :failed, "#{what}: the open transaction must be :failed")
    {:ok, _} = SmartWire.query(c, "rollback")
  else
    check.(String.ends_with?(elem(r, 1), "the connection is closed"), "#{what}: 'the connection is closed' expected, got #{inspect(r)}")
  end

  next_ok.(c, what)
  SmartWire.close(c)
  IO.puts("ok #237 #{what}: #{if keep, do: "cancel, drain, connection kept", else: "connection closed"}; no stale answer")
end

# 11. (F1) An unload to a file that cannot be opened: the driver keeps the
# protocol, sends the data to the null device, and reports the failure at
# 'Z'. No cancel and no close: the connection stays usable.
{:ok, c} = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p")
FakeNps237.clear(st)
r = SmartWire.query(c, "unloadbad")
check.(match?({:error, "cannot open " <> _}, r) and String.contains?(elem(r, 1), FakeNps237.missing()) and
         String.starts_with?(elem(r, 1), "cannot open " <> FakeNps237.missing() <> ": ") and not String.ends_with?(elem(r, 1), "closed"),
       "unload open error: the error at 'Z' with an open connection expected, got #{inspect(r)}")
check.(FakeNps237.seen(st) == ["unloadbad"], "unload open error: no cancel expected: #{inspect(FakeNps237.seen(st))}")
check.(match?({:ok, %{rows: [["1"]]}}, SmartWire.query(c, "select 1 as a")), "unload open error: the next query must return 1")
SmartWire.close(c)
IO.puts("ok #237 an unload file that cannot be opened: error at 'Z', connection kept")

# 10. The drain after a boundary failure does not reach 'Z': the driver closes
# only after the cancel request and the full drain deadline.
Application.put_env(:smart_wire, :cancel_drain_ms, 1_500)
{:ok, c} = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p")
FakeNps237.clear(st)
t0 = System.monotonic_time(:millisecond)
r = SmartWire.query(c, "xstuck")
el = System.monotonic_time(:millisecond) - t0
check.(match?({:error, "external table: the server stopped the load (parser abort); the statement did not end" <> _}, r) and
         String.ends_with?(elem(r, 1), "the connection is closed"),
       "stuck drain: a close after the drain expected, got #{inspect(r)}")
check.(Enum.count(FakeNps237.seen(st), &(&1 == "CANCEL")) == 2,
       "stuck drain: the cancel, and once more at half the deadline, before the close: #{inspect(FakeNps237.seen(st))}")
check.(el >= 1_400, "stuck drain: the close must wait for the drain deadline, took #{el} ms")
next_ok.(c, "a stuck drain")
SmartWire.close(c)

{:ok, c} = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p")
r = SmartWire.query(c, "xbad")
check.(match?({:error, m} when is_binary(m), r) and String.ends_with?(elem(r, 1), "the connection is closed"),
       "failed drain: a close expected, got #{inspect(r)}")
next_ok.(c, "a failed drain")
SmartWire.close(c)
IO.puts("ok #237 a drain that fails on a bad frame closes the connection; no stale answer")
IO.puts("ok #237 a drain that cannot reach 'Z': cancel, close after #{el} ms; no stale answer")

IO.puts("ALL #237 TESTS PASSED")
