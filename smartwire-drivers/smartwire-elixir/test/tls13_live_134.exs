# Live check for #134: with TLS 1.3 offered, the driver still connects to
# every appliance at security_level 2 and 3, and reports what the session
# negotiated. NPS 7.2 and 11.2 answer with TLS 1.2 today.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/tls13_live_134.exs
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

env = fn k -> System.get_env(k) || "" end
hosts = env.("SMARTWIRE_TEST_HOSTS") |> String.split(",", trim: true)

if hosts == [] or env.("SMARTWIRE_TEST_USER") == "" or env.("SMARTWIRE_TEST_PASSWORD") == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

db = LiveTestDb.fetch!()

failed =
  for {host, i} <- Enum.with_index(hosts, 1), lvl <- [2, 3], reduce: 0 do
    failed ->
      case SmartWire.connect(host: host, database: db, user: env.("SMARTWIRE_TEST_USER"),
                             password: env.("SMARTWIRE_TEST_PASSWORD"), security_level: lvl) do
        {:ok, c} ->
          {:ok, info} = :ssl.connection_information(c.sock, [:protocol, :selected_cipher_suite])
          {:ok, res} = SmartWire.query(c, "SELECT 1")
          SmartWire.close(c)
          IO.puts("ok appliance #{i} security_level=#{lvl}: #{info[:protocol]} " <>
                    "#{inspect(info[:selected_cipher_suite])} SELECT 1 = #{hd(hd(res.rows))}")
          failed

        {:error, why} ->
          IO.puts("FAILED appliance #{i} security_level=#{lvl}: #{inspect(why)}")
          failed + 1
      end
  end

IO.puts("#{length(hosts) * 2 - failed} passed, #{failed} failed")
System.halt(if failed > 0, do: 1, else: 0)
