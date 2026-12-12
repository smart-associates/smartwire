# Test for #238: a security_level outside 0..3 must be refused before any
# network I/O. Before the fix the driver sent the value to the server: -1
# went out as 0xFFFFFFFF and 4 got an 'E' frame, after a TCP connect and the
# database name were already sent.
#
# Offline: a loopback listener counts the connections it accepts.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

{:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
{:ok, port} = :inet.port(l)
{:ok, hits} = Agent.start(fn -> 0 end)

spawn(fn ->
  Stream.repeatedly(fn -> :gen_tcp.accept(l) end)
  |> Enum.each(fn
    {:ok, s} -> Agent.update(hits, &(&1 + 1)); :gen_tcp.close(s)
    _ -> :ok
  end)
end)

for bad <- [-1, 4, 9, "2", 2.0, nil, :tls] do
  r =
    SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p",
                      security_level: bad, timeout: 2_000)

  check.(match?({:error, "security_level must be 0, 1, 2 or 3" <> _}, r),
         "security_level #{inspect(bad)}: error expected, got #{inspect(r)}")
end

Process.sleep(200)
check.(Agent.get(hits, & &1) == 0, "no connection may be opened for a bad security_level, got #{Agent.get(hits, & &1)}")
IO.puts("[OK] security_level_238_test: -1, 4, 9, \"2\", 2.0, nil and :tls refused before any I/O")
