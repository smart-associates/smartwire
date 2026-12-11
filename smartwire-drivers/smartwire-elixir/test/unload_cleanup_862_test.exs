# Regression tests for #862: a failed unload left a 0-byte or partial file,
# and the #656 no-overwrite rule then refused the retry. The driver now
# removes the file that this statement created by an exclusive create when
# the statement fails, but only when the name still points at that file
# (lstat: type, inode, device). A loopback fake server plays the appliance;
# the entry point is SmartWire.query/2. Dummy data only.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Logger.configure(level: :error)

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

base = "/tmp/sw862_#{System.pid()}"
File.rm_rf!(base)
File.mkdir_p!(base)
ready = <<?Z, 0::32, 0::32>>
text = "ERROR:  External Table : count of bad input rows reached maxerrors limit"

# Run one conversation. `script.(sock)` plays the server after it read the
# query. `setup` runs in the query process (process-dictionary test hooks).
run = fn opts, script, setup ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)

  spawn_link(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    drain = fn drain ->
      {:ok, b} = :gen_tcp.recv(s, 1, 10_000)
      if b != <<0>>, do: drain.(drain)
    end
    drain.(drain)
    script.(s)
    :gen_tcp.close(s)
  end)

  {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
  conn = struct(SmartWire, [transport: :gen_tcp, sock: sock, host: "h", database: "d", user: "u"] ++ opts)
  t = Task.async(fn -> setup.(); SmartWire.query(conn, "SELECT 1") end)
  r = case Task.yield(t, 15_000) || Task.shutdown(t, :brutal_kill) do
    {:ok, r} -> r
    _ -> :timeout
  end
  :gen_tcp.close(lsock)
  r
end

unload = fn path, fail? ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?u, 0::32, 0::80, 0::128, (byte_size(path) + 1)::signed-32>> <> path <> <<0>>)
    {:ok, <<0::32>>} = :gen_tcp.recv(s, 4, 30_000)
    :ok = :gen_tcp.send(s, <<?U, 0::32, 0::32, 1::signed-32, 4::signed-32, "1|a\n", 3::signed-32>>)
    if fail? do
      body = text <> <<0>>
      :ok = :gen_tcp.send(s, <<?E, 0::32, byte_size(body)::signed-32>> <> body <> ready)
    else
      :ok = :gen_tcp.send(s, <<?C, 0::32, 11::signed-32, "INSERT 0 1", 0>> <> ready)
    end
  end
end

none = fn -> :ok end

# ---- a failed unload removes its file; the retry succeeds -------------------
for opts <- [[], [local_data_dir: base]] do
  target = base <> "/out.dat"
  res = run.(opts, unload.(target, true), none)
  check.(match?({:error, "ERROR:  External Table" <> _}, res), "the server error must be the error: #{inspect(res)}")
  check.(File.lstat(target) |> elem(0) == :error, "the failed unload left the file (#{inspect(opts)})")
  res = run.(opts, unload.(target, false), none)
  check.(match?({:ok, _}, res), "the retry failed: #{inspect(res)}")
  check.(File.read(target) == {:ok, "1|a\n"}, "the retry did not write the file")
  File.rm!(target)
end
IO.puts("ok #862 failed unload: file removed, retry succeeds")

# ---- a swapped name stays ----------------------------------------------------
target = base <> "/swap.dat"
swap = fn ->
  Process.put({SmartWire, :ext_test_hook}, fn
    :before_cleanup, p ->
      File.rename!(p, p <> ".moved")
      File.write!(p, "other\n")
    _, _ -> :ok
  end)
end
res = run.([], unload.(target, true), swap)
check.(match?({:error, _}, res), "no error: #{inspect(res)}")
check.(File.read(target) == {:ok, "other\n"}, "the swapped file was changed")
check.(File.exists?(target <> ".moved"), "the created file was removed under its new name")
IO.puts("ok #862 swapped name: the other file stays")

# ---- unload_overwrite keeps the file ----------------------------------------
target = base <> "/ow.dat"
File.write!(target, "old\n")
res = run.([unload_overwrite: true], unload.(target, true), none)
check.(match?({:error, _}, res) and File.exists?(target), "overwrite mode removed the file: #{inspect(res)}")
IO.puts("ok #862 unload_overwrite: the file stays")

# ---- a failed removal is in the error text ----------------------------------
target = base <> "/rm.dat"
no_rm = fn -> Process.put({SmartWire, :ext_test_rm}, fn _ -> {:error, :eacces} end) end
res = run.([], unload.(target, true), no_rm)
check.(match?({:error, "ERROR:  External Table" <> _}, res), "the server error must stay first: #{inspect(res)}")
{:error, msg} = res
check.(msg =~ "could not remove" and msg =~ target, "the removal failure is hidden: #{msg}")
IO.puts("ok #862 failed removal: in the error text")

# ---- (#862 review) a later statement error keeps the earlier good file -----
target = base <> "/two.dat"
two = fn s ->
  :ok = :gen_tcp.send(s, <<?u, 0::32, 0::80, 0::128, (byte_size(target) + 1)::signed-32>> <> target <> <<0>>)
  {:ok, <<0::32>>} = :gen_tcp.recv(s, 4, 30_000)
  :ok = :gen_tcp.send(s, <<?U, 0::32, 0::32, 1::signed-32, 4::signed-32, "1|a\n", 3::signed-32>>)
  body = "ERROR:  division by zero" <> <<0>>
  :ok = :gen_tcp.send(s, <<?C, 0::32, 11::signed-32, "INSERT 0 1", 0>> <>
                         <<?E, 0::32, byte_size(body)::signed-32>> <> body <> ready)
end
res = run.([], two, none)
check.(match?({:error, _}, res), "no error: #{inspect(res)}")
check.(File.read(target) == {:ok, "1|a\n"}, "the good unload file of the earlier statement was removed")
IO.puts("ok #862 later statement fails: the earlier good file stays")

# ---- (#862 review) Windows: no inode, so no removal; the error says so ------
target = base <> "/win.dat"
win = fn -> Process.put({SmartWire, :ext_test_os}, {:win32, :nt}) end
res = run.([], unload.(target, true), win)
{:error, msg} = res
check.(msg =~ "did not remove" and msg =~ target, "the Windows limit is not in the error: #{msg}")
check.(File.exists?(target), "the file was removed on Windows")
IO.puts("ok #862 Windows: the file stays, the error names it")

File.rm_rf!(base)
IO.puts("[OK] unload_cleanup_862_test")
