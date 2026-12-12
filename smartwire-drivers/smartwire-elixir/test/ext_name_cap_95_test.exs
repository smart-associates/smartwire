# Regression test for #95: the NUL-terminated external-table names ('l' load
# file, 'e' log file) are capped at 65536 bytes, and the 'e' log-directory
# length must be 0..65536. A loopback fake server plays the appliance; the
# entry point is SmartWire.query/2. Plain-script convention (no ExUnit).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

run = fn payload ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)

  spawn_link(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    drain = fn drain ->
      {:ok, b} = :gen_tcp.recv(s, 1, 10_000)
      if b != <<0>>, do: drain.(drain)
    end
    drain.(drain)
    :gen_tcp.send(s, payload)
    # keep the socket open: a driver without the cap waits for more bytes
    Process.sleep(20_000)
  end)

  {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
  conn = struct(SmartWire, transport: :gen_tcp, sock: sock, host: "h", database: "d", user: "u")
  t = Task.async(fn -> SmartWire.query(conn, "SELECT 1") end)
  r = case Task.yield(t, 15_000) || Task.shutdown(t, :brutal_kill) do
    {:ok, r} -> r
    _ -> :timeout
  end
  :gen_tcp.close(lsock)
  r
end

long = :binary.copy("A", 70_000)

cases = [
  {"'l' load name", <<?l, 0::32, 0::32>> <> long, "external-table name longer than 65536"},
  {"'e' log name", <<?e, 0::32, 2::signed-32, "/", 0>> <> long, "external-table name longer than 65536"},
  {"'e' dir length 70000", <<?e, 0::32, 70_000::signed-32>>, "log directory length 70000 out of range"},
  {"'e' dir length -1", <<?e, 0::32, -1::signed-32>>, "log directory length -1 out of range"}
]

for {label, payload, want} <- cases do
  r = run.(payload)
  check.(match?({:error, _}, r) and String.contains?(elem(r, 1), want),
         "#{label}: must be refused with \"#{want}\", got #{inspect(r) |> String.slice(0, 200)}")
  IO.puts("ok #95 #{label} refused")
end

IO.puts("[OK] ext_name_cap_95_test")
