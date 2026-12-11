# Regression tests for #44 (external-table block_size bounds) and #48
# (:local_data_dir containment for the server-named 'u', 'l' and 'e' files).
# A loopback fake server plays the appliance; the entry point is
# SmartWire.query/2, which is what a caller hits. Plain-script convention (no
# ExUnit dependency). Dummy data only.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

pid = System.pid()
base = "/tmp/sw4448_#{pid}"
allowed = base <> "/allowed"
sibling = base <> "/allowedevil"
outside = base <> "/outside"
for d <- [allowed, sibling, outside], do: File.mkdir_p!(d)
File.write!(outside <> "/secret.dat", "DUMMY-SECRET-123")
File.write!(allowed <> "/ok.dat", "inside-data")
File.write!(sibling <> "/s.dat", "DUMMY-SIBLING")
File.ln_s!(outside, allowed <> "/escape")   # symlink pointing out of the directory

ready = <<?Z, 0::32, 0::32>>

# Run one conversation. `script.(sock)` plays the server after it read the
# query; returns {query_result, server_reply} where server_reply is whatever
# `script` returned.
run = fn opts, script ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()

  spawn_link(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    drain = fn drain ->
      {:ok, b} = :gen_tcp.recv(s, 1, 10_000)
      if b != <<0>>, do: drain.(drain)
    end
    drain.(drain)
    reply = script.(s)
    :gen_tcp.close(s)
    send(parent, {:reply, reply})
  end)

  {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
  conn = struct(SmartWire, [transport: :gen_tcp, sock: sock, host: "h", database: "d", user: "u"] ++ opts)
  t = Task.async(fn -> SmartWire.query(conn, "SELECT 1") end)

  result =
    case Task.yield(t, 15_000) || Task.shutdown(t, :brutal_kill) do
      {:ok, r} -> r
      _ -> :timeout
    end

  reply = receive do {:reply, r} -> r after 10_000 -> :no_reply end
  :gen_tcp.close(lsock)
  {result, reply}
end

recv = fn s, n -> {:ok, b} = :gen_tcp.recv(s, n, 5_000); b end

# ---- #44: block size must be 1..16 MiB -------------------------------------
load_script = fn path, bs, with_data ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?l, 0::32, 0::32, path::binary, 0, 1::32, 0::32, bs::signed-32>>)
    <<1::signed-32>> = recv.(s, 4)
    <<status::signed-32>> = recv.(s, 4)

    cond do
      status == 2 ->
        <<ml::16>> = recv.(s, 2); msg = recv.(s, ml)
        <<ol::16>> = recv.(s, 2); obj = recv.(s, ol)
        body = "ERROR: rolled back" <> <<0>>
        # #292: the server answers the fixed frame with E and Z; the session stays
        :gen_tcp.send(s, <<?E, 0::32, byte_size(body)::signed-32>> <> body <> ready)
        {:error_frame, msg, obj}

      status == 1 and with_data ->
        <<n::signed-32>> = recv.(s, 4)
        data = recv.(s, n)
        <<done::signed-32>> = recv.(s, 4)
        :gen_tcp.send(s, ready)
        {:data, data, done}

      status == 3 ->
        :gen_tcp.send(s, ready)
        :done

      true ->
        :unexpected
    end
  end
end

file = base <> "/dummy.dat"
File.write!(file, "dummy-data")

for bs <- [0, -1, 16 * 1024 * 1024 + 1] do
  {res, reply} = run.([], load_script.(file, bs, true))
  check.(res != :timeout, "block_size #{bs}: the driver must not loop")
  check.(match?({:error, "external table load failed: invalid block size" <> _}, res),
         "block_size #{bs}: must return the block size error, got #{inspect(res)}")
  check.(match?({:error_frame, "ER", "OR"}, reply),
         "block_size #{bs}: must answer EXTAB_SOCK_ERROR with no data, got #{inspect(reply)}")
  IO.puts("ok block_size #{bs} refused")
end

{res, reply} = run.([], load_script.(file, 4096, true))
check.(match?({:ok, _}, res), "control block_size 4096 must succeed, got #{inspect(res)}")
check.(reply == {:data, "dummy-data", 3}, "control: DATA then DONE expected, got #{inspect(reply)}")
IO.puts("ok control block_size 4096 sends data")

# ---- #48: local_data_dir containment ---------------------------------------
opts = [local_data_dir: allowed]

# 'l': a file inside is uploaded; every escape gets an EXTAB_ERROR frame (#51)
# with NO data.
{res, reply} = run.(opts, load_script.(allowed <> "/ok.dat", 4096, true))
check.(match?({:ok, _}, res), "load inside local_data_dir must work, got #{inspect(res)}")
check.(reply == {:data, "inside-data", 3}, "load inside: DATA then DONE, got #{inspect(reply)}")
IO.puts("ok 'l' inside local_data_dir uploads")

