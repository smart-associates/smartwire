# Test for #188: when a statement runs longer than the read timeout, the
# driver must not leave the socket out of step or close it mid-query (NPS 7.2
# restarts when a client closes mid-query). It sends the NPS CancelRequest
# on a new connection, waits until the server closes that connection, drains
# the answer to 'Z' within one deadline, and closes only if that fails.
# SmartWire.cancel/1 from another process stops the running statement.
#
# Offline: a loopback fake appliance does the login (with BackendKeyData
# 'K'), answers queries by scenario, and accepts the 16-byte CancelRequest on
# a second connection to the same port.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

defmodule FakeNps do
  @pid 4242
  @key 0x5EED1234
  def pid, do: @pid
  def key, do: @key

  def msg(t, body \\ ""), do: t <> <<0xFF, 0xFF, 0xFF, 0xFF, byte_size(body)::32>> <> body
  def tag(t), do: msg("C", t <> <<0>>) <> msg("Z")

  def answer42 do
    msg("T", <<1::16>> <> "?column?" <> <<0, 23::signed-32, 4::16, -1::signed-32, 0>>) <>
      msg("D", <<0x80, 6::signed-32>> <> "42") <> tag("SELECT 1")
  end

  def cancelled, do: msg("E", "ERROR:  Query was cancelled.\n" <> <<0>>) <> msg("Z")

  # Starts the fake. The state Agent holds the report and the scenario state.
  def start(scenario) do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    {:ok, st} = Agent.start(fn -> %{report: [], main: nil, pending: nil, applied: false, cancels: 0} end)
    spawn(fn -> accept_loop(l, st, scenario) end)
    {port, st}
  end

  def report(st), do: Agent.get(st, &Enum.reverse(&1.report))
  defp add(st, line), do: Agent.update(st, &%{&1 | report: [line | &1.report]})

  defp accept_loop(l, st, scenario) do
    case :gen_tcp.accept(l, 30_000) do
      {:ok, s} ->
        {:ok, head} = :gen_tcp.recv(s, 8, 5_000)
        case head do
          <<16::signed-32, 80_877_102::signed-32>> -> spawn(fn -> cancel_conn(s, st, scenario) end)
          _ -> pid = spawn(fn -> main_conn(s, head, st, scenario) end); :gen_tcp.controlling_process(s, pid)
        end
        accept_loop(l, st, scenario)

      _ ->
        :ok
    end
  end

  defp put_main(st, data) do
    case Agent.get(st, & &1.main) do
      nil -> :ok
      s -> :gen_tcp.send(s, data)
    end
  end

  defp cancel_conn(s, st, scenario) do
    {:ok, <<p::signed-32, k::signed-32>>} = :gen_tcp.recv(s, 8, 5_000)
    add(st, "cancel #{p} #{k}")
    Agent.update(st, &%{&1 | cancels: &1.cancels + 1})
    pending = Agent.get_and_update(st, &{&1.pending, %{&1 | pending: nil}})

    case {scenario, pending} do
      {"SLOW", p} when p != nil -> put_main(st, cancelled())
      {"BEGIN", p} when p != nil -> put_main(st, tag("BEGIN"))
      {"TRICKLE", _} -> spawn(fn -> trickle(st) end)
      {"CHATTY", _} -> spawn(fn -> chatty(st) end)
      # DEAF: the first cancel is lost (ignored), the second is obeyed
      {"DEAF", p} when p != nil ->
        if Agent.get(st, & &1.cancels) >= 2,
          do: put_main(st, cancelled()),
          else: Agent.update(st, &%{&1 | pending: p})
      {"LATE", p} ->
        if p, do: put_main(st, tag("SELECT 0"))
        Process.sleep(1_000)
        Agent.update(st, &%{&1 | applied: true})
      _ ->
        Process.sleep(1_000)
        Agent.update(st, &%{&1 | applied: true})
    end

    :gen_tcp.close(s)
  end

  # A notice header that announces 1000 bytes, then one byte per 0.2 s:
  # only the drain deadline can end this.
  defp trickle(st), do: (put_main(st, msg("N") |> binary_part(0, 5) |> Kernel.<>(<<1000::32>>)); trickle_body(st))

  defp trickle_body(st) do
    case put_main(st, "x") do
      :ok -> Process.sleep(200); trickle_body(st)
      _ -> :ok
    end
  end

  # Whole notice messages every 2 ms, for ever: each read gets data at once,
  # so only an absolute drain deadline can end this.
  defp chatty(st) do
    case put_main(st, msg("N", "NOTICE:  still here\n" <> <<0>>)) do
      :ok -> Process.sleep(2); chatty(st)
      _ -> :ok
    end
  end

  defp recv_exact(s, n), do: :gen_tcp.recv(s, n, 30_000)

  defp main_conn(s, head, st, scenario) do
    login(s, head)
    :ok = :gen_tcp.send(s, "R" <> <<0::32>> <> msg("K", <<@pid::signed-32, @key::signed-32>>) <> msg("Z"))
    Agent.update(st, &%{&1 | main: s})
    query_loop(s, st, scenario, "")
  end

  defp login(s, buf) do
    buf = if byte_size(buf) < 4, do: buf <> elem(recv_exact(s, 4 - byte_size(buf)), 1), else: buf
    <<n::32, rest::binary>> = buf
    {:ok, more} = if n - 4 - byte_size(rest) > 0, do: recv_exact(s, n - 4 - byte_size(rest)), else: {:ok, ""}
    <<op::16, _::binary>> = rest <> more
    if op == 1000, do: :ok, else: (:gen_tcp.send(s, "N"); login(s, ""))
  end

  defp query_loop(s, st, scenario, buf) do
    case :binary.match(buf, <<0>>) do
      {i, 1} ->
        <<"P", _::binary-size(4), sql::binary-size(i - 5), 0, rest::binary>> = buf
        add(st, "seen #{sql}")
        answer(s, st, scenario, sql)
        query_loop(s, st, scenario, rest)

      :nomatch ->
        case :gen_tcp.recv(s, 0, 30_000) do
          {:ok, more} -> query_loop(s, st, scenario, buf <> more)
          _ -> add(st, "eof"); Agent.update(st, &%{&1 | main: nil})
        end
    end
  end

  defp answer(s, st, scenario, sql) do
    state = Agent.get(st, & &1)

    cond do
      String.starts_with?(sql, "set ") -> :gen_tcp.send(s, tag("SET VARIABLE"))
      sql in ["SLOW", "BEGIN", "TRICKLE", "LATE", "DEAF", "CHATTY"] -> Agent.update(st, &%{&1 | pending: sql})
      sql == "QUICK" -> spawn(fn -> Process.sleep(300); :gen_tcp.send(s, tag("SELECT 0")) end)
      state.cancels > 0 and not state.applied and scenario in ["LATE", "QUICK"] ->
        add(st, "hit #{sql}")
        :gen_tcp.send(s, cancelled())
      sql == "SELECT 42" -> :gen_tcp.send(s, answer42())
      # a server error, then 'I' (int32 length 1 and a NUL body), then 'Z'
      sql == "IERR" -> :gen_tcp.send(s, msg("E", "ERROR:  x\n" <> <<0>>) <> msg("I", <<0>>) <> msg("Z"))
      true -> :gen_tcp.send(s, tag(sql))
    end
  end
