# Regression test (#523): with local_data_dir set, a good external-table load
# returned {:error, "path refused"} after the server had committed the rows.
# The server sends its load log (.nzlog) for a directory of its own (/tmp by
# default), outside local_data_dir. The driver now writes the log under the
# same base name INSIDE local_data_dir, and skips a log that it cannot write
# with a Logger warning. The load never fails for the log (Go #333 / PR #361).
# A loopback fake server plays the appliance.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
ExUnit.start(autorun: false)

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

base = "/tmp/sw523_#{System.pid()}"
root = base <> "/root"
File.mkdir_p!(root)

# 'e' frame: log directory (NUL counted), log file name, type 1, one chunk, end.
logframe = fn dir, name, content ->
  <<?e, 0::32, (byte_size(dir) + 1)::signed-32, dir::binary, 0, name::binary, 0, 1::signed-32,
    byte_size(content)::signed-32, content::binary, 0::signed-32>>
end

tag = fn t -> <<?C, 0::32, (byte_size(t) + 1)::signed-32, t::binary, 0>> end
ready = <<?Z, 0::32, 0::32>>

run = fn frames ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)

  spawn_link(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    drain = fn drain ->
      {:ok, b} = :gen_tcp.recv(s, 1, 10_000)
      if b != <<0>>, do: drain.(drain)
    end
    drain.(drain)
    :ok = :gen_tcp.send(s, frames)
    Process.sleep(500)
    :gen_tcp.close(s)
  end)

  {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
  conn = struct(SmartWire, transport: :gen_tcp, sock: sock, host: "h", database: "d", user: "u",
                           local_data_dir: root)
  t = Task.async(fn -> SmartWire.query(conn, "insert into t select * from external 'x'") end)
  r = Task.await(t, 15_000)
  :gen_tcp.close(lsock)
  r
end

# 1. The log lands inside local_data_dir; the load succeeds.
res = run.(logframe.("/tmp", "SWXD_L.TESTDB", "load log text\n") <> tag.("INSERT 0 3") <> ready)
check.(match?({:ok, _}, res), "a good load must succeed: #{inspect(res)}")
check.(File.read(root <> "/SWXD_L.TESTDB.nzlog") == {:ok, "load log text\n"},
       "the log must be written inside local_data_dir")
check.(not File.exists?("/tmp/SWXD_L.TESTDB.nzlog"), "nothing may be written in the server's directory")
IO.puts("ok log_written_inside_local_data_dir")

# 2. A log that cannot be written: a warning, and the load succeeds.
File.mkdir_p!(root <> "/BLOCK.TESTDB.nzlog")
log =
  ExUnit.CaptureLog.capture_log(fn ->
    res = run.(logframe.("/tmp", "BLOCK.TESTDB", "x") <> tag.("INSERT 0 3") <> ready)
    check.(match?({:ok, _}, res), "an unwritable log must not fail the load: #{inspect(res)}")
  end)
check.(String.contains?(log, "log file"), "an unwritable log must warn, got: #{inspect(log)}")
IO.puts("ok unwritable_log_is_a_warning")

# 3. A name with a path part cannot leave local_data_dir.
res = run.(logframe.("/tmp", "../evil", "x") <> tag.("INSERT 0 1") <> ready)
check.(match?({:ok, _}, res), "a log name with a path part: the load must succeed: #{inspect(res)}")
check.(File.exists?(root <> "/evil.nzlog") and not File.exists?(base <> "/evil.nzlog"),
       "a log name with a path part must stay inside local_data_dir")
IO.puts("ok log_name_cannot_escape")

File.rm_rf!(base)
IO.puts("[OK] logfile_523_test")
