# Test for #1073: the session settings of docs/session-settings.md (catalog,
# sources and precedence, value types, file trust, site catalog), the query
# timeout with the hold rule of 9.10.1, and the notices of a statement.
#
# Offline: files in a temporary folder and a loopback fake appliance
# (test/support/scripted_nps.exs). The test never reads the real machine
# file or user file: both variables are set to an empty value first.
# Run: elixir test/session_1073_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Session1073Test do
  import ScriptedNps
  alias SmartWire.Session

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1073 #{name}")
    else
      IO.puts("FAIL #1073 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  @off %{"SMARTWIRE_SESSION_MACHINE_FILE" => "", "SMARTWIRE_SESSION_USER_FILE" => ""}

  def res(session, env \\ %{}), do: Session.resolve("nzhost", 5480, "SALES", session, Map.merge(@off, env))
  def sql_of({:ok, r}), do: Enum.map(r.sets, & &1.sql)
  def sql_of(other), do: other
  def emsg({:error, m}), do: m
  def emsg(other), do: "NO ERROR: " <> inspect(other)
  def emsg_cancelled, do: ScriptedNps.err("Query was cancelled.")

  def write(path, text, mode \\ 0o600) do
    File.write!(path, text)
    File.chmod!(path, mode)
    path
  end

  def run do
    Logger.configure(level: :error)
    tmp = Path.join(System.tmp_dir!(), "sw1073_#{System.pid()}")
    File.rm_rf!(tmp)
    File.mkdir_p!(tmp)
    File.chmod!(tmp, 0o700)
    me = File.stat!(tmp).uid
    Session.put_current_uid(me)
    files = fn machine, user -> %{"SMARTWIRE_SESSION_MACHINE_FILE" => machine || "", "SMARTWIRE_SESSION_USER_FILE" => user || ""} end
    # The machine file must be owned by root; in this test "root" is the
    # owner of the temporary folder, so that the test runs as any user.
    resf = fn session, env -> Session.resolve("nzhost", 5480, "SALES", session, env, :os.type(), me) end

    # ---- the catalog copy ---------------------------------------------------
    shared = Path.expand("../../session-settings.json", __DIR__)
    copy = File.read!(Path.expand("../priv/session-settings.json", __DIR__))
    check("the module holds the bytes of priv/session-settings.json", Session.shipped_text() == copy)

    if File.exists?(shared),
      do: check("priv/session-settings.json equals the shared catalog", File.read!(shared) == copy),
      else: IO.puts("note #1073 the shared catalog is not in this tree (a package): the copy check did not run")

    # ---- names ----------------------------------------------------------------
    check("normalise: trim, lower case, '-', '.' and space become '_'",
          Session.normalise("  Time-Zone ") == "time_zone" and Session.normalise("client.application name") == "client_application_name")
    check("an alias finds the row", sql_of(res(%{"TimeZone" => "UTC"})) == ["SET TIME ZONE 'UTC'"], inspect(res(%{"TimeZone" => "UTC"})))
    check("an unknown name is an error with its source",
          emsg(res(%{nope: 1})) == "unknown session setting 'nope' (from the connect option session)", emsg(res(%{nope: 1})))
    e = emsg(res(%{datestyle: "ISO"}))
    check("an inactive row is an error with its reason", String.starts_with?(e, "session setting 'datestyle' is not enabled: ") and
            String.ends_with?(e, "(from the connect option session)"), e)
    e = emsg(res(%{timezone: "UTC", time_zone: "UTC"}))
    check("a setting given twice in one source is an error",
          e =~ "session setting 'time_zone' is given twice in the connect option session" and e =~ "'timezone'" and e =~ "'time_zone'", e)
    e = emsg(res(nil, %{"SMARTWIRE_SESSION_TIMEZONE" => "UTC", "SMARTWIRE_SESSION_TIME_ZONE" => "UTC"}))
    check("a setting given twice in the environment is an error", e =~ "given twice in the environment", e)
    check("the three control variables are not settings", match?({:ok, %{sets: []}}, res(nil, %{"SMARTWIRE_SESSION_CATALOG" => ""})))

    # ---- value types ------------------------------------------------------------
    good = [
      {%{show_deleted_records: "ON"}, "SET SHOW_DELETED_RECORDS TO TRUE"},
      {%{show_deleted_records: false}, "SET SHOW_DELETED_RECORDS TO FALSE"},
      {%{show_deleted_records: "0"}, "SET SHOW_DELETED_RECORDS TO FALSE"},
      {%{inlist_threshold: "2"}, "SET INLIST_THRESHOLD TO 2"},
      {%{inlist_threshold: 2_147_483_647}, "SET INLIST_THRESHOLD TO 2147483647"},
      {%{inlist_threshold: "+0010"}, "SET INLIST_THRESHOLD TO 10"},
      {%{factrel_size_threshold: "1000"}, "SET FACTREL_SIZE_THRESHOLD TO 1000"},
      {%{factrel_size_threshold: "1.5e20"}, "SET FACTREL_SIZE_THRESHOLD TO 1.5e20"},
      {%{factrel_size_threshold: "1e15"}, "SET FACTREL_SIZE_THRESHOLD TO 1e15"},
      {%{factrel_size_threshold: "2500.5"}, "SET FACTREL_SIZE_THRESHOLD TO 2.5005e3"},
      {%{factrel_size_threshold: "5000."}, "SET FACTREL_SIZE_THRESHOLD TO 5000"},
      {%{priority: "low"}, "ALTER SESSION SET PRIORITY TO LOW"},
      {%{priority: :Critical}, "ALTER SESSION SET PRIORITY TO CRITICAL"},
      {%{client_application_name: "Finance ETL"}, "SET CLIENT_APPLICATION_NAME TO 'Finance ETL'"},
      {%{client_user_id: "O'Brien"}, "SET CLIENT_USER_ID TO 'O''Brien'"},
      {%{time_zone: "europe/warsaw"}, "SET TIME ZONE 'Europe/Warsaw'"},
      {%{time_zone: "Etc/UTC"}, "SET TIME ZONE 'Etc/UTC'"}
    ]

    for {s, want} <- good,
        do: check("value #{inspect(s)} gives #{want}", sql_of(res(s)) == [want], inspect(res(s)))

    bad = [
      {%{show_deleted_records: "maybe"}, "is not true/false/on/off/1/0/yes/no"},
      {%{inlist_threshold: "1"}, "is less than the minimum 2"},
      {%{inlist_threshold: "2147483648"}, "is more than the maximum 2147483647"},
      {%{inlist_threshold: "2.0"}, "is not a decimal integer"},
      {%{inlist_threshold: "99999999999999999999"}, "does not fit in a 64-bit integer"},
      {%{inlist_threshold: String.duplicate("1", 65)}, "too long for a number"},
      {%{factrel_size_threshold: "999"}, "is less than the minimum"},
      {%{factrel_size_threshold: "1e999"}, "is not a finite number"},
      {%{factrel_size_threshold: "NaN"}, "is not a decimal number"},
      {%{factrel_size_threshold: "0x10"}, "is not a decimal number"},
      {%{factrel_size_threshold: String.duplicate("9", 65)}, "too long for a number"},
      {%{priority: "URGENT"}, "is not one of LOW, NORMAL, HIGH, CRITICAL"},
      {%{client_application_name: "zażółć"}, "only printable ASCII"},
      {%{client_application_name: "a\nb"}, "only printable ASCII"},
      {%{client_application_name: String.duplicate("x", 513)}, "more than the maximum 512"},
      {%{time_zone: "+05:30"}, "is an offset"},
      {%{time_zone: "GMT+5"}, "is an offset"},
      {%{time_zone: "Etc/GMT-3"}, "is an offset"},
      {%{time_zone: "5"}, "is an offset"},
      {%{time_zone: "Mars/Olympus"}, "is not a time zone name that this client knows"},
      {%{time_zone: %{}}, "a text, a number or a boolean is needed"}
    ]

    for {s, want} <- bad do
      e = emsg(res(s))
      check("value #{inspect(s) |> String.slice(0, 60)} is refused: #{want}", e =~ want and e =~ "(from the connect option session)", e)
    end

    # Quoting: one literal, and nothing of the value outside it.
    [q] = sql_of(res(%{client_application_name: "x'; DROP TABLE t; --"}))
    check("a value with a quote gives one literal", q == "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'", q)
    [q] = sql_of(res(%{client_application_name: "a\\1$1{value}"}))
    check("a value with \\1, $1 and {value} goes in as it is", q == "SET CLIENT_APPLICATION_NAME TO 'a\\1$1{value}'", q)

    # ---- sources and precedence ---------------------------------------------------
    machine = write(Path.join(tmp, "machine.conf"), """
    # the machine file
    [default]
    time_zone = UTC
    priority = LOW
    inlist_threshold = 10
    query_timeout = 600

    [NZHOST:5480/sales]
    priority = HIGH

    [other:5480/SALES]
    priority = CRITICAL
    nope = 1
    """)

    user = write(Path.join(tmp, "user.conf"), "; the user file\n[default]\ninlist_threshold = 20\nclient_user_id = u1\n")
    env = Map.merge(files.(machine, user), %{"SMARTWIRE_SESSION_CLIENT_USER_ID" => "u2", "SMARTWIRE_SESSION_MAX-QUERY-RESTARTS" => "3"})
    r = resf.(%{max_query_restarts: 4}, env)

    check("precedence: machine < user < environment < connection; the target section wins over [default]",
          sql_of(r) == ["SET TIME ZONE 'UTC'", "SET CLIENT_USER_ID TO 'u2'", "ALTER SESSION SET PRIORITY TO HIGH",
                        "SET INLIST_THRESHOLD TO 20", "SET MAX_QUERY_RESTARTS TO 4"], inspect(r))
    check("the statements come in rule_order, and query_timeout is a client setting", match?({:ok, %{query_timeout: 600}}, r), inspect(r))
    {:ok, rr} = r
    check("each statement names its source", Enum.find(rr.sets, &(&1.name == "priority")).source =~ "section [nzhost:5480/SALES] of the machine session file",
          inspect(rr.sets))
    check("a missing file is not an error", match?({:ok, %{sets: []}}, resf.(nil, files.(Path.join(tmp, "none.conf"), Path.join(tmp, "none2.conf")))))
    check("a relative file path is an error", emsg(resf.(nil, files.("session.conf", nil))) =~ "is not absolute")

    # ---- the file format -------------------------------------------------------------
    for {name, text, want} <- [
          {"a line that is no setting", "[default]\nthis is wrong\n", "line 2"},
          {"a setting before a section", "time_zone = UTC\n", "line 1: the setting 'time_zone' comes before the first section header"},
          {"a bad section header", "[default\n", "line 1"},
          {"two sections that match", "[nzhost:5480/SALES]\npriority = LOW\n[NZHOST:5480/sales]\npriority = HIGH\n", "the section at line 1"},
          {"[default] twice", "[default]\n[DEFAULT]\n", "the section at line 1"},
          {"a setting twice in one section", "[default]\ntimezone = UTC\ntime_zone = UTC\n", "given twice in section [default] of the user session file"},
          {"an unknown name", "[default]\nnope = 1\n", "unknown session setting 'nope' (from section [default] of the user session file"},
          {"a bad value", "[default]\npriority = URGENT\n", "is not one of"}
        ] do
      f = write(Path.join(tmp, "bad.conf"), text)
      e = emsg(resf.(nil, files.(nil, f)))
      check("file: #{name} is an error: #{want}", e =~ want and e =~ f, e)
    end

    f = write(Path.join(tmp, "over.conf"), "[default]\ntimezone = UTC\n[nzhost:5480/SALES]\ntime_zone = Europe/Warsaw\n")
    check("timezone in [default] and time_zone in the target section: the target wins, no error",
          sql_of(resf.(nil, files.(nil, f))) == ["SET TIME ZONE 'Europe/Warsaw'"], inspect(resf.(nil, files.(nil, f))))

    # ---- the file trust checks (POSIX) ---------------------------------------------
    ok_text = "[default]\npriority = LOW\n"
    f = write(Path.join(tmp, "gw.conf"), ok_text, 0o660)
    check("a group-writable file is refused", emsg(resf.(nil, files.(nil, f))) =~ "is refused: it is group-writable or world-writable")
    f = write(Path.join(tmp, "ww.conf"), ok_text, 0o602)
    check("a world-writable file is refused", emsg(resf.(nil, files.(f, nil))) =~ "is refused: it is group-writable or world-writable")
    real = write(Path.join(tmp, "real.conf"), ok_text)
    link = Path.join(tmp, "link.conf")
    File.ln_s!(real, link)
    check("a symbolic link is refused", emsg(resf.(nil, files.(nil, link))) =~ "is refused: it is a symbolic link")
    File.mkdir_p!(Path.join(tmp, "realdir"))
    write(Path.join(tmp, "realdir/s.conf"), ok_text)
    File.ln_s!(Path.join(tmp, "realdir"), Path.join(tmp, "linkdir"))
    e = emsg(resf.(nil, files.(nil, Path.join(tmp, "linkdir/s.conf"))))
    check("a file in a folder that is a symbolic link is refused", e =~ "its folder" and e =~ "is a symbolic link", e)
    check("a folder in place of the file is refused", emsg(resf.(nil, files.(nil, Path.join(tmp, "realdir")))) =~ "it is not a regular file")
    # Owner: the user file must be owned by the current uid or root; the
    # machine file by root. The test changes the uid that the check expects.
    Session.put_current_uid(me + 1)
    e = emsg(Session.resolve("nzhost", 5480, "SALES", nil, files.(nil, real), :os.type(), me + 7))
    check("a user file of another owner is refused", (me == 0 and match?({:ok, _}, Session.resolve("nzhost", 5480, "SALES", nil, files.(nil, real), :os.type(), me + 7))) or
            e =~ "is refused: it is owned by uid #{me}, not by the current user or root", e)
    e = emsg(Session.resolve("nzhost", 5480, "SALES", nil, files.(real, nil), :os.type(), me + 7))
    check("a machine file that root does not own is refused", e =~ "is refused: it is owned by uid #{me}, not by root", e)
    Session.put_current_uid(me)
    check("a user file of the current user is accepted", sql_of(resf.(nil, files.(nil, real))) == ["ALTER SESSION SET PRIORITY TO LOW"])
    e = emsg(Session.resolve("h", 5480, "d", nil, files.(nil, real), {:win32, :nt}, me))
    check("on Windows an existing session file is refused (no owner check is possible): fail closed",
          e =~ "is refused: this driver cannot check the owner and the access rights of a file on Windows", e)
    check("on Windows a missing file is not an error",
          match?({:ok, _}, Session.resolve("h", 5480, "d", nil, files.(nil, Path.join(tmp, "none.conf")), {:win32, :nt}, me)))
    check("no HOME: no user file, and no relative path",
          Session.default_paths(%{"HOME" => ""}, {:unix, :linux}) == {"/etc/smartwire/session.conf", nil})

    # ---- the site catalog ---------------------------------------------------------------
    site = fn rows -> write(Path.join(tmp, "site.json"), ~s({"settings": [#{Enum.join(rows, ",")}]})) end
    row = fn name, extra -> ~s({"rule_order": 500, "name": "#{name}", "aliases": [], "apply": "set", "type": "bool", "is_active": true#{extra}}) end
    cat_env = fn path -> Map.merge(files.(nil, nil), %{"SMARTWIRE_SESSION_CATALOG" => path}) end

    p = site.([row.("enable_new_thing", ~s(, "sql_template": "SET ENABLE_NEW_THING TO {value}"))])
    check("a site row adds a setting with no code change",
          sql_of(resf.(%{enable_new_thing: true}, cat_env.(p))) == ["SET ENABLE_NEW_THING TO TRUE"], inspect(resf.(%{enable_new_thing: true}, cat_env.(p))))
    check("without the site catalog the name is unknown", emsg(res(%{enable_new_thing: true})) =~ "unknown session setting")

    p = site.([~s({"rule_order": 60, "name": "Priority", "aliases": [], "apply": "set", "type": "enum", "allowed": ["LOW"], "is_active": false, "reason_excluded": "the site forbids it", "sql_template": "ALTER SESSION SET PRIORITY TO {value}"})])
    e = emsg(resf.(%{priority: "LOW"}, cat_env.(p)))
    check("a site row switches a shipped row off (names equal after normalisation)", e =~ "session setting 'priority' is not enabled: the site forbids it", e)

    for {name, r, want} <- [
          {"a template with ';'", row.("x1", ~s(, "sql_template": "SET X TO {value}; DROP TABLE t")), "must not contain"},
          {"a template with a quote", row.("x1", ~s(, "sql_template": "SET X TO '{value}'")), "must not contain"},
          {"a template with a comment", row.("x1", ~s(, "sql_template": "SET X TO {value} --")), "must not contain"},
          {"a template without {value}", row.("x1", ~s(, "sql_template": "SET X TO 1")), "exactly once"},
          {"a template with {value} twice", row.("x1", ~s(, "sql_template": "SET {value} TO {value}")), "exactly once"},
          {"a template that is not SET", row.("x1", ~s(, "sql_template": "DROP TABLE {value}")), "must start with SET or ALTER SESSION SET"},
          {"an active row with no template", row.("x1", ""), "needs a sql_template"},
          {"a client row that the driver does not implement",
           ~s({"rule_order": 1, "name": "x_client", "aliases": [], "apply": "client", "type": "int", "is_active": true}), "apply=client is not implemented by this driver"},
          {"an enum value that is not a plain word",
           ~s({"rule_order": 1, "name": "x_enum", "aliases": [], "apply": "set", "type": "enum", "allowed": ["A B"], "is_active": true, "sql_template": "SET X TO {value}"}), "is not a plain word"},
          {"an alias that collides with a shipped name", row.("x2", ~s(, "sql_template": "SET X TO {value}")) |> String.replace(~s("aliases": []), ~s("aliases": ["Time Zone"])), "collides with row"}
        ] do
      e = emsg(resf.(nil, cat_env.(site.([r]))))
      check("site catalog: #{name} is an error when the catalog loads: #{want}", e =~ want, e)
    end

    check("a missing site catalog is an error", emsg(resf.(nil, cat_env.(Path.join(tmp, "nosite.json")))) =~ "the file does not exist")
    check("a malformed site catalog is an error", emsg(resf.(nil, cat_env.(write(Path.join(tmp, "site.json"), "{settings: ")))) =~ "cannot read the session catalog site file")
    p = site.([row.("enable_new_thing", ~s(, "sql_template": "SET ENABLE_NEW_THING TO {value}"))])
    File.chmod!(p, 0o666)
    check("a world-writable site catalog is refused", emsg(resf.(nil, cat_env.(p))) =~ "is refused: it is group-writable or world-writable")
    File.chmod!(p, 0o600)
    e = emsg(Session.resolve("h", 5480, "d", nil, cat_env.(p), :os.type(), me + 7))
    check("a site catalog that root does not own is refused", e =~ "not by root", e)
    # The parse is cached by path, size and mtime; the trust check is not.
    {:ok, _} = resf.(nil, cat_env.(p))
    File.chmod!(p, 0o606)
    check("the trust check runs on every connect, also when the parse is cached", emsg(resf.(nil, cat_env.(p))) =~ "is refused")

    # ---- connect: apply, failure, notices, query timeout ----------------------------------
    {port, st} = start(fn sql ->
      cond do
        String.starts_with?(sql, "SET ") or String.starts_with?(sql, "ALTER SESSION") -> {:send, ctag("SET VARIABLE")}
        sql == "notices" -> {:send, Enum.map_join(1..150, &notice("n#{&1}")) <> ctag("CALL")}
        sql == "two" -> {:send, notice("a") <> ctag("INSERT 0 1") <> notice("b") <> notice("c") <> select1("1")}
        sql == "slow" -> {:delay, 5_000, select1("1")}
        true -> {:send, select1("1")}
      end
    end)

    System.put_env("SMARTWIRE_SESSION_PRIORITY", "low")
    {:ok, c} = connect(port, session: [time_zone: "Europe/Warsaw", client_application_name: "it's"])
    System.delete_env("SMARTWIRE_SESSION_PRIORITY")
    sent = log(st)
    check("connect applies the settings after the bootstrap statements, in rule_order, one statement each",
          Enum.drop(sent, 3) == ["SET TIME ZONE 'Europe/Warsaw'", "SET CLIENT_APPLICATION_NAME TO 'it''s'", "ALTER SESSION SET PRIORITY TO LOW"] and
            hd(sent) =~ "client_version", inspect(sent))

    {:ok, r} = SmartWire.query(c, "notices")
    check("a statement keeps at most the last 100 notices, oldest first",
          length(r.notices) == 100 and hd(r.notices) =~ "n51" and List.last(r.notices) =~ "n150", inspect({length(r.notices), Enum.take(r.notices, 2)}))
    {:ok, [one]} = SmartWire.query_multi(c, "notices")
    check("the result of one statement holds at most 100 notices too (the cap is at the read, not only at the merge)",
          length(one.notices) == 100 and hd(one.notices) =~ "n51", inspect(length(one.notices)))
    {:ok, rs} = SmartWire.query_multi(c, "two")
    check("each statement of a text has its own notices", Enum.map(rs, &length(&1.notices)) == [1, 2], inspect(rs))
    {:ok, r} = SmartWire.query(c, "two")
    check("query/2 gives the notices of every statement of the text", length(r.notices) == 3, inspect(r.notices))
    {:ok, r} = SmartWire.query(c, "SELECT 1")
    check("the notices of a statement do not stay for the next one", r.notices == [], inspect(r.notices))
    SmartWire.close(c)

    n = length(log(st))
    r = connect(port, session: %{priority: "URGENT"})
    check("a bad value fails connect/1 before any network I/O", match?({:error, _}, r) and length(log(st)) == n, inspect(r))
    r = connect(port, session: "priority=LOW")
    check("a session option that is no map or keyword list is an error", match?({:error, "the connect option session must be" <> _}, r), inspect(r))
    {:ok, c} = connect(port)
    check("no setting: no extra statement", length(log(st)) == n + 3, inspect(log(st)))
    SmartWire.close(c)

    # A failed SET fails the connection and closes the socket.
    {port2, st2} = start(fn sql ->
      if String.starts_with?(sql, "SET INLIST"), do: {:send, err("'inlist_threshold' is not a valid option name")}, else: {:send, ctag("SET VARIABLE")}
    end)

    r = connect(port2, session: %{time_zone: "UTC", inlist_threshold: 5, max_query_restarts: 1})
    m = emsg(r)
    check("a failed SET fails connect/1 with the name, the server text and the source",
          m =~ "session setting 'inlist_threshold' failed" and m =~ "is not a valid option name" and
            m =~ "(from the connect option session)", m)
    check("no later setting is sent after the failed one", not Enum.any?(log(st2), &(&1 =~ "MAX_QUERY_RESTARTS")), inspect(log(st2)))

    # query_timeout: the cancel request goes out, the error says that the
    # query timeout expired, and the connection stays usable.
    {:ok, c} = connect(port, session: %{query_timeout: 1}, timeout: 60_000)
    check("the session setting gives the default query timeout", c.query_timeout == 1)
    clear(st)
    t0 = System.monotonic_time(:millisecond)
    r = SmartWire.query(c, "slow")
    took = System.monotonic_time(:millisecond) - t0
    check("a statement longer than query_timeout is an error that names the query timeout",
          emsg(r) =~ "timeout: the query timeout expired" and emsg(r) =~ "query_timeout of 1 s", inspect(r))
    check("the cancel request went out at the timeout moment, not at the read timeout",
          "CANCEL" in seen(st) and took < 15_000, inspect({seen(st), took}))
    r = SmartWire.query(SmartWire.put_query_timeout(c, 0), "SELECT 1")
    check("the connection stays usable, and a per-statement value replaces the default", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    check("put_query_timeout/2 refuses a value that is not 0..2147483",
          match?(%ArgumentError{}, (try do SmartWire.put_query_timeout(c, -1) rescue e -> e end)))
    SmartWire.close(c)

    # 9.10.1 with the query timeout: the timeout moment comes while the
    # reader takes bytes that are already received, and the 'Z' follows.
    # The cancel is held and never sent: the statement is a success.
    # The fake sends the whole answer in ONE send, so every byte is on its
    # way before the timeout moment and no pause of the sender can look
    # like a server that still works. The number of notices comes from a
    # measurement on this machine: the driver must need about 3 s to read
    # them, so the timeout moment (1 s) comes in the middle of the read. The
    # bound of 1 s of reading is moved away for this case, so that a slow
    # machine does not reach it: the case proves that the 'Z' makes the
    # held cancel void.
    big = fn n -> {:send, :binary.copy(notice("x"), n) <> select1("7")} end

    flood_on =
      {:exchange, "",
       fn s ->
         # A paced flow: the reader keeps up, so the answer after the
         # cancel is short and the drain ends in time on a slow machine.
         note = :binary.copy(notice("x"), 5)
         Stream.repeatedly(fn -> Process.sleep(1); :gen_tcp.send(s, note) end)
         |> Enum.find(fn r -> r != :ok or "CANCEL" in seen(st) end)
         :gen_tcp.send(s, emsg_cancelled() <> z())
       end}

    script(st, fn sql ->
      case sql do
        "big " <> n -> big.(String.to_integer(n))
        "flood_on" -> flood_on
        _ -> {:send, select1("1")}
      end
    end)

    {:ok, c0} = connect(port, timeout: 60_000)
    t0 = System.monotonic_time(:millisecond)
    {:ok, _} = SmartWire.query(c0, "big 40000")
    per = max(System.monotonic_time(:millisecond) - t0, 1) / 40_000
    SmartWire.close(c0)
    n_big = min(trunc(3_000 / per), 160_000)

    {:ok, c} = connect(port, session: %{query_timeout: 1}, timeout: 60_000)
    clear(st)
    Application.put_env(:smart_wire, :late_cancel_read_ms, 120_000)
    r = SmartWire.query(c, "big #{n_big}")
    Application.delete_env(:smart_wire, :late_cancel_read_ms)
    check("the timeout moment passes while the answer still comes and then ends: no cancel request, the result stands",
          match?({:ok, %{rows: [["7"]]}}, r) and "CANCEL" not in seen(st), inspect({seen(st), r |> inspect() |> String.slice(0, 120)}))
    clear(st)
    t0 = System.monotonic_time(:millisecond)
    r = SmartWire.query(c, "flood_on")
    took = System.monotonic_time(:millisecond) - t0
    check("an answer that never ends: the held cancel goes out (a probe miss, or the bound of 1 s of reading), and the error is the query timeout",
          emsg(r) =~ "timeout: the query timeout expired" and "CANCEL" in seen(st) and not (emsg(r) =~ "connection is closed"),
          inspect({seen(st), took, r |> inspect() |> String.slice(0, 160)}))
    r = SmartWire.query(c, "SELECT 1")
    check("after the held cancel the connection is in step", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    SmartWire.close(c)

    # 9.6.1: no cancel key and a query timeout: the statement is not sent.
    {port3, st3} = start(fn _ -> {:send, select1("1")} end, no_key: true)
    {:ok, c} = connect(port3, session: %{query_timeout: 5})
    clear(st3)
    r = SmartWire.query(c, "SELECT 1")
    check("no cancel key and a query timeout: the statement fails before it is sent",
          emsg(r) =~ "query_timeout is set but the server sent no cancel key, so the driver cannot enforce it" and seen(st3) == [],
          inspect({r, seen(st3)}))
    e = try do Enum.to_list(SmartWire.stream(c, "SELECT 1")) rescue e in SmartWire.Error -> e.message end
    check("the same for a stream", is_binary(e) and e =~ "no cancel key" and seen(st3) == [], inspect(e))
    r = SmartWire.query(SmartWire.put_query_timeout(c, 0), "SELECT 1")
    check("with no query timeout the statement runs", match?({:ok, _}, r), inspect(r))
    check("cancel/1 with nothing to cancel returns false, key or no key", SmartWire.cancel(c) == false)
    SmartWire.close(c)

    File.rm_rf!(tmp)
    IO.puts("pass #1073")
  end
end

Session1073Test.run()
