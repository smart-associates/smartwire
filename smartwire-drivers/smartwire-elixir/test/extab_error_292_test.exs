# Test for #292: a failed local-file load must answer with the fixed 12-byte
# EXTAB_ERROR frame 000000020002455200024f52 (status, int16 2 "ER", int16 2
# "OR"; no path, no errno, #51). NPS reads exactly 8 bytes after the status; a
# longer frame made it read byte 13 as a command and end the session. The
# driver then reads 'x', 'e', 'E', 'Z', keeps the connection and returns the
# local reason plus the server text. A guard cancels at half and at full drain
# deadline, then closes, when no 'Z' comes. Copy of Julia PR #291, Python
# PR #306.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Extab292Test do
  import ScriptedNps

  @frame <<0, 0, 0, 2, 0, 2, "ER", 0, 2, "OR">>

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #292 #{name}")
    else
      IO.puts("FAIL #292 #{name} #{detail}")
      System.halt(1)
    end
  end

  def load_request(path),
    do: <<?l, 0::32, 0::32, path::binary, 0, 1::32, 0::32, 8192::32>>

  # The server side of a load: read the client version, then the next 12 bytes
  # (the frame), report them, then send the server's own answer.
  def exchange(path, parent, reply) do
    {load_request(path),
     fn s ->
       {:ok, <<1::signed-32>>} = :gen_tcp.recv(s, 4, 5_000)
       frame = case :gen_tcp.recv(s, 12, 5_000) do {:ok, f} -> f; other -> other end
       # a stray 13th byte would show here
       extra = case :gen_tcp.recv(s, 0, 150) do {:ok, b} -> b; _ -> <<>> end
       send(parent, {:frame, frame, extra})
       if reply, do: :gen_tcp.send(s, "x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>> <> err("Transaction rolled back by client") <> z())
     end}
  end

  def got_frame do
    receive do
      {:frame, f, extra} -> {f, extra}
    after
      5_000 -> {nil, nil}
    end
  end

  def run do
    Logger.configure(level: :error)
    parent = self()
    missing = "/tmp/ex292_missing_#{System.pid()}.dat"
    {port, st} = start(fn
      "LOAD " <> _ -> {:exchange, elem(exchange(missing, parent, true), 0), elem(exchange(missing, parent, true), 1)}
      "SELECT boom" -> {:send, err("boom")}
      "BEGIN" -> {:send, ctag("BEGIN")}
      _ -> {:send, select1("1")}
    end)

    # 1. missing file
    {:ok, c} = connect(port)
    {:error, e} = SmartWire.query(c, "LOAD missing")
    {f, extra} = got_frame()
    check("frame is the fixed 12 bytes", f == @frame, inspect(f))
    check("no 13th byte", extra == <<>>, inspect(extra))
    check("frame has no path", not String.contains?(f, "ex292_missing"))
    check("error has local reason", e =~ "no such file or directory" and e =~ missing, e)
    check("error has server text", e =~ "Transaction rolled back by client", e)
    check("connection kept: next statement runs", match?({:ok, _}, SmartWire.query(c, "SELECT 1")))
    {:ok, _} = SmartWire.query(c, "SELECT 2")
    {:error, plain} = SmartWire.query(c, "SELECT boom")
    check("old reason cleared", not (plain =~ "external table load failed"), plain)

    # 2. a load failure inside BEGIN: never :active
    {:ok, _} = SmartWire.query(c, "BEGIN")
    check("BEGIN is active", SmartWire.transaction_status(c) == :active)
    {:error, _} = SmartWire.query(c, "LOAD in tx")
    got_frame()
    check("tx state after failed load is not :active", SmartWire.transaction_status(c) in [:failed, :idle],
      inspect(SmartWire.transaction_status(c)))

    # 3. refusal by local_data_dir: same frame, no detail to the server
    dir = Path.join(System.tmp_dir!(), "ex292_dir_#{System.pid()}")
    File.mkdir_p!(dir)
    {:ok, c2} = connect(port, local_data_dir: dir)
    {:error, e2} = SmartWire.query(c2, "LOAD refused")
    {f2, _} = got_frame()
    check("refusal sends the fixed frame", f2 == @frame, inspect(f2))
    check("refusal keeps the detail local", e2 =~ "outside the configured local_data_dir", e2)
    check("refusal keeps the connection", match?({:ok, _}, SmartWire.query(c2, "SELECT 1")))
    File.rm_rf!(dir)

    # 4. guard: the server sends no 'Z'. Cancel at half and full deadline, then close.
    Application.put_env(:smart_wire, :cancel_drain_ms, 800)
    SmartWire.query(c, "ROLLBACK")
    script(st, fn _ -> {:exchange, elem(exchange(missing, parent, false), 0), elem(exchange(missing, parent, false), 1)} end)
    {:ok, c3} = connect(port)
    clear(st)
    t0 = System.monotonic_time(:millisecond)
    {:error, e3} = SmartWire.query(c3, "LOAD silent")
    dt = System.monotonic_time(:millisecond) - t0
    got_frame()
    cancels = Enum.count(seen(st), &(&1 == "CANCEL"))
    check("guard sends 2 cancels (half and full)", cancels == 2, "cancels=#{cancels} seen=#{inspect(seen(st))}")
    check("guard ends near the deadline", dt >= 700 and dt < 4_000, "dt=#{dt}")
    check("guard error names the cause", e3 =~ "did not end", e3)
    check("guard error keeps the local reason (#336)", e3 =~ "no such file or directory" and e3 =~ missing, e3)
    check("guard error starts with the load failure (#336)", String.starts_with?(e3, "external table load failed"), e3)
    check("guard closes the connection", SmartWire.query(c3, "SELECT 1") == {:error, "connection is closed"})
    IO.puts("[OK] extab_error_292_test")
  end
end

Extab292Test.run()