end

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end
conn = fn port, extra ->
  {:ok, c} = SmartWire.connect([host: "127.0.0.1", port: port, database: "D", user: "u", password: "p"] ++ extra)
  c
end
q42 = fn c -> match?({:ok, %{rows: [["42"]]}}, SmartWire.query(c, "SELECT 42")) end
key_line = "cancel #{FakeNps.pid()} #{FakeNps.key()}"
spawn(fn -> Process.sleep(60_000 * 3); IO.puts("FAILED: watchdog"); System.halt(1) end)

# 1. The read timeout fires mid-query: cancel with the login key, drain, and the
# connection stays usable.
{port, st} = FakeNps.start("SLOW")
c = conn.(port, timeout: 500)
res = SmartWire.query(c, "SLOW")
check.(match?({:error, "timeout" <> _}, res), "timeout: {:error, \"timeout ...\"} expected, got #{inspect(res)}")
check.(q42.(c), "timeout: the next query must return 42")
check.(Enum.count(FakeNps.report(st), &(&1 == key_line)) == 1, "timeout: one CancelRequest with the login key: #{inspect(FakeNps.report(st))}")
SmartWire.close(c)
IO.puts("ok #188 read timeout mid-query: CancelRequest sent, drained, next query = 42")

# 2. SmartWire.cancel/1 from another process; when idle it sends nothing.
{port, st} = FakeNps.start("SLOW")
c = conn.(port, [])
check.(SmartWire.cancel(c) == false, "idle: cancel/1 must send nothing when no statement runs")
me = self()
spawn(fn -> Process.sleep(300); send(me, {:cancel, SmartWire.cancel(c)}) end)
res = SmartWire.query(c, "SLOW")
got = receive do {:cancel, v} -> v after 6_000 -> :none end
check.(got == true, "cancel: must return true, got #{inspect(got)}")
check.(match?({:error, "ERROR:  Query was cancelled." <> _}, res), "cancel: server error expected, got #{inspect(res)}")
check.(q42.(c), "cancel: the next query must return 42")
check.(Enum.count(FakeNps.report(st), &String.starts_with?(&1, "cancel")) == 1, "cancel: one request: #{inspect(FakeNps.report(st))}")
SmartWire.close(c)
IO.puts("ok #188 SmartWire.cancel/1 from another process: statement cancelled, next query = 42")

