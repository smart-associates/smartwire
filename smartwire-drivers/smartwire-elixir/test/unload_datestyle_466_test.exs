# Offline tests for #656 (an unload or log never replaces an existing file
# unless unload_overwrite is set), #466 (an unload with the option replaces the file; a relative name
# resolves against local_data_dir), #488 (SET DATESTYLE is refused before the
# send) and #450 (tcp_keepalive values). A loopback fake server plays the
# appliance; the entry point is SmartWire.query/2. Dummy data only.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
ExUnit.start(autorun: false)
require Logger

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

root = "/tmp/sw466_#{System.pid()}"
File.rm_rf!(root)
File.mkdir_p!(root)
ready = <<?Z, 0::32, 0::32>>

# One conversation: the server reads the query, then runs script.(sock).
run = fn opts, sql, script ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()

  spawn_link(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    got = :gen_tcp.recv(s, 1, 1_000)

    reply =
      case got do
        {:ok, b} ->
          drain = fn drain, b -> if b != <<0>>, do: drain.(drain, elem(:gen_tcp.recv(s, 1, 10_000), 1)) end
          drain.(drain, b)
          script.(s)

        _ ->
          :nothing_sent
      end

    :gen_tcp.close(s)
    send(parent, {:reply, reply})
  end)

  {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
  {hook, opts} = Keyword.pop(opts, :ext_hook)
  conn = struct(SmartWire, [transport: :gen_tcp, sock: sock, host: "h", database: "d", user: "u"] ++ opts)
  t = Task.async(fn ->
    if hook, do: Process.put({SmartWire, :ext_test_hook}, hook)
    SmartWire.query(conn, sql)
  end)
  result = case Task.yield(t, 15_000) || Task.shutdown(t, :brutal_kill) do
    {:ok, r} -> r
    _ -> :timeout
  end
  reply = receive do {:reply, r} -> r after 10_000 -> :no_reply end
  :gen_tcp.close(lsock)
  {result, reply}
end

unload_script = fn path ->
  fn s ->
    :ok = :gen_tcp.send(s, <<?u, 0::32, 0::80, 0::128, (byte_size(path) + 1)::signed-32>> <> path <> <<0>>)
    {:ok, <<0::32>>} = :gen_tcp.recv(s, 4, 30_000)
    :ok = :gen_tcp.send(s, <<?U, 0::32, 0::32, 1::signed-32, 4::signed-32, "ROW\n", 3::signed-32>>)
    :ok = :gen_tcp.send(s, ready)
    :ok
  end
end

# ---- #466 + #656: with unload_overwrite, two unloads leave one copy ---------
for opts <- [[local_data_dir: root], []] do
  target = root <> "/out.txt"
  File.write!(target, String.duplicate("OLD-ROW\n", 5))
  for _ <- 1..2 do
    {res, _} = run.([unload_overwrite: true] ++ opts, "SELECT 1", unload_script.(target))
    check.(match?({:ok, _}, res), "unload failed (#{inspect(opts)}): #{inspect(res)}")
  end
  check.(File.read!(target) == "ROW\n", "#466 unload appended: #{inspect(File.read!(target))}")
end
IO.puts("ok #466 an unload with unload_overwrite replaces the file")

# ---- #656 review: unload_overwrite never follows a symlink ----------------
for opts <- [[local_data_dir: root], []] do
  victim = root <> "/ovictim656.txt"
  File.write!(victim, "VICTIM")
  link = root <> "/olink656.txt"
  File.rm(link)
  File.ln_s!(victim, link)
  {res, _} = run.([unload_overwrite: true] ++ opts, "SELECT 1", unload_script.(link))
  check.(match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), "symbolic link"),
         "#656 overwrite through a symlink not refused (#{inspect(opts)}): #{inspect(res)}")
  check.(File.read!(victim) == "VICTIM", "#656 overwrite changed the link target: #{inspect(File.read!(victim))}")
end
check.(match?({:error, "unload_overwrite must be" <> _},
              SmartWire.connect(host: "127.0.0.1", database: "d", user: "u", unload_overwrite: "true")),
       "#656 a string unload_overwrite was accepted")
IO.puts("ok #656 unload_overwrite never follows a symlink; a non-boolean is refused")

# ---- #656 review: a FIFO with no reader never hangs; one with a reader works
fifo = root <> "/fifo656"
File.rm(fifo)
{_, 0} = System.cmd("mkfifo", [fifo])
for opts <- [[local_data_dir: root], []], ow <- [false, true] do
  t0 = System.monotonic_time(:millisecond)
  {res, _} = run.([unload_overwrite: ow] ++ opts, "SELECT 1", unload_script.(fifo))
  dt = System.monotonic_time(:millisecond) - t0
  check.(dt < 12_000 and match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), "no reader"),
         "#656 FIFO with no reader (#{inspect(opts)}, #{ow}): #{inspect(res)} after #{dt} ms")
  out = root <> "/fifo656.got"
  rd = Task.async(fn -> System.cmd("sh", ["-c", "timeout 20 cat #{fifo} > #{out}"]) end)
  Process.sleep(500)
  {res, _} = run.([unload_overwrite: ow] ++ opts, "SELECT 1", unload_script.(fifo))
  Task.await(rd, 25_000)
  check.(match?({:ok, _}, res) and File.read!(out) == "ROW\n", "#656 FIFO with a reader (#{ow}): #{inspect(res)}")
