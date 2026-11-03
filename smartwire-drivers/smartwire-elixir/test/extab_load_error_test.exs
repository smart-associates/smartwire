# Regression test for issue #29: a load from a missing client file. The server
# sends 'l'; the client answers the version exchange. A file that cannot be
# opened must be answered with EXTAB_SOCK_ERROR (int32 2) + message + object
# (each an int16 length and the bytes), never left unanswered (the server then
# waits for ever) and never DONE (reads as an empty file). The server then ends
# the session: the connection must be closed and the next call must fail at
# once. Real loopback socket driven through SmartWire.query/2 (the entry point
# a caller hits); the server side plays the bytes seen live. Plain-script
# convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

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
    {:ok, <<status::signed-32>>} = :gen_tcp.recv(s, 4, 10_000)
    {:ok, <<mlen::16>>} = :gen_tcp.recv(s, 2, 10_000)
    {:ok, msg} = :gen_tcp.recv(s, mlen, 10_000)
    {:ok, <<olen::16>>} = :gen_tcp.recv(s, 2, 10_000)
    {:ok, obj} = :gen_tcp.recv(s, olen, 10_000)
    # the server's own reply, then the end of the session
    body = "ERROR: Transaction rolled back by client" <> <<0>>
    :ok = :gen_tcp.send(s, <<?E, 0::32, byte_size(body)::signed-32>> <> body)
    # any stray byte after the frame would show here until the client closes
    rest = case :gen_tcp.recv(s, 0, 5_000) do {:ok, b} -> b; {:error, _} -> <<>> end
    :gen_tcp.close(s)
    send(parent, {:frame, status, msg, obj, rest})
  end)

_ = server
{:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
conn = struct(SmartWire, transport: :gen_tcp, sock: sock, host: "test-host", database: "SYSTEM", user: "test-user")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end

{:error, err} = SmartWire.query(conn, "SELECT 1")

receive do
  {:frame, status, msg, obj, rest} ->
    if status != 2, do: fail.("status must be EXTAB_SOCK_ERROR (2), not DONE (3): #{status}")
    if not String.contains?(msg, "no such file or directory"), do: fail.("message: #{msg}")
    if obj != missing, do: fail.("object must be the file name: #{obj}")
    if rest != <<>>, do: fail.("stray bytes after the frame: #{inspect(rest)}")
after
  10_000 -> fail.("server side never saw the frame")
end

for want <- ["external table load failed", "no such file or directory",
             "Transaction rolled back by client"] do
  if not String.contains?(err, want), do: fail.("error text lacks #{inspect(want)}: #{err}")
end

# the connection is closed: the next call fails at once, never a hang
t0 = System.monotonic_time(:millisecond)
case SmartWire.query(conn, "SELECT 1") do
  {:error, "connection is closed"} -> :ok
  other -> fail.("next call must fail with a closed-connection error, got #{inspect(other)}")
end
if System.monotonic_time(:millisecond) - t0 > 2000, do: fail.("next call was slow")

IO.puts("ok load_missing_file_sends_extab_error_and_closes: #{err}")
IO.puts("[OK] extab_load_error_test")
