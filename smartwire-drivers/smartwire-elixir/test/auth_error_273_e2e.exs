# Live #273: a refused login keeps the reason of the server. A wrong database
# (a framed 'E') must show 'Database "..." does not exist.'; a bad password
# (a bare 'E') must show the password failure. Nothing is created.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=.. \
#     elixir test/auth_error_273_e2e.exs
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
check = fn cond, m -> if cond, do: IO.puts("ok #{m}"), else: (IO.puts("FAILED: #{m}"); System.halt(1)) end

for {host, i} <- Enum.with_index(hosts, 1) do
  connect = fn database, password ->
    SmartWire.connect(host: host, database: database, user: env.("SMARTWIRE_TEST_USER"), password: password)
  end

  r = connect.("SW273_NOSUCH_DB", env.("SMARTWIRE_TEST_PASSWORD"))
  check.(match?({:error, _}, r) and elem(r, 1) =~ ~s(Database "SW273_NOSUCH_DB" does not exist.),
         "#{i}: a wrong database keeps the reason: #{inspect(r)}")

  r = connect.(db, "sw273-wrong-password")
  check.(match?({:error, _}, r) and elem(r, 1) =~ ~r/password/i,
         "#{i}: a bad password keeps the reason: #{inspect(r)}")

  {:ok, c} = connect.(db, env.("SMARTWIRE_TEST_PASSWORD"))
  check.(match?({:ok, _}, SmartWire.query(c, "select 1")), "#{i}: a good login still works")
  :ok = SmartWire.close(c)
end

IO.puts("ALL #273 LIVE CHECKS PASSED")