# 3. A late cancel: the statement ends on its own as the cancel arrives, the
# server applies the cancel 1 s later. The next statement must not be hit.
{port, st} = FakeNps.start("LATE")
c = conn.(port, timeout: 500)
res = SmartWire.query(c, "LATE")
check.(match?({:error, "timeout" <> _}, res), "late: timeout expected, got #{inspect(res)}")
check.(q42.(c), "late: the next query must get its own answer")
check.(not Enum.any?(FakeNps.report(st), &String.starts_with?(&1, "hit")), "late: cancel hit the next statement: #{inspect(FakeNps.report(st))}")
SmartWire.close(c)
IO.puts("ok #188 late cancel: the driver waits for the cancel socket, next query = 42")

# 4. The cancel lands after BEGIN completed: the driver rolls back.
{port, st} = FakeNps.start("BEGIN")
c = conn.(port, timeout: 500)
res = SmartWire.query(c, "BEGIN")
check.(match?({:error, "timeout" <> _}, res), "begin: timeout expected, got #{inspect(res)}")
check.(q42.(c), "begin: next query = 42")
seen = for "seen " <> s <- FakeNps.report(st), do: s
check.(Enum.take(seen, -2) == ["ROLLBACK", "SELECT 42"], "begin: ROLLBACK must follow, got #{inspect(seen)}")
SmartWire.close(c)
IO.puts("ok #188 cancel after BEGIN completed: the driver sent ROLLBACK")

# 5. cancel/1 from another process fires just as the statement ends by itself
# (F2 addendum 3): the next statement returns its own answer.
{port, st} = FakeNps.start("QUICK")
c = conn.(port, [])
spawn(fn -> Process.sleep(290); SmartWire.cancel(c) end)
_ = SmartWire.query(c, "QUICK")
check.(q42.(c), "race: the next statement must get its own answer")
check.(not Enum.any?(FakeNps.report(st), &String.starts_with?(&1, "hit")), "race: cancel hit the next statement: #{inspect(FakeNps.report(st))}")
SmartWire.close(c)
IO.puts("ok #188 cancel/1 racing the end of a statement: next query = 42")

