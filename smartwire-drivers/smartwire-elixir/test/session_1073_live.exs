# Live #1073: every active row of the session settings catalog on real
# appliances. connect/1 sets each row to a value that is not its default;
# SHOW gives the value back as a notice. Then the sources: the environment
# and a user file. No cancel or timeout runs here (see late_cancel_1068_live.exs).
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... elixir test/session_1073_live.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
db = env.("SMARTWIRE_TEST_DB")

if hosts == [] or db == "" or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

Logger.configure(level: :error)
bad = :counters.new(1, [])

check = fn name, ok?, detail ->
  IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{name}#{if ok?, do: "", else: " " <> inspect(detail)}")
  unless ok?, do: :counters.add(bad, 1, 1)
end

{:ok, doc} = SmartWire.Json.decode(SmartWire.Session.shipped_text())
active = Enum.filter(doc["settings"], & &1["is_active"])

# A value for each row by its type, and the text that SHOW gives for it.
value = fn row ->
  case {row["name"], row["type"]} do
    {"time_zone", _} -> {"Asia/Tokyo", "Asia/Tokyo"}
    {"query_timeout", _} -> {600, nil}
    {"inlist_threshold", _} -> {7, "7"}
    {"max_query_restarts", _} -> {2, "2"}
    {_, "string"} -> {"i1073 o'k", "i1073 o'k"}
    {_, "enum"} -> {"LOW", nil}
    {_, "bool"} -> {false, ~r/off|false|\b0\b/i}
    {_, "number"} -> {2.0e6, ~r/2e\+?0?6|2000000/}
    {_, "int"} -> {5, "5"}
  end
end

for {host, i} <- Enum.with_index(hosts, 1) do
  base = [host: host, database: db, user: env.("SMARTWIRE_TEST_USER"), password: env.("SMARTWIRE_TEST_PASSWORD")]
  session = Map.new(active, fn row -> {row["name"], elem(value.(row), 0)} end)

  case SmartWire.connect(base ++ [session: session]) do
    {:ok, c} ->
      check.("host#{i}: connect/1 applies all #{map_size(session)} active settings", true, nil)
      check.("host#{i}: query_timeout is the client setting", c.query_timeout == 600, c.query_timeout)

      for row <- active, row["show"] != nil, {_, want} = value.(row), want != nil do
        r = SmartWire.query(c, "SHOW " <> row["show"])
        text = case r do {:ok, res} -> Enum.join(res.notices, " ") <> inspect(res.rows); other -> inspect(other) end
        ok = if is_binary(want), do: String.contains?(text, want), else: Regex.match?(want, text)
        check.("host#{i}: SHOW #{row["show"]} gives the value", match?({:ok, _}, r) and ok, text)
      end

      {:ok, r} = SmartWire.query(c, "SELECT 1")
      check.("host#{i}: a result of a statement with no notice has none", r.notices == [], r.notices)
      SmartWire.close(c)

    {:error, m} ->
      check.("host#{i}: connect/1 applies all active settings", false, m)
  end

  # The sources: the environment, and a user file that the connect option beats.
  tmp = Path.join(System.tmp_dir!(), "sw1073_live_#{System.pid()}")
  File.mkdir_p!(tmp)
  File.chmod!(tmp, 0o700)
  file = Path.join(tmp, "session.conf")
  File.write!(file, "[default]\ntime_zone = Europe/Warsaw\ninlist_threshold = 9\n")
  File.chmod!(file, 0o600)
  System.put_env("SMARTWIRE_SESSION_USER_FILE", file)
  System.put_env("SMARTWIRE_SESSION_MAX_QUERY_RESTARTS", "3")
  r = SmartWire.connect(base ++ [session: [time_zone: "UTC"]])
  System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
  System.delete_env("SMARTWIRE_SESSION_MAX_QUERY_RESTARTS")
  File.rm_rf!(tmp)

  case r do
    {:ok, c} ->
      show = fn what -> {:ok, res} = SmartWire.query(c, "SHOW " <> what); Enum.join(res.notices, " ") end
      check.("host#{i}: the connect option beats the user file", show.("TIME ZONE") =~ "UTC", show.("TIME ZONE"))
      check.("host#{i}: the user file gives a setting", show.("INLIST_THRESHOLD") =~ "9", show.("INLIST_THRESHOLD"))
      check.("host#{i}: the environment gives a setting", show.("MAX_QUERY_RESTARTS") =~ "3", show.("MAX_QUERY_RESTARTS"))
      SmartWire.close(c)

    {:error, m} ->
      check.("host#{i}: connect/1 with a user file and the environment", false, m)
  end

  r = SmartWire.connect(base ++ [session: %{time_zone: "No/Such_Zone"}])
  check.("host#{i}: a zone name that the client does not know is refused", match?({:error, _}, r), r)
end

if :counters.get(bad, 1) == 0, do: IO.puts("LIVE #1073 OK"), else: System.halt(1)
