# Regression test for issue #29: a load from a missing client file. The server
# sends 'l'; the client answers the version exchange. A file that cannot be
# opened must be answered with EXTAB_SOCK_ERROR (int32 2), never left unanswered (the server then
# waits for ever) and never DONE (reads as an empty file). Since #292 the frame
# is the fixed 12 bytes (see extab_error_292_test.exs). Real loopback socket driven through SmartWire.query/2 (the entry point
# a caller hits); the server side plays the bytes seen live. Plain-script
# convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

missing = "/tmp/sw29_missing_#{System.pid()}.dat"
{:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
{:ok, port} = :inet.port(lsock)
parent = self()

server =
  spawn_link(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    # the 'P' simple-query message: read to its NUL
    drain = fn drain, acc ->
      {:ok, b} = :gen_tcp.recv(s, 1, 10_000)
      if b == <<0>>, do: acc, else: drain.(drain, acc <> b)
    end
    _query = drain.(drain, <<>>)
    :ok = :gen_tcp.send(s, <<?l, 0::32, 0::32, missing::binary, 0, 1::32, 0::32, 8192::32>>)
    {:ok, <<1::signed-32>>} = :gen_tcp.recv(s, 4, 10_000)              # client version
    # #292: the frame is fixed and 12 bytes: status 2, "ER", "OR"
    {:ok, frame} = :gen_tcp.recv(s, 12, 10_000)
    # the server's own reply; the session stays open
    body = "ERROR: Transaction rolled back by client" <> <<0>>
    :ok = :gen_tcp.send(s, <<?E, 0::32, byte_size(body)::signed-32>> <> body <> <<?Z, 0::32, 0::signed-32>>)
    # any stray byte after the frame would show here
    rest = case :gen_tcp.recv(s, 0, 1_000) do {:ok, b} -> b; {:error, _} -> <<>> end
    :gen_tcp.close(s)
    send(parent, {:frame, frame, rest})
  end)

_ = server
{:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
conn = struct(SmartWire, transport: :gen_tcp, sock: sock, host: "test-host", database: "SYSTEM", user: "test-user")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end

{:error, err} = SmartWire.query(conn, "SELECT 1")

receive do
  {:frame, frame, rest} ->
    if frame != <<0, 0, 0, 2, 0, 2, "ER", 0, 2, "OR">>, do: fail.("frame: #{inspect(frame)}")
    if rest != <<>>, do: fail.("stray bytes after the frame: #{inspect(rest)}")
after
  10_000 -> fail.("server side never saw the frame")
end

for want <- ["external table load failed", "no such file or directory",
             "Transaction rolled back by client"] do
  if not String.contains?(err, want), do: fail.("error text lacks #{inspect(want)}: #{err}")
end

IO.puts("ok load_missing_file_sends_extab_error: #{err}")
IO.puts("[OK] extab_load_error_test")
