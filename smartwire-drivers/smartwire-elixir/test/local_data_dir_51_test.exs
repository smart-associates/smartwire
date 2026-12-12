# Regression tests for #51: local_data_dir must refuse a symlink or a hard link
# at the final path component. A loopback fake server plays the appliance; the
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
base = "/tmp/sw51_#{pid}"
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
        # #292: the server answers the fixed frame with E and Z; the session stays
        :gen_tcp.send(s, <<?E, 0::32, byte_size(body)::signed-32>> <> body <> ready)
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

# ---- controls: plain file and FIFO inside the root still work ---------------
File.write!(root <> "/in.dat", "HELLO")
{res, reply} = run.(opts, load_script.(root <> "/in.dat"))
check.(match?({:ok, _}, res) and reply == {:data, "HELLO", 3}, "load of a plain file must work: #{inspect({res, reply})}")
IO.puts("ok #51 control: load of a plain file")

{res, _} = run.(opts, unload_script.(root <> "/plain.dat"))
check.(match?({:ok, _}, res) and File.read(root <> "/plain.dat") == {:ok, "UNLD!"}, "unload to a plain file must work: #{inspect(res)}")
IO.puts("ok #51 control: unload to a plain file")

fifo = root <> "/out.fifo"
{_, 0} = System.cmd("mkfifo", [fifo])
reader = Task.async(fn -> System.cmd("cat", [fifo]) end)
Process.sleep(1000)
{res, _} = run.(opts, unload_script.(fifo))
{got, 0} = Task.await(reader, 15_000)
check.(match?({:ok, _}, res) and got == "UNLD!", "unload to a FIFO must work: #{inspect({res, got})}")
IO.puts("ok #51 control: unload to a FIFO")

# ---- symlink at the final component, pointing outside ------------------------
File.ln_s!(secret, root <> "/link.dat")
{res, reply} = run.(opts, load_script.(root <> "/link.dat"))
check.(match?({:error, "external table load failed" <> _}, res) and reply == {:error_frame, "ER", "OR"},
       "load through a final symlink must send EXTAB_ERROR and no data: #{inspect({res, reply})}")
IO.puts("ok #51 load: final symlink refused")

{res, _} = run.(opts, unload_script.(root <> "/link.dat"))
check.(match?({:error, "external-table path refused" <> _}, res), "unload through a final symlink must be refused: #{inspect(res)}")
check.(File.read(secret) == {:ok, "DUMMY-SECRET-123"}, "unload through a final symlink must not write the target")
IO.puts("ok #51 unload: final symlink refused")

File.ln_s!(outside <> "/victim.dat", root <> "/dangling.dat")
{res, _} = run.(opts, unload_script.(root <> "/dangling.dat"))
check.(match?({:error, "external-table path refused" <> _}, res) and not File.exists?(outside <> "/victim.dat"),
       "unload through a dangling symlink must not create the target")
IO.puts("ok #51 unload: dangling symlink refused")

# ---- hard link to a file outside ----------------------------------------------
case File.ln(secret, root <> "/hard.dat") do
  :ok ->
    {res, reply} = run.(opts, load_script.(root <> "/hard.dat"))
    check.(match?({:error, "external table load failed" <> _}, res) and reply == {:error_frame, "ER", "OR"},
           "load of a hard link must send EXTAB_ERROR and no data: #{inspect({res, reply})}")
    IO.puts("ok #51 load: hard link refused")
    # (#656) unload_overwrite: the hard-link guard must still fire on an
    # existing name when the caller allows a replace.
    {res, _} = run.([unload_overwrite: true] ++ opts, unload_script.(root <> "/hard.dat"))
    check.(match?({:error, "external-table path refused" <> _}, res), "unload to a hard link must be refused: #{inspect(res)}")
    check.(File.read(secret) == {:ok, "DUMMY-SECRET-123"}, "unload to a hard link must not write the outside file")
    IO.puts("ok #51 unload: hard link refused")

  other ->
    IO.puts("SKIP hard link tests: #{inspect(other)}")
end

# ---- unset local_data_dir: behaviour unchanged ---------------------------------
{res, reply} = run.([], load_script.(root <> "/link.dat"))
check.(match?({:ok, _}, res) and reply == {:data, "DUMMY-SECRET-123", 3}, "unset local_data_dir must still follow a symlink: #{inspect({res, reply})}")
IO.puts("ok #51 unset local_data_dir: unchanged")

File.rm_rf!(base)
IO.puts("[OK] local_data_dir_51_test")