# 6. A trickling server: the drain ends at its deadline and closes.
Application.put_env(:smart_wire, :cancel_drain_ms, 2_000)
{port, st} = FakeNps.start("TRICKLE")
c = conn.(port, timeout: 500)
t0 = System.monotonic_time(:millisecond)
res = SmartWire.query(c, "TRICKLE")
el = System.monotonic_time(:millisecond) - t0
check.(match?({:error, _}, res), "trickle: error expected, got #{inspect(res)}")
check.(el > 2_400 and el < 5_000, "trickle: the drain must end at its deadline, took #{el} ms")
check.(match?({:error, _}, SmartWire.query(c, "SELECT 42")), "trickle: the connection must be closed")
Process.sleep(300)
check.(Enum.member?(FakeNps.report(st), "eof"), "trickle: the server must see the close")
IO.puts("ok #188 trickling server: drain stopped after #{el} ms and closed the connection")

# 7. F2 addendum 4: the first cancel is lost. At half the drain deadline the
# driver sends it again; the call ends and the connection stays open.
Application.put_env(:smart_wire, :cancel_drain_ms, 4_000)
{port, st} = FakeNps.start("DEAF")
c = conn.(port, timeout: 500)
t0 = System.monotonic_time(:millisecond)
res = SmartWire.query(c, "DEAF")
el = System.monotonic_time(:millisecond) - t0
check.(match?({:error, "timeout" <> _}, res), "deaf: timeout expected, got #{inspect(res)}")
check.(Enum.count(FakeNps.report(st), &(&1 == key_line)) == 2, "deaf: two CancelRequests expected: #{inspect(FakeNps.report(st))}")
check.(el < 4_900, "deaf: the second cancel must end the drain before the deadline, took #{el} ms")
check.(q42.(c), "deaf: the connection must stay open, next query = 42")
SmartWire.close(c)
IO.puts("ok #188 lost first cancel: resent at half the deadline after #{el} ms, next query = 42")

# 8. F2 addendum 4: close/1 from another process while a query runs cancels
# and drains first; the query ends with the server error, then it closes.
Application.put_env(:smart_wire, :cancel_drain_ms, 10_000)
{port, st} = FakeNps.start("SLOW")
c = conn.(port, [])
me = self()
spawn(fn -> Process.sleep(300); SmartWire.close(c); send(me, :closed) end)
res = SmartWire.query(c, "SLOW")
check.(match?({:error, "ERROR:  Query was cancelled." <> _}, res), "close: the query must end with the cancel error, got #{inspect(res)}")
receive do :closed -> :ok after 12_000 -> fail.("close: close/1 did not return") end
Process.sleep(300)
rep = FakeNps.report(st)
ci = Enum.find_index(rep, &String.starts_with?(&1, "cancel"))
ei = Enum.find_index(rep, &(&1 == "eof"))
check.(ci != nil and ei != nil and ci < ei, "close: the cancel must come before the close: #{inspect(rep)}")
IO.puts("ok #188 close/1 from another process: cancelled and drained before the close")

# 9. Brief rule A: the drain after a server error frames 'I' with its int32
# length (1) and its NUL body.
{port, _st} = FakeNps.start("SLOW")
c = conn.(port, [])
check.(match?({:error, "ERROR:  x" <> _}, SmartWire.query(c, "IERR")), "ierr: the server error expected")
check.(q42.(c), "ierr: the next query must return 42 (the drain must frame 'I')")
SmartWire.close(c)
IO.puts("ok #188 drain frames 'I' with its length and body")

# 10. A server that sends whole notices every 2 ms after the cancel: every
# read gets data, so the drain must check its absolute deadline on each read.
Application.put_env(:smart_wire, :cancel_drain_ms, 2_000)
{port, st} = FakeNps.start("CHATTY")
c = conn.(port, timeout: 500)
t0 = System.monotonic_time(:millisecond)
res = SmartWire.query(c, "CHATTY")
el = System.monotonic_time(:millisecond) - t0
check.(match?({:error, _}, res), "chatty: error expected, got #{inspect(res)}")
check.(el < 3_500, "chatty: the drain must end at its absolute deadline, took #{el} ms")
Process.sleep(300)
check.(Enum.member?(FakeNps.report(st), "eof"), "chatty: the server must see the close")
IO.puts("ok #188 chatty server: drain stopped at the absolute deadline after #{el} ms")
