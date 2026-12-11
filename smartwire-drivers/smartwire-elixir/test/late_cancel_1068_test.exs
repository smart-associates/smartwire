# Test for #1068 (contract docs/session-settings.md 9.10.1): no cancel
# request after the complete answer, and the late 'E' of a cancel that
# crossed the answer.
#
# A cancel that reaches NPS after the 'Z' of a statement, while the session
# is idle in a transaction, aborts the transaction. NPS 11.2 then sends an
# extra 'E' ("Query was cancelled.") and 'Z'. The fake server here does the
# same: when a CancelRequest comes after it sent the complete answer, it
# sends that late 'E' and 'Z'.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/late_cancel_1068_test.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule LateCancel1068Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1068 #{name}")
    else
      IO.puts("FAIL #1068 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  @late err("Query was cancelled.") <> z()

  def rows(n) do
    msg("T", <<1::16>> <> "A" <> <<0, 23::signed-32, 4::16, -1::signed-32, 0>>) <>
      Enum.map_join(1..n, fn i -> v = Integer.to_string(i); msg("D", <<0x80, byte_size(v) + 4::signed-32>> <> v) end) <>
      ctag("SELECT #{n}")
  end

  def cancels(st), do: Enum.count(seen(st), &(&1 == "CANCEL"))

  # Wait at most ms for a CancelRequest.
  def wait_cancel(st, ms) do
    cond do
      cancels(st) > 0 -> true
      ms <= 0 -> false
      true -> Process.sleep(10); wait_cancel(st, ms - 10)
    end
  end

  # The fake's answer: the complete answer with its 'Z' after `delay` ms.
  # When a cancel came (or comes within `watch` ms), the late 'E' and 'Z'
  # follow after `late_after` ms, as NPS does for a transaction.
  def crossing(st, delay, answer, watch, late_after) do
    {:exchange, "",
     fn s ->
       Process.sleep(delay)
       :gen_tcp.send(s, answer <> z())

       if wait_cancel(st, watch) do
         Process.sleep(late_after)
         :gen_tcp.send(s, @late)
       end
     end}
  end

  def script_for(st, map) do
    script(st, fn sql ->
      case Map.get(map, sql) do
        nil -> {:send, ctag(sql |> String.split() |> hd() |> String.upcase())}
        f when is_function(f, 0) -> f.()
        action -> action
      end
    end)
  end

  def fresh(opts \\ []) do
    {port, st} = start(fn _ -> {:send, ctag("X")} end)
    {:ok, c} = connect(port, opts)
    {c, st}
  end

  def run do
    Logger.configure(level: :error)

    # 1. Rule 1: a cancel/1 while the complete answer waits in the buffers
    # (a paused stream) is held. The reader reads the 'Z', and no cancel
    # goes out. The transaction and the next statement stay correct.
    {c, st} = fresh()
    script_for(st, %{"SELECT many" => crossing(st, 0, rows(50), 1500, 0),
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    me = self()

    got =
      SmartWire.stream(c, "SELECT many", batch_size: 1)
      |> Stream.with_index()
      |> Enum.map(fn {row, i} ->
        if i == 0 do
          # The rest of the answer, 'Z' included, is in the socket now.
          Process.sleep(200)
          send(me, {:cancel_result, SmartWire.cancel(c)})
          Process.sleep(300)
        end

        row
      end)

    held = receive do {:cancel_result, r} -> r after 0 -> :none end
    check("1 a cancel/1 on a complete answer returns true (held)", held == true, inspect(held))
    check("1 the stream gives all 50 rows", length(got) == 50, inspect(length(got)))
    check("1 no CancelRequest went out for a complete answer", cancels(st) == 0, inspect(seen(st)))
    Process.sleep(200)
    check("1 the transaction is still active", SmartWire.transaction_status(c) == :active,
          inspect(SmartWire.transaction_status(c)))
    r = SmartWire.query(c, "SELECT next")
    check("1 the next statement reads its own answer", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))

    # 2. Rule 1 and 2.1: the reader waits on the server, so cancel/1 sends
    # at once. The answer completes first, and the late 'E' comes within
    # 0.5 s: the statement fails with 57014, the transaction is failed, the
    # connection stays open. A COMMIT is a ROLLBACK with 40000 (rule 2.3).
    {c, st} = fresh()
    script_for(st, %{"SELECT slow" => crossing(st, 600, select1("7"), 400, 50),
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    task = Task.async(fn -> SmartWire.query(c, "SELECT slow") end)
    Process.sleep(200)
    t0 = System.monotonic_time(:millisecond)
    sent = SmartWire.cancel(c)
    took = System.monotonic_time(:millisecond) - t0
    r = Task.await(task, 5_000)
    check("2 cancel/1 sends at once while the reader waits", sent == true and took < 300 and cancels(st) == 1,
          inspect({sent, took, seen(st)}))
    check("2 the late 'E' fails the statement with 57014",
          match?({:error, m} when is_binary(m), r) and String.contains?(elem(r, 1), "57014") and
            String.contains?(elem(r, 1), "aborted the open transaction"), inspect(r))
    check("2 the transaction is failed", SmartWire.transaction_status(c) == :failed,
          inspect(SmartWire.transaction_status(c)))
    clear(st)
    rc = SmartWire.query(c, "COMMIT")
    check("2 a COMMIT after the late abort is a rollback (40000)",
          match?({:error, m} when is_binary(m), rc) and String.contains?(elem(rc, 1), "40000") and
            seen(st) == ["ROLLBACK"], inspect({rc, seen(st)}))
    r = SmartWire.query(c, "SELECT next")
    check("2 the connection stays open and in step", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))

    # 3. Rule 2.2: the late 'E' comes after the 0.5 s wait. The next
    # statement reads it first, never as its own answer, and is refused
    # in the failed transaction (it is not sent).
    {c, st} = fresh()
    script_for(st, %{"SELECT slow" => crossing(st, 600, select1("7"), 400, 900),
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    task = Task.async(fn -> SmartWire.query(c, "SELECT slow") end)
    Process.sleep(200)
    true = SmartWire.cancel(c)
    r = Task.await(task, 5_000)
    check("3 with no late 'E' within 0.5 s the statement result stands", match?({:ok, %{rows: [["7"]]}}, r), inspect(r))
    Process.sleep(1_000)
    clear(st)
    ri = SmartWire.query(c, "INSERT INTO T VALUES (1)")
    check("3 the next statement reads the late 'E' first and is refused (25P02)",
          match?({:error, m} when is_binary(m), ri) and String.contains?(elem(ri, 1), "25P02") and seen(st) == [],
          inspect({ri, seen(st)}))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    r = SmartWire.query(c, "SELECT next")
    check("3 after ROLLBACK the connection is in step", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))

    # 4. Rule 2.1 for a timeout: the timer cancel crosses the answer.
    {c, st} = fresh(timeout: 200)
    script_for(st, %{"SELECT slowt" => crossing(st, 400, select1("7"), 400, 50),
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    r = SmartWire.query(c, "SELECT slowt")
    check("4 a timeout whose cancel crossed the answer is a timeout error that names the abort",
          match?({:error, m} when is_binary(m), r) and String.starts_with?(elem(r, 1), "timeout") and
            String.contains?(elem(r, 1), "aborted the open transaction"), inspect(r))
    check("4 the transaction is failed", SmartWire.transaction_status(c) == :failed,
          inspect(SmartWire.transaction_status(c)))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    r = SmartWire.query(c, "SELECT next")
    check("4 the connection stays open and in step", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))

    # 5. Outside a transaction the server sends nothing: no 0.5 s wait.
    {c, st} = fresh()
    script_for(st, %{"SELECT slow" => crossing(st, 600, select1("7"), 0, 0)})
    task = Task.async(fn ->
      t = System.monotonic_time(:millisecond)
      {SmartWire.query(c, "SELECT slow"), System.monotonic_time(:millisecond) - t}
    end)
    Process.sleep(200)
    true = SmartWire.cancel(c)
    {r, el} = Task.await(task, 5_000)
    check("5 outside a transaction the result comes with no wait for a late 'E'",
          match?({:ok, %{rows: [["7"]]}}, r) and el < 950, inspect({r, el}))

    # 6. The 8 MiB bound: the server keeps sending (the reader never waits),
    # so a held cancel goes out after 8 MiB, not at the end of the answer.
    {c, st} = fresh()
    big = String.duplicate("x", 65_536)
    row = msg("D", <<0x80, byte_size(big) + 4::signed-32>> <> big)
    head = msg("T", <<1::16>> <> "A" <> <<0, 1043::signed-32, -1::signed-16, -1::signed-32, 0>>)

    flood =
      {:exchange, head,
       fn s ->
         # At most 512 MiB, then a normal end. A cancel stops the flood. The
         # limit is far above the 8 MiB bound: a fast computer sends 64 MiB
         # in less time than the test waits before its cancel/1.
         stopped =
           Enum.reduce_while(1..8192, false, fn _, _ ->
             if cancels(st) > 0, do: {:halt, true}, else: (:gen_tcp.send(s, row); {:cont, false})
           end)

         :gen_tcp.send(s, if(stopped, do: @late, else: ctag("SELECT 8192") <> z()))
       end}

    script_for(st, %{"SELECT flood" => flood})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    task = Task.async(fn -> SmartWire.query(c, "SELECT flood") end)
    Process.sleep(50)
    true = SmartWire.cancel(c)
    r = Task.await(task, 30_000)
    check("6 a held cancel goes out at the 8 MiB bound while the server keeps sending",
          cancels(st) == 1 and match?({:error, _}, r) and String.contains?(elem(r, 1), "Query was cancelled"),
          inspect({cancels(st), r |> inspect() |> String.slice(0, 200)}))

    # 7. The 30 s bound (here 300 ms): a paused stream keeps the cancel
    # held, and the timer sends it. The cancel crosses the complete
    # answer: the late 'E' fails the stream with 57014 at its end.
    Application.put_env(:smart_wire, :late_cancel_cap_ms, 300)
    {c, st} = fresh()
    script_for(st, %{"SELECT many" => crossing(st, 0, rows(20), 3000, 0),
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")

    res =
      try do
        SmartWire.stream(c, "SELECT many", batch_size: 1)
        |> Stream.with_index()
        |> Enum.map(fn {row, i} ->
          if i == 0 do
            Process.sleep(200)
            true = SmartWire.cancel(c)
            Process.sleep(700)
          end

          row
        end)
      rescue
        e in SmartWire.Error -> e
      end

    Application.delete_env(:smart_wire, :late_cancel_cap_ms)
    check("7 the timer sends the held cancel at the bound", cancels(st) == 1, inspect(seen(st)))
    check("7 the late 'E' fails the stream with 57014",
          match?(%SmartWire.Error{}, res) and res.sqlstate == "57014", inspect(res))
    check("7 the transaction is failed", SmartWire.transaction_status(c) == :failed,
          inspect(SmartWire.transaction_status(c)))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    r = SmartWire.query(c, "SELECT next")
    check("7 the connection stays open and in step", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))


    # 8. Rule 2.2 and 2.3: the late 'E' comes only in front of the answer
    # of the next statement (after the 0.5 s wait and after the probe before
    # the send). A COMMIT is then a rollback (40000), with no "COMMIT
    # ignored" notice from the server too, and the next statement reads its
    # own answer.
    {c, st} = fresh()
    script_for(st, %{"SELECT slow" => {:delay, 600, select1("7")},
                     "COMMIT" => {:send, @late <> ctag("COMMIT")},
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    task = Task.async(fn -> SmartWire.query(c, "SELECT slow") end)
    Process.sleep(200)
    true = SmartWire.cancel(c)
    r = Task.await(task, 5_000)
    check("8 the statement result stands when no late 'E' comes", match?({:ok, %{rows: [["7"]]}}, r), inspect(r))
    rc = SmartWire.query(c, "COMMIT")
    check("8 a late 'E' in front of the COMMIT answer makes the COMMIT a rollback (40000)",
          match?({:error, m} when is_binary(m), rc) and String.contains?(elem(rc, 1), "40000"), inspect(rc))
    check("8 no transaction is open", SmartWire.transaction_status(c) == :idle, inspect(SmartWire.transaction_status(c)))
    r = SmartWire.query(c, "SELECT next")
    check("8 the next statement reads its own answer", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))

    # 8b. The same, with another statement: it reads the late 'E', then its
    # own answer (the tag of an aborted transaction), and is an error.
    {c, st} = fresh()
    script_for(st, %{"SELECT slow" => {:delay, 600, select1("7")},
                     "INSERT INTO T VALUES (1)" => {:send, @late <> ctag("*ABORT STATE*")},
                     "SELECT next" => {:send, select1("9")}})
    {:ok, _} = SmartWire.query(c, "BEGIN")
    task = Task.async(fn -> SmartWire.query(c, "SELECT slow") end)
    Process.sleep(200)
    true = SmartWire.cancel(c)
    {:ok, _} = Task.await(task, 5_000)
    ri = SmartWire.query(c, "INSERT INTO T VALUES (1)")
    check("8b a late 'E' in front of an INSERT answer: the INSERT is an error (25P02), never a success",
          match?({:error, m} when is_binary(m), ri) and String.contains?(elem(ri, 1), "25P02"), inspect(ri))
    check("8b the transaction is failed", SmartWire.transaction_status(c) == :failed)
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    r = SmartWire.query(c, "SELECT next")
    check("8b the connection is in step", match?({:ok, %{rows: [["9"]]}}, r), inspect(r))

    # 9. 9.10.1 last rule: close/1 from another process holds its cancel
    # while the reader takes bytes. When the drain deadline of the close
    # (here 300 ms) passes first, the close sends the held cancel before it
    # closes the socket: the statement may still run.
    Application.put_env(:smart_wire, :cancel_drain_ms, 300)
    {c, st} = fresh()
    note = notice("x")

    script_for(st, %{"SELECT trickle" =>
                       {:exchange, "",
                        fn s ->
                          # A dense flow of small messages: every probe read
                          # of the driver finds a byte, so the cancel stays held.
                          t_end = System.monotonic_time(:millisecond) + 3_000

                          Stream.repeatedly(fn -> :gen_tcp.send(s, note) end)
                          |> Enum.find(fn r -> r != :ok or System.monotonic_time(:millisecond) > t_end end)

                          Agent.update(st, &%{&1 | seen: ["CLOSED" | &1.seen]})
                        end}})

    task = Task.async(fn -> SmartWire.query(c, "SELECT trickle") end)
    Process.sleep(100)
    SmartWire.close(c)
    Application.delete_env(:smart_wire, :cancel_drain_ms)
    r = Task.await(task, 15_000)
    Process.sleep(300)
    order = seen(st)
    first_cancel = Enum.find_index(order, &(&1 == "CANCEL"))
    closed = Enum.find_index(order, &(&1 == "CLOSED"))
    check("9 a close at the drain deadline sends the held cancel before it closes",
          first_cancel != nil and closed != nil and first_cancel < closed, inspect(order))
    check("9 no cancel goes out after the close", Enum.drop(order, closed + 1) == [], inspect(order))
    check("9 the statement of the closed connection is an error", match?({:error, _}, r), inspect(r))

    IO.puts("pass #1068")
  end
end

LateCancel1068Test.run()
