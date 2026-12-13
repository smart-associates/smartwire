# Test of the guards of the bulk load, batch B2 (CATALOG-AND-LOAD.md section
# 7 and the rules of the reviews of #1110, #1112, #1113, #1117, #1118, #1126),
# against the loopback fake appliance test/support/load_nps.exs:
#   - FILE GUARD: during the load the server may read only the helper's own
#     file; another file is refused (its bytes never go out), a log outside
#     the work directory and an unload are refused, and the load fails;
#   - LOCAL_DATA_DIR LOGS OFF LINUX: with local_data_dir set, one bad row
#     with max_errors 0 still gives the bad-rows error that names the row
#     (the log is kept in memory on every platform);
#   - ERROR CODE: one logged bad row, max_errors 5 and a server error 57014:
#     the caller sees 57014, with the bad row attached;
#   - CANCEL CLEANUP: a cancel mid-INSERT, then a log frame and the error:
#     the connection stays open, the work directory lives until the drain
#     ends and is gone after it;
#   - TRANSACTION GUARD: a cancel or timeout inside transaction/2 sends the
#     driver's own ROLLBACK, and the connection stays usable;
#   - PARSER ABORT: 'x', 'e', 'E', 'Z' outside our error frame is read to
#     'Z' with no cancel, raises the server error and keeps the connection;
#     'x' and 'Z' with no 'E' is still an error;
#   - WINDOWS PATHS and CONTAINMENT: a \\?\ prefix is stripped before and
#     after a resolve (the OS is set by the test).
# Run: elixir test/load_guard_b2_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/load_nps.exs", __DIR__)

# GUARD TESTS NEVER HANG: a whole-file limit, and each section whose guard
# is a timeout or a cancel has its own limit (guarded/3).
spawn(fn -> Process.sleep(300_000); IO.puts("FAIL guard: the test did not end within 300 s"); System.halt(1) end)

