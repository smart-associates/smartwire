# Test for #755: a port outside 1..65535, or not an integer, must give
# {:error, text} before any network I/O. Before the fix the error was the
# internal function_clause tuple of :gen_tcp.connect/4, and 0 was dialled.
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

for bad <- [70_000, 65_536, 0, -1, "5480", 5480.0, nil] do
  r =
    SmartWire.connect(host: "127.0.0.1", port: bad, database: "D", user: "u", password: "p",
                      timeout: 2_000)

  check.(match?({:error, "port must be an integer from 1 to 65535 (got " <> _}, r),
         "port #{inspect(bad)}: text error expected, got #{inspect(r)}")
end

Process.sleep(200)
check.(Agent.get(hits, & &1) == 0, "no connection may be opened for a bad port, got #{Agent.get(hits, & &1)}")

# Control: a valid port passes the check and dials.
_ = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p", timeout: 2_000)
Process.sleep(200)
check.(Agent.get(hits, & &1) >= 1, "a valid port must pass the check and dial")
IO.puts("[OK] port_range_755_test: 70000, 65536, 0, -1, \"5480\", 5480.0 and nil refused before any I/O")
