# Live #134 phase 2: forward-secrecy warning and require_forward_secrecy.
# For each host: connect at security_level 3 without the option (count the
# Logger warnings, run SELECT 1), then with require_forward_secrecy: true. A
# host that gave the warning must refuse with the option; a host without the
# warning must connect with the option. Light queries only.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#   [SMARTWIRE_TEST_EXPECT="nofs,fs"] elixir test/forward_secrecy_e2e.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

# (#1074) The test database comes only from SMARTWIRE_TEST_DB: no default.
defmodule LiveTestDb do
  def fetch! do
    case System.get_env("SMARTWIRE_TEST_DB") do
      v when v in [nil, ""] ->
        IO.puts("set SMARTWIRE_TEST_DB to the test database: this test has no default database")
        System.halt(2)

      v ->
        v
    end
  end
end

defmodule FsLiveCapture do
  def log(%{msg: msg}, %{config: %{pid: pid}}) do
    text =
      case msg do
        {:string, s} -> IO.chardata_to_string(s)
        {:report, r} -> inspect(r)
        {f, a} when is_list(a) -> :io_lib.format(f, a) |> IO.chardata_to_string()
      end

    send(pid, {:log, text})
  end
end

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)
expect = env.("SMARTWIRE_TEST_EXPECT") |> String.split(",", trim: true)

if hosts == [] or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

db = LiveTestDb.fetch!()
:ok = :logger.add_handler(:fs_live, FsLiveCapture, %{config: %{pid: self()}})

drain = fn ->
  Stream.repeatedly(fn -> receive do {:log, t} -> t after 200 -> nil end end)
  |> Enum.take_while(& &1)
end

base = fn host ->
  [host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
   password: env.("SMARTWIRE_TEST_PASSWORD"), security_level: 3]
end

failed =
  for {host, i} <- Enum.with_index(hosts, 1), reduce: 0 do
    failed ->
      drain.()
      value =
        case SmartWire.connect(base.(host)) do
          {:ok, c} ->
            {:ok, res} = SmartWire.query(c, "SELECT 1")
            SmartWire.close(c)
            hd(hd(res.rows))

          {:error, why} ->
            "error: #{why}"
        end

      warnings = drain.() |> Enum.count(&String.contains?(&1, "TLS session without forward secrecy"))
      fs = warnings == 0
      IO.puts("host #{i}: default -> SELECT 1 = #{value}, forward-secrecy warnings = #{warnings}")
      failed = if to_string(value) == "1" and warnings <= 1, do: failed, else: failed + 1
      want = Enum.at(expect, i - 1)

      failed =
        if want && want != if(fs, do: "fs", else: "nofs") do
          IO.puts("host #{i}: FAILED expected #{want}")
          failed + 1
        else
          failed
        end

      case SmartWire.connect(base.(host) ++ [require_forward_secrecy: true]) do
        {:ok, c} ->
          {:ok, res} = SmartWire.query(c, "SELECT 1")
          SmartWire.close(c)
          IO.puts("host #{i}: require_forward_secrecy -> connected, SELECT 1 = #{hd(hd(res.rows))}")
          if fs, do: failed, else: failed + 1

        {:error, why} ->
          IO.puts("host #{i}: require_forward_secrecy -> refused: #{why}")
          if not fs and String.contains?(why, "forward secrecy"), do: failed, else: failed + 1
      end
  end

IO.puts(if failed == 0, do: "PASS", else: "FAIL (#{failed})")
System.halt(if failed == 0, do: 0, else: 1)