defmodule LoadGuardB2Test do
  import ScriptedNps
  alias SmartWire.LoadError

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok guard #{name}")
    else
      IO.puts("FAIL guard #{name} #{detail}")
      System.halt(1)
    end
  end

  def err!(fun) do
    try do
      {:no_error, fun.()}
    rescue
      e in [LoadError, SmartWire.Error] -> e
    end
  end

  # Run fun; when it does not end within ms, the test fails (never hangs).
  def guarded(name, ms, fun) do
    me = self()
    t = spawn(fn ->
      receive do
        {:done, ^me} -> :ok
      after
        ms -> IO.puts("FAIL guard #{name}: did not end within #{ms} ms"); System.halt(1)
      end
    end)

    r = fun.()
    send(t, {:done, me})
    r
  end

  def leftovers(root), do: root |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "smartwire-load-"))

  def run do
    Logger.configure(level: :error)
    root = Path.join(System.tmp_dir!(), "ex_b2g_#{System.pid()}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    System.put_env("TMPDIR", root)
    {port, st, ag} = LoadNps.start_load()
    {:ok, c} = connect(port)

    # ---- FILE GUARD: another client file is refused
    secret = Path.join(root, "secret.txt")
    File.write!(secret, "TOPSECRET\n")
    LoadNps.set(ag, ask_file: secret)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_g_file", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("FILE another file that the server names is refused", match?(%LoadError{}, e) and e.message =~ "the server asked for" and e.message =~ "secret.txt", inspect(e))
    check("FILE its bytes never go to the server", LoadNps.files(ag) == [], inspect(LoadNps.files(ag)))
    check("FILE the created table does not stay", not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_G_FILE"}))
    check("FILE the connection still works", match?({:ok, _}, SmartWire.query(c, "SELECT 1")))
    check("FILE the work directory is gone", leftovers(root) == [])
    LoadNps.set(ag, ask_file: nil)

    # a log outside the work directory
    other = Path.join(root, "elsewhere")
    File.mkdir_p!(other)
    LoadNps.set(ag, log_dir: other)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_g_log", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("LOG a log file outside the work directory fails the load", match?(%LoadError{}, e) and e.message =~ "outside the work directory", inspect(e))
    check("LOG nothing is written there", File.ls!(other) == [], inspect(File.ls!(other)))
    check("LOG the created table does not stay", not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_G_LOG"}))
    LoadNps.set(ag, log_dir: nil)

    # an unload request in the load statement
    stolen = Path.join(root, "stolen.dat")
    LoadNps.set(ag, unload: stolen)
    e = err!(fn -> SmartWire.load_rows!(c, "icx_g_unl", [[1]], columns: [{"id", "BIGINT"}]) end)
    check("UNLOAD an unload during a load fails the load", match?(%LoadError{}, e) and e.message =~ "unload refused", inspect(e))
    check("UNLOAD no file is written", not File.exists?(stolen))
    check("UNLOAD the connection still works", match?({:ok, _}, SmartWire.query(c, "SELECT 1")))
    LoadNps.set(ag, unload: nil)

    # ---- WINDOWS INODE 0 (review of #1119): with inode 0 on both sides (as
    # Erlang gives on Windows) the same-file checks prove nothing. The file
    # is swapped between the write and the server's read; the size and
    # SHA-256 of the bytes sent must fail the load, never load the swap.
    Process.put({SmartWire, :ext_test_inode0}, true)

    Process.put({SmartWire, :ext_test_hook}, fn
      :load_open, path ->
        tmp = path <> ".swap"
        File.write!(tmp, "999\n")
        File.rename!(tmp, path)

      _, _ ->
        :ok
    end)

    e = guarded("INODE0", 30_000, fn -> err!(fn -> SmartWire.load_rows!(c, "icx_g_swap", [[1]], columns: [{"id", "BIGINT"}]) end) end)
    Process.delete({SmartWire, :ext_test_hook})
    check("INODE0 a swapped load file fails the load", match?(%LoadError{}, e) and e.message =~ "not the file that the load wrote", inspect(e))
    check("INODE0 the swapped rows are not loaded and the table does not stay", not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_G_SWAP"}))
    check("INODE0 the connection still works", match?({:ok, _}, SmartWire.query(c, "SELECT 1")) and SmartWire.transaction_status(c) == :idle)
    {:ok, r} = SmartWire.load_rows(c, "icx_g_noswap", [[1], [2]], columns: [{"id", "BIGINT"}])
    check("INODE0 the same load with no swap still loads (inode 0 is not refused)", r.inserted == 2, inspect(r))
    Process.delete({SmartWire, :ext_test_inode0})

    # outside a load the guard is off: the old unload path is unchanged
    check("GUARD is off after the load", Process.get({SmartWire, :load_guard}) == nil)

    # ---- LOCAL_DATA_DIR: the work directory inside the root; the log in memory
    ldd = Path.join(root, "ldd")
    File.mkdir_p!(ldd)
    {:ok, cl} = connect(port, local_data_dir: ldd)
    clear(st)
    {:ok, r} = SmartWire.load_rows(cl, "icx_g_ldd", [[1], [2]], columns: [{"id", "BIGINT"}])
    ins = Enum.find(seen(st), &String.starts_with?(&1, "INSERT"))
    {:ok, real_ldd} = SmartWire.real_dir(ldd)
    check("LDD the load works with local_data_dir", r.inserted == 2, inspect(r))
    check("LDD the work directory is inside local_data_dir", ins =~ "EXTERNAL '#{real_ldd}/smartwire-load-", ins)
    e = err!(fn -> SmartWire.load_rows!(cl, "icx_g_ldd", [["x"], [2]], columns: ["id"]) end)
    check("LDD one bad row with max_errors 0 gives the bad-rows error naming the row",
          match?(%LoadError{kind: :bad_rows}, e) and e.message =~ "row 1 (column ID", inspect(e))
    check("LDD nothing stays in local_data_dir", File.ls!(ldd) == [], inspect(File.ls!(ldd)))
    SmartWire.close(cl)

    # ---- ERROR CODE: a server error below the bad-row limit keeps its SQLSTATE
    LoadNps.put_table(ag, {"ADMIN", "ICX_G_CODE"}, [{"ID", "BIGINT"}])
    LoadNps.set(ag, error_after: {"Query was cancelled.", 1})
    e = err!(fn -> SmartWire.load_rows!(c, "icx_g_code", [[1], [2]], max_errors: 5) end)
    check("CODE one logged bad row, max_errors 5, a 57014 error: the caller sees 57014",
          match?(%LoadError{kind: :server, sqlstate: "57014"}, e), inspect(e))
    check("CODE the bad row is attached", match?([%{row: 1}], e.bad_rows), inspect(e.bad_rows))
    LoadNps.set(ag, error_after: {"Query was cancelled.", 2})
    e = err!(fn -> SmartWire.load_rows!(c, "icx_g_code", [[1], [2]], max_errors: 1) end)
    check("CODE with more logged bad rows than max_errors it is the bad-rows error", match?(%LoadError{kind: :bad_rows, sqlstate: "22000"}, e), inspect(e))
    LoadNps.set(ag, error_after: nil)

    # ---- CANCEL CLEANUP
    LoadNps.set(ag, wait_cancel: true)
    {:ok, cc} = connect(port, local_data_dir: ldd)
    cc = SmartWire.put_query_timeout(cc, 1)
    clear(st)
    e = guarded("CANCEL", 30_000, fn -> err!(fn -> SmartWire.load_rows!(cc, "icx_g_cancel", [[1]], columns: [{"id", "BIGINT"}]) end) end)
    check("CANCEL the load fails with the cancel", match?(%LoadError{}, e) and "CANCEL" in seen(st), inspect({e, seen(st)}))
    check("CANCEL the work directory was still there when the log frame came", LoadNps.dir_at_log(ag) == true, inspect(LoadNps.dir_at_log(ag)))
    check("CANCEL the work directory is gone after the drain", File.ls!(ldd) == [], inspect(File.ls!(ldd)))
    cc = SmartWire.put_query_timeout(cc, 0)
    check("CANCEL the connection stays open and usable", SmartWire.open?(cc) and match?({:ok, _}, SmartWire.query(cc, "SELECT 1")))
    check("CANCEL the own transaction is rolled back", SmartWire.transaction_status(cc) == :idle and not Map.has_key?(LoadNps.tables(ag), {"ADMIN", "ICX_G_CANCEL"}))

    # ---- TRANSACTION GUARD: a timeout inside transaction/2 sends the driver's own ROLLBACK
    cc = SmartWire.put_query_timeout(cc, 1)
    clear(st)

    r =
      guarded("TXGUARD load", 30_000, fn ->
        try do
          SmartWire.transaction(cc, fn c -> SmartWire.load_rows!(c, "icx_g_txc", [[1]], columns: [{"id", "BIGINT"}]) end)
        rescue
          e -> {:raised, e}
        end
      end)

    check("TXGUARD a load that times out inside transaction/2 raises", match?({:raised, %LoadError{}}, r), inspect(r))
    check("TXGUARD the block's ROLLBACK is sent (not refused by the guard)", "ROLLBACK" in seen(st), inspect(seen(st)))
    cc = SmartWire.put_query_timeout(cc, 0)
    check("TXGUARD the connection stays usable", SmartWire.transaction_status(cc) == :idle and match?({:ok, _}, SmartWire.query(cc, "SELECT 1")))
    LoadNps.set(ag, wait_cancel: nil)
    SmartWire.close(cc)

    # a plain statement that times out inside the block
    {port2, st2} = start(fn
      "SELECT slow" -> {:delay, 1_600, select1("1")}
      "BEGIN" -> {:send, ctag("BEGIN")}
      "ROLLBACK" -> {:send, ctag("ROLLBACK")}
      "COMMIT" -> {:send, ctag("COMMIT")}
      _ -> {:send, select1("1")}
    end)

    {:ok, c2} = connect(port2)
    c2 = SmartWire.put_query_timeout(c2, 1)

    r =
      guarded("TXGUARD query", 30_000, fn ->
        try do
          SmartWire.transaction(c2, fn c ->
            {:error, m} = SmartWire.query(c, "SELECT slow")
            raise "stop: " <> m
          end)
        rescue
          e in RuntimeError -> e.message
        end
      end)

    check("TXGUARD a timed-out statement in the block: the block raises", is_binary(r) and r =~ "stop", inspect(r))
    check("TXGUARD and ROLLBACK is sent", "ROLLBACK" in seen(st2), inspect(seen(st2)))
    check("TXGUARD the connection is usable after it", SmartWire.transaction_status(c2) == :idle and match?({:ok, _}, SmartWire.query(c2, "SELECT 2")))
    SmartWire.close(c2)

    # ---- PARSER ABORT outside our error frame
    logd = Path.join(root, "pa")
    File.mkdir_p!(logd)
    frame_x = "x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 0::32>>

    {port3, st3} = start(fn
      "LOAD abort" -> {:send, frame_x <> LoadNps.log_frame(logd, "T1", 1, "bad rows\n") <> err("External Table : count of bad input rows reached maxerrors limit")}
      "LOAD bare" -> {:send, frame_x}
      _ -> {:send, select1("1")}
    end)

    {:ok, c3} = connect(port3)
    clear(st3)
    {:error, m} = guarded("ABORT", 30_000, fn -> SmartWire.query(c3, "LOAD abort") end)
    check("ABORT 'x','e','E','Z' raises the server error", m =~ "count of bad input rows reached maxerrors limit", m)
    check("ABORT no cancel is sent", "CANCEL" not in seen(st3), inspect(seen(st3)))
    check("ABORT the log file of 'e' is written (no load guard)", File.read(Path.join(logd, "T1.nzlog")) == {:ok, "bad rows\n"})
    check("ABORT the connection stays usable", match?({:ok, _}, SmartWire.query(c3, "SELECT 1")))
    {:error, m} = guarded("ABORT bare", 30_000, fn -> SmartWire.query(c3, "LOAD bare") end)
    check("ABORT 'x' and 'Z' with no 'E' is an error, never success", m =~ "parser abort", m)
    check("ABORT the connection stays usable after it", match?({:ok, _}, SmartWire.query(c3, "SELECT 1")))
    SmartWire.close(c3)

    # ---- DRAIN AFTER 'E' (elixir #1119 review): the drain after a server
    # error reads 'e' (a log file) and 'x' (4 bytes, here not zero) in their
    # real layouts. Read as length-framed messages, 'e' blocks the drain and
    # 'x' desyncs it; the #188 path then cancels and closes mid-answer.
    logd2 = Path.join(root, "pe")
    File.mkdir_p!(logd2)

    {port4, st4} = start(fn
      "LOAD e after E" -> {:send, err("boom e") <> LoadNps.log_frame(logd2, "T2", 1, "late log\n")}
      "LOAD x after E" -> {:send, err("boom x") <> "x" <> <<0xFF, 0xFF, 0xFF, 0xFF, 7::32>>}
      _ -> {:send, select1("1")}
    end)

    {:ok, c4} = connect(port4)

    for {q, word} <- [{"LOAD e after E", "boom e"}, {"LOAD x after E", "boom x"}] do
      clear(st4)
      r = guarded("DRAIN #{q}", 15_000, fn -> SmartWire.query(c4, q) end)
      check("DRAIN #{q}: the server error comes back", match?({:error, m} when is_binary(m), r) and elem(r, 1) =~ word, inspect(r))
      check("DRAIN #{q}: no cancel is sent", "CANCEL" not in seen(st4), inspect(seen(st4)))
      check("DRAIN #{q}: the connection stays open and usable", SmartWire.open?(c4) and
              match?({:ok, %{rows: [["1"]]}}, SmartWire.query(c4, "SELECT 1")))
    end

    check("DRAIN the log file of the 'e' after 'E' is written (no load guard)", File.read(Path.join(logd2, "T2.nzlog")) == {:ok, "late log\n"})
    SmartWire.close(c4)

    # ---- N1 IDLE DEADLINE after 'x': a slow .nzlog that takes longer than
    # the drain time in total (but is never quiet for half of it) is read to
    # 'Z' with no cancel. Drain time 2 s here; 6 chunks 600 ms apart.
    Application.put_env(:smart_wire, :cancel_drain_ms, 2_000)
    logd3 = Path.join(root, "pi")
    File.mkdir_p!(logd3)
    marker = <<0xFF, 0xFF, 0xFF, 0xFF>>

    {port5, st5} = start(fn
      "LOAD slow log" ->
        {:exchange, "x" <> marker <> <<5::32>> <> "e" <> marker <> <<byte_size(logd3)::32>> <> logd3 <> "T3" <> <<0, 1::32>>,
         fn sock ->
           for i <- 1..6 do
             Process.sleep(600)
             :gen_tcp.send(sock, <<6::32>> <> "line#{i}\n")
           end

           :gen_tcp.send(sock, <<0::32>> <> err("External Table : count of bad input rows reached maxerrors limit") <> z())
         end}

      _ ->
        {:send, select1("1")}
    end)

    {:ok, c5} = connect(port5)
    clear(st5)
    r = guarded("N1 idle", 20_000, fn -> SmartWire.query(c5, "LOAD slow log") end)
    Application.delete_env(:smart_wire, :cancel_drain_ms)
    check("N1 a slow log after 'x' is read to the server error", match?({:error, m} when is_binary(m), r) and elem(r, 1) =~ "maxerrors limit", inspect(r))
    check("N1 no cancel goes out while the log still arrives", "CANCEL" not in seen(st5), inspect(seen(st5)))
    check("N1 the whole log is written", File.read(Path.join(logd3, "T3.nzlog")) == {:ok, Enum.map_join(1..6, &"line#{&1}\n")})
    check("N1 the connection stays usable", match?({:ok, _}, SmartWire.query(c5, "SELECT 1")))
    SmartWire.close(c5)

    # ---- WINDOWS PATHS and CONTAINMENT (the OS is set by the test)
    Process.put({SmartWire, :ext_test_os}, {:unix, :linux})
    check("WIN on Unix a \\\\?\\ path stays as it is", SmartWire.strip_verbatim("\\\\?\\C:\\x") == "\\\\?\\C:\\x")
    Process.put({SmartWire, :ext_test_os}, {:win32, :nt})
    check("WIN \\\\?\\C:\\x is C:\\x", SmartWire.strip_verbatim("\\\\?\\C:\\x") == "C:\\x")
    check("WIN //?/C:/x is C:/x", SmartWire.strip_verbatim("//?/C:/x") == "C:/x")
    check("WIN \\\\?\\UNC\\srv\\share is \\\\srv\\share", SmartWire.strip_verbatim("\\\\?\\UNC\\srv\\share") == "\\\\srv\\share")
    check("WIN a plain path stays", SmartWire.strip_verbatim("C:\\x") == "C:\\x")
    File.mkdir_p!(Path.join(root, "sub"))
    {:ok, real_root} = SmartWire.real_dir(root)
    check("WIN CONTAINMENT a '..' inside a verbatim path is applied before the check",
          SmartWire.real_dir("//?/" <> root <> "/sub/..") == {:ok, real_root}, inspect(SmartWire.real_dir("//?/" <> root <> "/sub/..")))
    work = SmartWire.Load.make_work_dir(nil, "test")
    check("WIN the work directory path has no verbatim prefix", not String.starts_with?(work, "//?/") and not String.starts_with?(work, "\\\\?\\"))
    File.rm_rf!(work)
    Process.delete({SmartWire, :ext_test_os})

    # the work directory is private (Unix)
    if match?({:unix, _}, :os.type()) do
      w = SmartWire.Load.make_work_dir(nil, "test")
      {:ok, %{mode: mode}} = File.stat(w)
      check("MODE the work directory has mode 0700", Bitwise.band(mode, 0o777) == 0o700, Integer.to_string(mode, 8))
      File.rm_rf!(w)
    end

    # a failed delete of the work directory is a WARNING, never an error
    Process.put({SmartWire.Load, :test_rm_rf}, fn _ -> {:error, :eacces, "x"} end)
    {:ok, r} = SmartWire.load_rows(c, "icx_g_rm", [[1]], columns: [{"id", "BIGINT"}])
    Process.delete({SmartWire.Load, :test_rm_rf})
    check("RM a failed delete of the work directory does not fail the load", r.inserted == 1)
    for d <- leftovers(root), do: File.rm_rf!(Path.join(root, d))

    SmartWire.close(c)
    File.rm_rf!(root)
    IO.puts("pass guard")
  end
end

LoadGuardB2Test.run()