escapes = [
  {"outside", outside <> "/secret.dat"},
  {"sibling sharing the prefix", sibling <> "/s.dat"},
  {"..-traversal", allowed <> "/../outside/secret.dat"},
  {"symlink pointing out", allowed <> "/escape/secret.dat"},
  {"missing parent", allowed <> "/nodir/x.dat"}
]

for {label, path} <- escapes do
  {res, reply} = run.(opts, load_script.(path, 4096, true))
  # (#51) a refused load is an EXTAB_ERROR with a fixed message, never DONE
  check.(reply == {:error_frame, "ER", "OR"},
         "'l' #{label}: the client must send the exact policy frame and no data, got #{inspect(reply)}")
  check.(match?({:error, "external table load failed: external-table path refused" <> _}, res),
         "'l' #{label}: statement must fail with the local detail, got #{inspect(res)}")
  IO.puts("ok 'l' #{label} refused, no data sent")
end

# 'u': the unload body must NOT land outside; inside it is written.
unload_script = fn path ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?u, 0::32, 0::80, 0::128, (byte_size(path) + 1)::signed-32>> <> path <> <<0>>)
    <<0::32>> = recv.(s, 4)  # ack
    :ok = :gen_tcp.send(s, <<?U, 0::32, 0::32, 1::signed-32, 5::signed-32, "UNLD!", 3::signed-32>>)
    :ok = :gen_tcp.send(s, ready)
    :ok
  end
end

target = allowed <> "/unload.dat"
{res, _} = run.(opts, unload_script.(target))
check.(match?({:ok, _}, res), "unload inside must work, got #{inspect(res)}")
check.(File.read(target) == {:ok, "UNLD!"}, "unload inside must write the data")
IO.puts("ok 'u' inside local_data_dir written")

for {label, path} <- [{"outside", outside <> "/unload.dat"},
                      {"sibling sharing the prefix", sibling <> "/unload.dat"},
                      {"..-traversal", allowed <> "/../outside/unload.dat"},
                      {"symlink pointing out", allowed <> "/escape/unload.dat"}] do
  {res, _} = run.(opts, unload_script.(path))
  check.(match?({:error, "external-table path refused" <> _}, res),
         "'u' #{label}: statement must fail with a refusal, got #{inspect(res)}")
  check.(not File.exists?(outside <> "/unload.dat") and not File.exists?(sibling <> "/unload.dat"),
         "'u' #{label}: nothing may be written outside")
  IO.puts("ok 'u' #{label} refused, nothing written")
end

# 'e': the log file (dir + name + suffix).
log_script = fn dir, name ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?e, 0::32, (byte_size(dir) + 1)::signed-32>> <> dir <> <<0>> <>
                           name <> <<0, 1::signed-32, 3::signed-32, "LOG", 0::signed-32>>)
    :ok = :gen_tcp.send(s, ready)
    :ok
  end
end

{res, _} = run.(opts, log_script.(allowed, "q"))
check.(match?({:ok, _}, res), "log inside must work, got #{inspect(res)}")
check.(File.read(allowed <> "/q.nzlog") == {:ok, "LOG"}, "log inside must be written")
IO.puts("ok 'e' inside local_data_dir written")

for {label, dir} <- [{"outside", outside}, {"sibling sharing the prefix", sibling},
                     {"symlink pointing out", allowed <> "/escape"}] do
  {res, _} = run.(opts, log_script.(dir, "evil"))
  # (#523) The 'e' frame is the server's load LOG, a courtesy file. A log
  # directory outside local_data_dir is no longer a refusal that fails a
  # committed load: the log is redirected inside. Like Go #333, the guard is
  # that nothing is written outside. DATA paths ('u', 'l') are still refused.
  check.(match?({:ok, _}, res), "'e' #{label}: the load must not fail for a log, got #{inspect(res)}")
  check.(not File.exists?(outside <> "/evil.nzlog") and not File.exists?(sibling <> "/evil.nzlog"),
         "'e' #{label}: nothing may be written outside")
  IO.puts("ok 'e' #{label} redirected inside, nothing written outside")
end

# Without the option the old behaviour is unchanged (no containment).
{res, reply} = run.([], load_script.(outside <> "/secret.dat", 4096, true))
check.(match?({:ok, _}, res) and reply == {:data, "DUMMY-SECRET-123", 3},
       "no local_data_dir: behaviour must be unchanged, got #{inspect({res, reply})}")
IO.puts("ok no local_data_dir leaves behaviour unchanged")

# An unresolvable local_data_dir refuses everything (fail closed).
{res, reply} = run.([local_data_dir: base <> "/nonexistent"], load_script.(file, 4096, true))
check.(reply == {:error_frame, "ER", "OR"} and
         match?({:error, "external table load failed: external-table containment" <> _}, res),
       "unresolvable local_data_dir must fail closed, got #{inspect({res, reply})}")
IO.puts("ok unresolvable local_data_dir fails closed")

File.rm_rf!(base)
IO.puts("[OK] security_44_48_test")
