# Test for the small API items of CATALOG-AND-LOAD.md section 6 in the Elixir
# driver:
#   - SmartWire.transaction/2: COMMIT at the end, ROLLBACK on an exception
#     (the exception goes on), a failed statement that the block caught raises
#     at the end and never sends COMMIT, no nesting, no open transaction before
#     the block, and no COMMIT, ROLLBACK or BEGIN text inside;
#   - connect(on_connect: fun): runs after the login; a failure closes the
#     connection; a transaction left open is refused; a bad value is refused
#     before any network I/O;
#   - %SmartWire.Result{command_tag: ...}: the command tag of the statement;
#   - SmartWire.callproc/3: CALL name(?, ...) with bound values and a checked
#     name.
# Elixir has no cursor (no rownumber) and the pool is the pool of DBConnection
# (no pool stats of its own): those items of section 6 have no Elixir concept.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/api_b1_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule ApiB1Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok api #{name}")
    else
      IO.puts("FAIL api #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  # :logger handler that sends each event to the test process.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log, event})
  def adding_handler(config), do: {:ok, config}

  def server(extra \\ fn _ -> nil end) do
    start(fn sql ->
      case extra.(sql) do
        nil ->
          case String.upcase(sql) do
            "BEGIN" -> {:send, ctag("BEGIN")}
            "START TRANSACTION" -> {:send, ctag("BEGIN")}
            "COMMIT" -> {:send, ctag("COMMIT")}
            "ROLLBACK" -> {:send, ctag("ROLLBACK")}
            "INSERT" <> _ -> {:send, ctag("INSERT 0 5")}
            "FAIL" <> _ -> {:send, err("relation does not exist")}
            _ -> {:send, ctag("SELECT")}
          end

        other ->
          other
      end
    end)
  end

  def sent(st), do: seen(st)

  def run do
    Logger.configure(level: :warning)
    :logger.add_handler(:b1_test, __MODULE__, %{config: %{pid: self()}})

    # ---------------------------------------------------------------- transaction/2
    {port, st} = server()
    {:ok, c} = connect(port)
    {:ok, v} = SmartWire.transaction(c, fn c ->
      SmartWire.execute!(c, "INSERT INTO t VALUES (1)")
      SmartWire.execute!(c, "INSERT INTO t VALUES (2)")
      :done
    end)
    check("the block returns {:ok, value} and sends BEGIN, the statements and COMMIT",
          v == :done and sent(st) == ["BEGIN", "INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)", "COMMIT"], inspect(sent(st)))
    check("the transaction is idle after the commit", SmartWire.transaction_status(c) == :idle)

    clear(st)
    err1 = try do
      SmartWire.transaction(c, fn c -> SmartWire.execute!(c, "INSERT INTO t VALUES (3)"); raise "boom" end)
    rescue
      e -> e
    end
    check("an exception in the block goes on, the same exception", match?(%RuntimeError{message: "boom"}, err1), inspect(err1))
    check("and the driver sent ROLLBACK, never COMMIT", sent(st) == ["BEGIN", "INSERT INTO t VALUES (3)", "ROLLBACK"], inspect(sent(st)))
    check("the transaction is idle after the rollback", SmartWire.transaction_status(c) == :idle)

    clear(st)
    t = (try do SmartWire.transaction(c, fn _ -> throw(:out) end) catch :throw, v -> v end)
    check("a throw goes on and rolls back", t == :out and List.last(sent(st)) == "ROLLBACK", inspect(sent(st)))
    x = (try do SmartWire.transaction(c, fn _ -> exit(:bye) end) catch :exit, v -> v end)
    check("an exit goes on and rolls back", x == :bye and List.last(sent(st)) == "ROLLBACK", inspect(sent(st)))

    # A statement failed, the function caught the error: the end raises.
    clear(st)
    e = try do
      SmartWire.transaction(c, fn c ->
        {:error, _} = SmartWire.query(c, "FAIL 1")
        :caught
      end)
    rescue
      e in SmartWire.Error -> e
    end
    check("a failed statement that the block caught raises at the end with 40000",
          match?(%SmartWire.Error{sqlstate: "40000"}, e) and e.message =~ "rolled back, not committed", inspect(e))
    check("and COMMIT was never sent (ROLLBACK was)", "COMMIT" not in sent(st) and List.last(sent(st)) == "ROLLBACK", inspect(sent(st)))
    check("and the transaction is idle", SmartWire.transaction_status(c) == :idle)

    # Nested.
    clear(st)
    e = try do
      SmartWire.transaction(c, fn c -> SmartWire.transaction(c, fn _ -> :inner end) end)
    rescue
      e in SmartWire.Error -> e
    end
    check("a nested block raises and sends nothing for the inner block", is_struct(e, SmartWire.Error) and e.message =~ "nested", inspect(e))
    check("the outer block rolled back", sent(st) == ["BEGIN", "ROLLBACK"], inspect(sent(st)))

    # A transaction that is open before the block.
    {:ok, _} = SmartWire.query(c, "BEGIN")
    clear(st)
    e = try do
      SmartWire.transaction(c, fn _ -> :x end)
    rescue
      e in SmartWire.Error -> e
    end
    check("an open transaction before the block raises, and nothing is sent", is_struct(e, SmartWire.Error) and e.message =~ "already open (active)" and sent(st) == [], inspect({e, sent(st)}))
    {:ok, _} = SmartWire.query(c, "FAIL 2") |> then(fn r -> if match?({:error, _}, r), do: {:ok, r}, else: r end)
    check("and so does a failed one", (try do SmartWire.transaction(c, fn _ -> :x end) rescue e -> e end) |> Map.get(:message) =~ "already open (failed)")
    {:ok, _} = SmartWire.query(c, "ROLLBACK") |> then(fn r -> if match?({:ok, _}, r), do: r, else: {:ok, r} end)

    # Transaction text inside the block.
    clear(st)
    {:ok, r} = SmartWire.transaction(c, fn c ->
      clear(st)
      r = for sql <- ["COMMIT", "rollback", "BEGIN", "START TRANSACTION", "SELECT 1; COMMIT", "END", "ABORT"], do: SmartWire.query(c, sql)
      s = SmartWire.query(c, "SELECT 1")
      {r, s, sent(st)}
    end)
    {refused, ok_select, during} = r
    check("COMMIT, ROLLBACK, BEGIN, START, END and ABORT text is refused inside the block",
          Enum.all?(refused, &match?({:error, m} when is_binary(m), &1)) and Enum.all?(refused, fn {:error, m} -> m =~ "refused inside SmartWire.transaction/2" end), inspect(refused))
    check("nothing of it was sent", during == ["SELECT 1"], inspect(during))
    check("a normal statement runs inside the block", match?({:ok, _}, ok_select))
    check("query!/2 raises for it", (try do SmartWire.transaction(c, fn c -> SmartWire.query!(c, "COMMIT") end) rescue e -> e end) |> then(&(is_struct(&1, SmartWire.Error) and &1.message =~ "refused")))
    stream_err = try do
      SmartWire.transaction(c, fn c -> SmartWire.stream(c, "COMMIT") |> Enum.to_list() end)
    rescue
      e in SmartWire.Error -> e
    end
    check("a stream of COMMIT text is refused too", is_struct(stream_err, SmartWire.Error) and stream_err.message =~ "refused", inspect(stream_err))
    clear(st)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    {:ok, _} = SmartWire.query(c, "COMMIT")
    check("after the block COMMIT text works again", sent(st) == ["BEGIN", "COMMIT"], inspect(sent(st)))

    # A failed ROLLBACK after an exception: a warning, and the exception of the block goes on.
    SmartWire.close(c)
    {port2, st2} = server(fn sql -> if String.upcase(sql) == "ROLLBACK", do: {:send, err("rollback failed")} end)
    {:ok, c2} = connect(port2)
    flush_logs()
    e = try do
      SmartWire.transaction(c2, fn _ -> raise ArgumentError, "block error" end)
    rescue
      e -> e
    end
    check("a failed ROLLBACK does not hide the error of the block", match?(%ArgumentError{message: "block error"}, e), inspect(e))
    check("the failed ROLLBACK is a warning", logged?("ROLLBACK after"), inspect(drain_logs()))
    _ = st2
    SmartWire.close(c2)
    e = try do
      SmartWire.transaction(c2, fn _ -> :x end)
    rescue
      e in SmartWire.Error -> e
    end
    check("transaction/2 on a closed connection raises", is_struct(e, SmartWire.Error) and e.message =~ "closed", inspect(e))

    # ---------------------------------------------------------------- command_tag
    {port3, st3} = server()
    {:ok, c3} = connect(port3)
    {:ok, r} = SmartWire.query(c3, "INSERT INTO t VALUES (1)")
    check("the result has the command tag INSERT 0 5 and the count 5", r.command_tag == "INSERT 0 5" and r.update_count == 5, inspect(r))
    {:ok, r} = SmartWire.query(c3, "SELECT 1")
    check("a SELECT has the tag SELECT", r.command_tag == "SELECT", inspect(r))
    script(st3, fn _ -> {:send, ctag("INSERT 0 2") <> ctag("SELECT")} end)
    {:ok, rs} = SmartWire.query_multi(c3, "INSERT INTO t VALUES (1); SELECT 1")
    check("query_multi/2 gives each statement its tag", Enum.map(rs, & &1.command_tag) == ["INSERT 0 2", "SELECT"], inspect(rs))
    {:ok, r} = SmartWire.query(c3, "INSERT INTO t VALUES (1); SELECT 1")
    check("query/2 of several statements has the tag of the last statement", r.command_tag == "SELECT", inspect(r))
    script(st3, fn _ -> {:send, err("relation does not exist")} end)
    check("a failed statement gives no result and no tag", match?({:error, _}, SmartWire.query(c3, "SELECT 1")))
    check("a Result that was never filled has no tag", %SmartWire.Result{}.command_tag == nil)

    # ---------------------------------------------------------------- callproc/3
    script(st3, fn _ -> {:send, ctag("CALL")} end)
    clear(st3)
    {:ok, r} = SmartWire.callproc(c3, "my_proc", [1, "it's"])
    check("callproc/3 sends CALL name(values) with the values bound", sent(st3) == ["CALL my_proc( 1, 'it''s')"] and r.command_tag == "CALL", inspect(sent(st3)))
    clear(st3)
    {:ok, _} = SmartWire.callproc(c3, "admin.p")
    {:ok, _} = SmartWire.callproc(c3, ~s|"My Proc"|, [nil])
    {:ok, _} = SmartWire.callproc(c3, ~s|"A"."b""c"|)
    check("callproc/3 takes NAME, SCHEMA.NAME and a quoted part, and no parameters",
          sent(st3) == ["CALL admin.p()", ~s|CALL "My Proc"(NULL)|, ~s|CALL "A"."b""c"()|], inspect(sent(st3)))
    clear(st3)
    bad = ["p(); DROP TABLE t", "p;q", "a.b.c", "", "1p", "p --x", ~s|"a"b|, "p q"]
    rs = for n <- bad, do: SmartWire.callproc(c3, n, [1])
    check("a name that is not a procedure name is an error and nothing is sent",
          Enum.all?(rs, &match?({:error, m} when is_binary(m), &1)) and sent(st3) == [], inspect({rs, sent(st3)}))
    check("a name that is no text is an error", match?({:error, _}, SmartWire.callproc(c3, :p, [])))
    check("parameters that are no list are an error", match?({:error, _}, SmartWire.callproc(c3, "p", 5)) and sent(st3) == [])
    SmartWire.close(c3)

    # ---------------------------------------------------------------- on_connect
    {port4, st4} = server()
    parent = self()
    {:ok, c4} = connect(port4, on_connect: fn c -> send(parent, {:conn, c}); SmartWire.execute!(c, "INSERT INTO setup VALUES (1)") end)
    check("on_connect gets the open connection after the login and before connect returns",
          (receive do {:conn, got} -> got.sock == c4.sock after 0 -> false end) and "INSERT INTO setup VALUES (1)" in sent(st4), inspect(sent(st4)))
    SmartWire.close(c4)

    {port5, st5} = server()
    r = try do
      connect(port5, on_connect: fn c -> send(parent, {:conn, c}); raise "setup failed" end)
    rescue
      e -> e
    end
    got = receive do {:conn, g} -> g after 0 -> nil end
    check("a callback that raises: the error goes on", match?(%RuntimeError{message: "setup failed"}, r), inspect(r))
    check("and the connection is closed", got != nil and not SmartWire.open?(got))
    _ = st5

    {port6, _} = server()
    r = connect(port6, on_connect: fn c -> send(parent, {:conn, c}); SmartWire.query(c, "FAIL 1") end)
    got = receive do {:conn, g} -> g after 0 -> nil end
    check("a callback that returns {:error, reason} makes connect return an error", match?({:error, "on_connect failed: " <> _}, r), inspect(r))
    check("and the connection is closed", got != nil and not SmartWire.open?(got))

    {port7, _} = server()
    r = connect(port7, on_connect: fn c -> send(parent, {:conn, c}); SmartWire.query!(c, "BEGIN") end)
    got = receive do {:conn, g} -> g after 0 -> nil end
    check("a callback that leaves a transaction open is refused", match?({:error, "on_connect left a transaction open" <> _}, r), inspect(r))
    check("and the connection is closed", got != nil and not SmartWire.open?(got))

    {port8, st8} = server()
    {:ok, c8} = connect(port8, on_connect: fn c -> SmartWire.query!(c, "BEGIN"); SmartWire.query!(c, "COMMIT") end)
    check("a callback that ends its own transaction is fine", SmartWire.transaction_status(c8) == :idle and "COMMIT" in sent(st8))
    SmartWire.close(c8)

    {port9, st9} = server()
    for bad <- [:not_a_function, "fn", fn -> :x end, fn _, _ -> :x end] do
      r = connect(port9, on_connect: bad)
      check("on_connect #{inspect(bad)} is refused before any network I/O", match?({:error, "on_connect must be a function" <> _}, r) and log(st9) == [], inspect({r, log(st9)}))
    end

    IO.puts("pass api")
  end

  def flush_logs, do: drain_logs()

  def drain_logs(acc \\ []) do
    receive do
      {:log, ev} -> drain_logs([ev | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  def logged?(text) do
    receive do
      {:log, %{msg: {:string, m}}} -> if IO.iodata_to_binary(m) =~ text, do: true, else: logged?(text)
      {:log, %{msg: {f, a}}} when is_list(a) -> if :io_lib.format(f, a) |> IO.iodata_to_binary() =~ text, do: true, else: logged?(text)
      {:log, _} -> logged?(text)
    after
      200 -> false
    end
  end
end

ApiB1Test.run()
