# Live TLS: security_level 2 (prefer) and 3 (require) on both generations.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" elixir test/tls_e2e.exs
hosts =
  case System.get_env("SMARTWIRE_TEST_HOSTS") do
    nil -> []
    "" -> []
    s -> String.split(s, ",")
  end

if hosts == [] do
  IO.puts("set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances")
  System.halt(2)
end

fail =
  for host <- hosts, lvl <- [2, 3], reduce: false do
    fail ->
      case SmartWire.connect(host: host, database: "DEVELOPMENT",
                           user: "admin", password: "password",
                           security_level: lvl) do
        {:ok, c} ->
          {:ok, res} = SmartWire.query(c, "SELECT 1")
          SmartWire.close(c)
          IO.puts("[#{host}] security_level=#{lvl} -> SELECT 1 = #{hd(hd(res.rows))}")
          fail
        {:error, why} ->
          IO.puts("[#{host}] security_level=#{lvl} -> [FAIL] #{inspect(why)}")
          true
      end
  end
System.halt(if fail, do: 1, else: 0)