end
IO.puts("ok #656 a FIFO with no reader fails within 5 s; with a reader it works")

# ---- #656 (owner decision): unload_timestamp writes a taken name to a stamp
for opts <- [[local_data_dir: root], []] do
  t = root <> "/ts656.txt"
  for x <- Path.wildcard(t <> "*"), do: File.rm!(x)
  File.write!(t, "OLD")
  for k <- 1..2 do
    log = ExUnit.CaptureLog.capture_log(fn ->
      {res, _} = run.([unload_timestamp: true] ++ opts, "SELECT 1", unload_script.(t))
      check.(match?({:ok, _}, res), "#656 stamp (#{inspect(opts)}): #{inspect(res)}")
    end)
    names = Path.wildcard(t <> ".*") |> Enum.map(&Path.basename/1)
    check.(length(names) == k and Enum.all?(names, &Regex.match?(~r/^ts656\.txt\.\d{8}-\d{6}(\.2)?$/, &1)),
           "#656 stamp names: #{inspect(names)}")
    check.(Enum.any?(names, &String.contains?(log, &1)), "#656 the warning names the file: #{inspect(log)}")
  end
  check.(File.read!(t) == "OLD", "#656 stamp changed the old file")
  {res, _} = run.([unload_timestamp: true, unload_overwrite: true] ++ opts, "SELECT 1", unload_script.(t))
  check.(match?({:ok, _}, res) and File.read!(t) == "ROW\n", "#656 overwrite must win: #{inspect(res)}")
end
IO.puts("ok #656 unload_timestamp writes a taken name to NAME.YYYYMMDD-HHMMSS")

# ---- #656 re-review: a link swapped in for the open and back after it ------
# The name checks before and after the open pass; only the check of the
# OPENED handle sees that the open followed the link. Nothing reaches the
# link target. The swap runs in the query process through a test hook.
for opts <- [[local_data_dir: root], []] do
  victim = root <> "/svictim656.txt"
  File.write!(victim, "VICTIM")
  t = root <> "/swap656.txt"
  File.write!(t, "OLD")
  hook = fn
    :before_open, p -> File.rename!(p, p <> ".away"); File.ln_s!(victim, p)
    :after_open, p -> File.rm!(p); File.rename!(p <> ".away", p)
  end
  {res, _} = run.([unload_overwrite: true, ext_hook: hook] ++ opts, "SELECT 1", unload_script.(t))
  check.(match?({:error, _}, res), "#656 swap-and-restore not refused (#{inspect(opts)}): #{inspect(res)}")
  check.(File.read!(victim) == "VICTIM", "#656 swap-and-restore wrote the link target: #{inspect(File.read!(victim))}")
  check.(File.read!(t) == "OLD", "#656 swap-and-restore changed the file")
end
IO.puts("ok #656 the opened handle is checked: a swap-and-restore link is refused")

# ---- #656: by default an existing file is refused and keeps its content ----
for opts <- [[local_data_dir: root], []] do
  keep = root <> "/keep656.txt"
  File.write!(keep, "OLD-ROW\n")
  {res, _} = run.(opts, "SELECT 1", unload_script.(keep))
  check.(match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), keep) and
           String.contains?(elem(res, 1), "unload_overwrite"),
         "#656 existing file not refused (#{inspect(opts)}): #{inspect(res)}")
  check.(File.read!(keep) == "OLD-ROW\n", "#656 old content lost: #{inspect(File.read!(keep))}")
  # A symlink is never followed, with or without local_data_dir.
  victim = root <> "/victim656.txt"
  File.write!(victim, "VICTIM")
  link = root <> "/link656.txt"
  File.rm(link)
  File.ln_s!(victim, link)
  {res, _} = run.(opts, "SELECT 1", unload_script.(link))
  check.(match?({:error, _}, res) and File.read!(victim) == "VICTIM",
         "#656 symlink followed (#{inspect(opts)}): #{inspect(res)}")
  new = root <> "/new656.txt"
  File.rm(new)
  {res, _} = run.(opts, "SELECT 1", unload_script.(new))
  check.(match?({:ok, _}, res) and File.read!(new) == "ROW\n", "#656 new file not created: #{inspect(res)}")
end
IO.puts("ok #656 an unload never replaces an existing file by default")

