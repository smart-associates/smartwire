# Test for #816: SmartWire.stream/3 reads rows from the socket as the caller
# asks for them. Owner rules (2026-12-09), each checked here on a loopback
# fake appliance:
#   - an early end (take, halt, an exception, an exit of the caller, close/1)
#     sends NO cancel request; the driver drains the rest of the answer and
#     never closes the socket in the middle of it;
#   - a drain with no data for the drain time closes the connection, with an
#     error, and still sends no cancel;
#   - the timeout counts only the wait for the server; a stall sends a cancel;
#   - a second statement during an open stream is "busy" and sends nothing;
#   - a lost connection mid-stream is an error, never a normal end;
#   - a server error mid-stream raises SmartWire.Error with its SQLSTATE.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule S816 do
  import ScriptedNps, only: [msg: 2, ctag: 1, z: 0]

  def head, do: msg("T", <<1::16>> <> "N" <> <<0, 23::signed-32, 4::16, -1::signed-32, 0>>)
  def row(i), do: (v = Integer.to_string(i); msg("D", <<0x80, byte_size(v) + 4::signed-32>> <> v))
  def rows(a, b), do: for(i <- a..b//1, into: "", do: row(i))

  def ev(e), do: Agent.update(:ev816, &[e | &1])
  def evs, do: Agent.get(:ev816, &Enum.reverse/1)

  # Send in pieces; a send to a socket that the client closed fails.
  def put(s, bin) do
    case :gen_tcp.send(s, bin) do
      :ok -> :ok
      {:error, why} -> ev({:send_failed, why}); throw(:stop)
    end
  end

  def big(n, s) do
    put(s, head())
    Enum.each(Enum.chunk_every(1..n, 500), fn ch -> put(s, rows(hd(ch), List.last(ch))) end)
    put(s, ctag("SELECT #{n}") <> z())
    ev(:answer_complete)
  catch
    :stop -> :ok
  end

  def script("ROWS " <> n), do: {:exchange, "", &big(String.to_integer(n), &1)}

  # The caller owner exits: after the answer, the reader closes the socket.
  def script("ROWSK " <> n) do
    {:exchange, "", fn s ->
      big(String.to_integer(n), s)
      case :gen_tcp.recv(s, 0, 5_000) do
        {:error, :closed} -> ev(:closed_after_end)
        other -> ev({:after_end, other})
      end
    end}
  end

  def script("SLOWROWS"),
    do: {:exchange, head() <> rows(1, 2), fn s ->
      Process.sleep(1_500); put(s, rows(3, 4) <> ctag("SELECT 4") <> z()) end}

  # The server stops sending until a cancel; then it answers "cancelled".
  def script("STALL"),
    do: {:exchange, head() <> rows(1, 2), fn s ->
      Process.sleep(1_000)
      put(s, msg("E", "ERROR:  Query was cancelled.\n" <> <<0>>) <> z())
    end}

  # The server stops sending for good (no 'Z').
  def script("HANG"), do: {:exchange, head() <> rows(1, 3), fn _s -> Process.sleep(3_000) end}
  # Rows with 400 ms gaps, 2 s in total.
  def script("TRICKLE"),
    do: {:exchange, head() <> row(1), fn s ->
      for i <- 2..6, do: (Process.sleep(400); put(s, row(i)))
      put(s, ctag("SELECT 6") <> z())
      ev(:answer_complete)
    end}
  # Rows with 400 ms gaps, about 11 s in total (more than the old fixed 10 s).
  def script("TRICKLE11"),
    do: {:exchange, head() <> row(1), fn s ->
      for i <- 2..28, do: (Process.sleep(400); put(s, row(i)))
      put(s, ctag("SELECT 28") <> z())
      ev(:answer_complete)
    end}
  # One row every 400 ms, 5 rows: each wait is short, the sum is long.
  def script("DRIP"),
    do: {:exchange, head() <> row(1), fn s ->
      for i <- 2..5, do: (Process.sleep(400); put(s, row(i)))
      put(s, ctag("SELECT 5") <> z())
    end}
  def script("DROP"), do: {:exchange, head() <> rows(1, 3), fn s -> :gen_tcp.close(s) end}
  def script("ERRMID"),
    do: {:send, head() <> rows(1, 2) <> msg("E", "ERROR:  Divide by 0\n" <> <<0>>)}
  def script("BEGIN"), do: {:send, ctag("BEGIN")}
  def script("ROLLBACK"), do: {:send, ctag("ROLLBACK")}
  def script("SELECT 9"), do: {:send, ScriptedNps.select1("9")}
end

Agent.start(fn -> [] end, name: :ev816)
fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn c, m -> unless c, do: fail.(m) end
spawn(fn -> Process.sleep(120_000); IO.puts("FAILED: watchdog"); System.halt(1) end)
{port, st} = ScriptedNps.start(&S816.script/1)
cancels = fn -> Enum.count(ScriptedNps.seen(st), &(&1 == "CANCEL")) end
q9 = fn c -> match?({:ok, %{rows: [["9"]]}}, SmartWire.query(c, "SELECT 9")) end
reset = fn -> ScriptedNps.clear(st); Agent.update(:ev816, fn _ -> [] end) end
wait_ev = fn e ->
  Enum.find_value(1..100, false, fn _ -> if e in S816.evs(), do: true, else: (Process.sleep(50); nil) end)
end
raised = fn f -> try do f.(); :no_raise rescue e -> e end end

# 1. A full read in batches gives every row, in order, and no cancel.
{:ok, c} = ScriptedNps.connect(port)
got = SmartWire.stream(c, "ROWS 2500", batch_size: 1000) |> Enum.map(fn [v] -> String.to_integer(v) end)
check.(got == Enum.to_list(1..2500), "full read: rows 1..2500 expected, got #{length(got)}")
check.(q9.(c), "full read: the next query must work")
[first | _] = SmartWire.stream(c, "ROWS 3", with_columns: true) |> Enum.to_list()
check.(first == {:columns, [{"N", 23}]}, "with_columns: {:columns, ...} first, got #{inspect(first)}")
check.(cancels.() == 0, "full read: no cancel")
IO.puts("ok #816 full read in batches: 2500 rows in order, columns element, next query works")

# 2. Rows come as they arrive: the first row before the server sends the rest.
t0 = System.monotonic_time(:millisecond)
times = SmartWire.stream(c, "SLOWROWS", batch_size: 2) |> Enum.map(fn _ -> System.monotonic_time(:millisecond) - t0 end)
check.(hd(times) < 1_000 and List.last(times) >= 1_400, "lazy: first row at once, last after the pause: #{inspect(times)}")
IO.puts("ok #816 lazy: first row after #{hd(times)} ms, last after #{List.last(times)} ms")

# 3. Early end by Enum.take: no cancel, the rest is drained, socket stays open.
reset.()
check.(SmartWire.stream(c, "ROWS 20000", batch_size: 10) |> Enum.take(3) == [["1"], ["2"], ["3"]], "take: 3 rows")
check.(:answer_complete in S816.evs() and not Enum.any?(S816.evs(), &match?({:send_failed, _}, &1)),
  "take: the server must send the whole answer: #{inspect(S816.evs())}")
check.(cancels.() == 0, "take: an early end must send NO cancel request (owner rule)")
check.(q9.(c), "take: the next query must work")
IO.puts("ok #816 early end (take 3 of 20000): no cancel, drained, next query works")

# 4. Early end inside a transaction: no cancel, the transaction stays open.
reset.()
{:ok, _} = SmartWire.query(c, "BEGIN")
SmartWire.stream(c, "ROWS 5000", batch_size: 10) |> Enum.take(1)
check.(cancels.() == 0, "tx: no cancel inside a transaction")
check.(SmartWire.transaction_status(c) == :active, "tx: the transaction stays open")
{:ok, _} = SmartWire.query(c, "ROLLBACK")
IO.puts("ok #816 early end inside a transaction: no cancel, transaction stays :active")

# 5. An exception in the caller: no cancel, drained, connection usable.
reset.()
r = raised.(fn -> SmartWire.stream(c, "ROWS 20000", batch_size: 10) |> Enum.each(fn _ -> raise "caller" end) end)
check.(match?(%RuntimeError{message: "caller"}, r), "exception: the caller's own error must pass: #{inspect(r)}")
check.(cancels.() == 0 and :answer_complete in S816.evs(), "exception: no cancel, whole answer read")
check.(q9.(c), "exception: the next query must work")
IO.puts("ok #816 exception in the caller: no cancel, drained, next query works")

# 6. Busy: a statement during an open stream sends nothing.
reset.()
SmartWire.stream(c, "ROWS 50", batch_size: 10)
|> Enum.each(fn [v] -> if v == "1", do: send(self(), {:busy, SmartWire.query(c, "SELECT 9")}) end)
b = receive do {:busy, x} -> x after 0 -> nil end
check.(match?({:error, "busy:" <> _}, b), "busy: {:error, \"busy...\"} expected, got #{inspect(b)}")
check.("SELECT 9" not in ScriptedNps.seen(st), "busy: nothing may be sent")
check.(q9.(c), "busy: the query after the stream must work")
IO.puts("ok #816 busy: a query during the stream sends nothing; after it, queries work")

# 7. A server error mid-stream raises Error with its SQLSTATE; conn usable.
r = raised.(fn -> SmartWire.stream(c, "ERRMID") |> Enum.to_list() end)
check.(match?(%{__struct__: SmartWire.Error, message: "ERROR:  Divide by 0", sqlstate: "22012"}, r),
  "error mid-stream: Error 22012 expected, got #{inspect(r)}")
check.(q9.(c), "error mid-stream: the next query must work: #{inspect(SmartWire.query(c, "SELECT 9"))}")
IO.puts("ok #816 server error mid-stream: SmartWire.Error sqlstate 22012, next query works")

# 8. The timeout counts only the wait for the server, not the caller's time.
{:ok, ct} = ScriptedNps.connect(port, timeout: 300)
n = SmartWire.stream(ct, "ROWS 4", batch_size: 1) |> Enum.map(fn _ -> Process.sleep(400) end) |> length()
check.(n == 4, "slow caller: all 4 rows, got #{n}")
reset.()
r = raised.(fn -> SmartWire.stream(ct, "STALL", batch_size: 1) |> Enum.to_list() end)
check.(match?(%{__struct__: SmartWire.Error, sqlstate: "57014"}, r) and String.starts_with?(r.message, "timeout"),
  "stall: timeout Error with 57014 expected, got #{inspect(r)}")
check.(cancels.() == 1, "stall: one cancel request (the timeout is the only automatic cancel)")
check.(q9.(ct), "stall: the next query must work")
SmartWire.close(ct)
IO.puts("ok #816 timeout: a slow caller (400 ms/row, timeout 300) reads all; a server stall cancels once")

# 9. close/1 during the stream: drain (no cancel), then the next read fails.
reset.()
{:ok, c2} = ScriptedNps.connect(port)
r = raised.(fn ->
  SmartWire.stream(c2, "ROWS 20000", batch_size: 10) |> Enum.each(fn [v] -> if v == "1", do: SmartWire.close(c2) end)
end)
check.(match?(%{__struct__: SmartWire.Error, message: "the connection was closed before the end of the stream"}, r),
  "close mid-stream: an error, never a normal end: #{inspect(r)}")
check.(cancels.() == 0 and :answer_complete in S816.evs() and not Enum.any?(S816.evs(), &match?({:send_failed, _}, &1)),
  "close mid-stream: no cancel and no close in the middle of the answer: #{inspect(S816.evs())}")
IO.puts("ok #816 close/1 during a stream: drained without cancel, then the stream raises")

# 10. The caller process that owns the socket exits mid-stream.
reset.()
me = self()
p = spawn(fn ->
  {:ok, cx} = ScriptedNps.connect(port)
  SmartWire.stream(cx, "ROWSK 20000", batch_size: 10)
  |> Enum.each(fn _ -> send(me, :streaming); Process.sleep(:infinity) end)
end)
receive do :streaming -> :ok after 5_000 -> fail.("exit: the stream did not start") end
Process.exit(p, :kill)
check.(wait_ev.(:closed_after_end), "exit (owner): the socket must close only after the whole answer: #{inspect(S816.evs())}")
check.(cancels.() == 0 and not Enum.any?(S816.evs(), &match?({:send_failed, _}, &1)), "exit (owner): no cancel, no mid-answer close")
IO.puts("ok #816 exit of the owner process mid-stream: drained without cancel, closed after the answer")

# 11. A caller that does not own the socket exits: drain, the socket stays open.
reset.()
p = spawn(fn ->
  SmartWire.stream(c, "ROWS 20000", batch_size: 10) |> Enum.each(fn _ -> send(me, :streaming); Process.sleep(:infinity) end)
end)
receive do :streaming -> :ok after 5_000 -> fail.("exit2: the stream did not start") end
Process.exit(p, :kill)
check.(wait_ev.(:answer_complete), "exit (not owner): the whole answer must be read")
# The server has sent all; the reader may still drain buffered rows. Wait
# (bounded) until the connection is no longer busy.
free = Enum.find_value(1..200, false, fn _ ->
  if :atomics.get(c.state, 6) == 0, do: true, else: (Process.sleep(50); nil)
end)
check.(free, "exit (not owner): the drain must end within 10 s")
check.(cancels.() == 0, "exit (not owner): no cancel")
check.(q9.(c), "exit (not owner): the connection stays usable")
IO.puts("ok #816 exit of a non-owner process mid-stream: drained without cancel, connection usable")

# 12. A lost connection mid-stream is an error, never a normal end.
{:ok, c3} = ScriptedNps.connect(port)
r = raised.(fn -> SmartWire.stream(c3, "DROP") |> Enum.to_list() end)
check.(match?(%{__struct__: SmartWire.Error}, r), "drop: an Error expected, got #{inspect(r)}")
check.(match?({:error, _}, SmartWire.query(c3, "SELECT 9")), "drop: the next query must fail")
IO.puts("ok #816 connection lost mid-stream: #{r.message}")

# 13. A drain with no data: close after drain_timeout (an option), with no
# cancel, and the early end raises an error that says what the close means.
reset.()
{:ok, c4} = ScriptedNps.connect(port, drain_timeout: 600)
t0 = System.monotonic_time(:millisecond)
r = raised.(fn -> SmartWire.stream(c4, "HANG", batch_size: 1) |> Enum.take(1) end)
el = System.monotonic_time(:millisecond) - t0
check.(el >= 550 and el < 3_000, "hang: the drain must end at the no-data limit, took #{el} ms")
check.(match?(%{__struct__: SmartWire.Error}, r) and String.contains?(r.message, "the connection is closed") and
         String.contains?(r.message, "may still run the statement") and String.contains?(r.message, "rolls back an open transaction"),
  "hang: the early end must raise the drain error, got #{inspect(r)}")
check.(cancels.() == 0, "hang: no cancel in the drain")
check.(match?({:error, _}, SmartWire.query(c4, "SELECT 9")), "hang: the connection must be closed")
IO.puts("ok #816 drain with no data: closed after #{el} ms with an error, no cancel")

# 14. A slow but live server: each gap is below the limit, the total is above
# it. The limit restarts at each message, so the drain ends with no error.
reset.()
{:ok, c5} = ScriptedNps.connect(port)
t0 = System.monotonic_time(:millisecond)
r = try do SmartWire.stream(c5, "TRICKLE", batch_size: 1, drain_timeout: 600) |> Enum.take(1) rescue e -> e end
el = System.monotonic_time(:millisecond) - t0
check.(r == [["1"]], "trickle: take 1 must give the row and no error, got #{inspect(r)}")
check.(el >= 1_500, "trickle: the drain must read the whole slow answer (#{el} ms)")
check.(cancels.() == 0 and :answer_complete in S816.evs(), "trickle: no cancel, whole answer read")
check.(q9.(c5), "trickle: the next query must work")
SmartWire.close(c5)
IO.puts("ok #816 slow live server (gaps 400 ms < limit 600 ms, total #{el} ms): drained, no error")

# 15. close/1 from another process while a stream is open there: the reader
# drains under drain_timeout (restarted at each message), no fixed 10 s.
reset.()
{:ok, c6} = ScriptedNps.connect(port, drain_timeout: 1_000)
p = spawn(fn ->
  SmartWire.stream(c6, "TRICKLE11", batch_size: 1) |> Enum.each(fn _ -> send(me, :streaming); Process.sleep(:infinity) end)
end)
receive do :streaming -> :ok after 5_000 -> fail.("close-other: the stream did not start") end
t0 = System.monotonic_time(:millisecond)
r = try do SmartWire.close(c6) rescue e -> e end
el = System.monotonic_time(:millisecond) - t0
check.(r == :ok, "close-other slow server: :ok expected, got #{inspect(r)}")
check.(el >= 10_000, "close-other: the close must wait for the whole slow answer (#{el} ms)")
check.(cancels.() == 0 and :answer_complete in S816.evs() and not Enum.any?(S816.evs(), &match?({:send_failed, _}, &1)),
  "close-other: no cancel, no close mid-answer: #{inspect(S816.evs())}")
Process.exit(p, :kill)
IO.puts("ok #816 close/1 from another process, slow server (gaps 400 ms < 1 s, total #{el} ms): no error")

# 16. The same with a server that stops: the drain error after drain_timeout.
reset.()
{:ok, c7} = ScriptedNps.connect(port, drain_timeout: 600)
p = spawn(fn ->
  SmartWire.stream(c7, "HANG", batch_size: 1) |> Enum.each(fn _ -> send(me, :streaming); Process.sleep(:infinity) end)
end)
receive do :streaming -> :ok after 5_000 -> fail.("close-other hang: the stream did not start") end
r = raised.(fn -> SmartWire.close(c7) end)
check.(match?(%{__struct__: SmartWire.Error}, r) and String.contains?(r.message, "may still run the statement"),
  "close-other hang: the drain error expected, got #{inspect(r)}")
check.(cancels.() == 0, "close-other hang: no cancel")
Process.exit(p, :kill)
IO.puts("ok #816 close/1 from another process, silent server: drain error, no cancel")

# 17. The timeout is one budget for the server waits of the statement:
# each gap (400 ms) is below the timeout (1 s), the sum (1.6 s) is above it.
reset.()
{:ok, c8} = ScriptedNps.connect(port, timeout: 1_000)
r = raised.(fn -> SmartWire.stream(c8, "DRIP", batch_size: 1) |> Enum.to_list() end)
check.(match?(%{__struct__: SmartWire.Error}, r) and String.starts_with?(r.message, "timeout"),
  "budget: a timeout error expected, got #{inspect(r)}")
check.(cancels.() == 1, "budget: one cancel request at the timeout")
SmartWire.close(c8)
IO.puts("ok #816 timeout budget: 400 ms gaps, sum over 1 s: timeout and one cancel")

# 18. The caller raises and the drain then fails: the caller's own exception
# stays, the drain error is only logged.
reset.()
{:ok, c9} = ScriptedNps.connect(port, drain_timeout: 600)
r = raised.(fn -> SmartWire.stream(c9, "HANG", batch_size: 1) |> Enum.each(fn _ -> raise "mine" end) end)
check.(match?(%RuntimeError{message: "mine"}, r), "caller error: the caller's exception must stay, got #{inspect(r)}")
check.(cancels.() == 0, "caller error: no cancel")
IO.puts("ok #816 caller exception kept when the drain fails after it")

SmartWire.close(c)
IO.puts("ALL #816 STREAM TESTS PASSED")
