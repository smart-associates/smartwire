# Regression test for #122: a directory on an unload path that a co-user
# swaps for a symlink to outside local_data_dir, after the containment
# check, must not make the driver create or write a file there. Erlang has no
# openat, so a write below a subdirectory is refused; a write directly in the
# root still works. A loopback fake server plays the appliance; the
# entry point is SmartWire.query/2. Dummy data only. Erlang has no O_NOFOLLOW
# and cannot fstat an opened file, so the check is lstat before and after the
# open: best effort, not race free (see open_ext_file in lib/smart_wire.ex).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

pid = System.pid()
base = "/tmp/sw122_#{pid}"
root = base <> "/root"
outside = base <> "/outside"
for d <- [root, outside], do: File.mkdir_p!(d)
secret = outside <> "/secret.dat"
File.write!(secret, "DUMMY-SECRET-123")

ready = <<?Z, 0::32, 0::32>>

# Run one conversation. `script.(sock)` plays the server after it read the
# query; returns {query_result, server_reply}.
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

load_script = fn path ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?l, 0::32, 0::32, path::binary, 0, 1::32, 0::32, 4096::signed-32>>)
    <<1::signed-32>> = recv.(s, 4)
    <<status::signed-32>> = recv.(s, 4)

    cond do
      status == 2 ->
        <<ml::16>> = recv.(s, 2); msg = recv.(s, ml)
        <<ol::16>> = recv.(s, 2); obj = recv.(s, ol)
        body = "ERROR: rolled back" <> <<0>>
        :gen_tcp.send(s, <<?E, 0::32, byte_size(body)::signed-32>> <> body)
        {:error_frame, msg, obj}

      status == 1 ->
        <<n::signed-32>> = recv.(s, 4)
        data = recv.(s, n)
        <<done::signed-32>> = recv.(s, 4)
        :gen_tcp.send(s, ready)
        {:data, data, done}

      true ->
        :gen_tcp.send(s, ready)
        :done
    end
  end
end

unload_script = fn path ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?u, 0::32, 0::80, 0::128, (byte_size(path) + 1)::signed-32>> <> path <> <<0>>)
    {:ok, <<0::32>>} = :gen_tcp.recv(s, 4, 30_000)
    :ok = :gen_tcp.send(s, <<?U, 0::32, 0::32, 1::signed-32, 5::signed-32, "UNLD!", 3::signed-32>>)
    :ok = :gen_tcp.send(s, ready)
    :ok
  end
end

opts = [local_data_dir: root]
sub = root <> "/sub"
File.mkdir_p!(sub)

# 1. parent swapped for a symlink to outside: refused, nothing outside
File.rename!(sub, root <> "/sub.old")
File.ln_s!(outside, sub)
{res, _} = run.(opts, unload_script.(sub <> "/unload.dat"))
# (the query entry runs the #48 check after the swap, so either refusal is right)
check.(match?({:error, _}, res), "#122 unload through a swapped parent must be refused: #{inspect(res)}")
check.(not File.exists?(outside <> "/unload.dat"), "#122 a file was created outside local_data_dir")
IO.puts("ok #122 unload through a swapped parent refused, no file outside")
File.rm!(sub)
File.rename!(root <> "/sub.old", sub)

# 2. below a subdirectory with no swap: refused too (no descriptor walk)
{res, _} = run.(opts, unload_script.(sub <> "/ok.dat"))
check.(match?({:error, _}, res) and inspect(res) =~ "#122" and not File.exists?(sub <> "/ok.dat"),
  "#122 subdirectory write must be refused by the #122 rule: #{inspect(res)}")
IO.puts("ok #122 subdirectory write refused")

# 3. control: directly in the root
{res, _} = run.(opts, unload_script.(root <> "/top.dat"))
check.(match?({:ok, _}, res) and File.read(root <> "/top.dat") == {:ok, "UNLD!"}, "#122 control: write in the root: #{inspect(res)}")
IO.puts("ok #122 control: write directly in the root")

File.rm_rf!(base)
IO.puts("[OK] exttab_parent_swap_122_test")