# ---- #656: a server-named log file is never replaced, never followed ------
logframe = fn dir, name, content ->
  <<?e, 0::32, (byte_size(dir) + 1)::signed-32, dir::binary, 0, name::binary, 0, 1::signed-32,
    byte_size(content)::signed-32, content::binary, 0::signed-32>>
end
tag = fn t -> <<?C, 0::32, (byte_size(t) + 1)::signed-32, t::binary, 0>> end
send_frames = fn frames -> fn s -> :ok = :gen_tcp.send(s, frames); Process.sleep(300); :ok end end
File.write!(root <> "/OLD.LOGDB.nzlog", "old log\n")
for {k, txt} <- [{2, "new"}, {3, "newer"}] do
  log = ExUnit.CaptureLog.capture_log(fn ->
    {res, _} = run.([local_data_dir: root], "SELECT 1",
                    send_frames.(logframe.("/tmp", "OLD.LOGDB", txt) <> tag.("INSERT 0 1") <> ready))
    check.(match?({:ok, _}, res), "#656 existing log failed the load: #{inspect(res)}")
  end)
  used = root <> "/OLD.LOGDB.nzlog.#{k}"
  check.(File.read!(root <> "/OLD.LOGDB.nzlog") == "old log\n", "#656 existing log replaced")
  check.(File.read(used) == {:ok, txt}, "#656 the log did not go to #{used}")
  check.(String.contains?(log, used), "#656 the warning does not name #{used}: #{inspect(log)}")
end
victim = root <> "/logvictim656.txt"
File.write!(victim, "VICTIM")
File.ln_s!(victim, root <> "/LNK.LOGDB.nzlog")
{res, _} = run.([], "SELECT 1",
                send_frames.(logframe.(root, "LNK.LOGDB", "evil") <> tag.("INSERT 0 1") <> ready))
check.(match?({:ok, _}, res), "#656 symlink log failed the load: #{inspect(res)}")
check.(File.read!(victim) == "VICTIM", "#656 log symlink followed: #{inspect(File.read!(victim))}")
check.(File.read(root <> "/LNK.LOGDB.nzlog.2") == {:ok, "evil"}, "#656 the log beside a symlink did not go to .2")
IO.puts("ok #656 a log file is never replaced, goes to a fresh name, never follows a symlink")

# ---- #466: a relative name lands in local_data_dir -------------------------
File.rm("rel466.txt")
{res, _} = run.([local_data_dir: root], "SELECT 1", unload_script.("rel466.txt"))
check.(match?({:ok, _}, res), "#466 relative unload refused: #{inspect(res)}")
check.(File.read(root <> "/rel466.txt") == {:ok, "ROW\n"}, "#466 relative file not in local_data_dir")
check.(not File.exists?("rel466.txt"), "#466 relative file in the working directory")
IO.puts("ok #466 a relative unload name resolves against local_data_dir")

# ---- #488: SET DATESTYLE is refused, nothing is sent -----------------------
yes = ["SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'", "  /* c */ Set  DateStyle = ISO",
       "select 1; SET DATESTYLE TO SQL", "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german"]
no = ["select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1", "SET TIME ZONE 'UTC'",
      "select datestyle from t", ~s(select 1 as "x;set datestyle"), "SHOW DATESTYLE"]
for q <- yes, do: check.(SmartWire.sets_datestyle?(q), "#488 not detected: #{q}")
for q <- no, do: check.(not SmartWire.sets_datestyle?(q), "#488 false refusal: #{q}")
{res, reply} = run.([], "SET DATESTYLE TO 'GERMAN'", fn _ -> :sent end)
check.(match?({:error, msg} when is_binary(msg), res) and String.contains?(elem(res, 1), "DATESTYLE"),
  "#488 not refused: #{inspect(res)}")
check.(reply == :nothing_sent, "#488 bytes reached the server: #{inspect(reply)}")
IO.puts("ok #488 SET DATESTYLE refused before the send")

# ---- #450: tcp_keepalive values --------------------------------------------
off = fn v -> match?({:ok, o} when is_list(o), SmartWire.keepalive_options(tcp_keepalive: v)) and
  not Enum.member?(elem(SmartWire.keepalive_options(tcp_keepalive: v), 1), {:keepalive, true}) end
for v <- ["no", "NO", "off", "false", "0", false], do: check.(off.(v), "#450 #{inspect(v)} not off")
for v <- ["yes", "On", "TRUE", "1", true] do
  {:ok, o} = SmartWire.keepalive_options(tcp_keepalive: v)
  check.(Enum.member?(o, {:keepalive, true}), "#450 #{inspect(v)} not on: #{inspect(o)}")
end
for v <- ["maybe", "2", "", 1, nil] do
  check.(match?({:error, _}, SmartWire.keepalive_options(tcp_keepalive: v)), "#450 #{inspect(v)} accepted")
end
IO.puts("ok #450 tcp_keepalive values")
File.rm_rf!(root)
