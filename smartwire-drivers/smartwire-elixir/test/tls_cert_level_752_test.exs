# Test for #752: a certificate check (:ssl_verify ca/full or :ssl_root_cert)
# needs a TLS session. Level 1 is refused before any network I/O, with a
# configuration error and no "on-path attacker" text. Level 0 asks for TLS
# (level 2 on the wire); before, it sent 0 and the server answered 'N'.
#
# Offline: a loopback fake server answers 'N' and reports the level asked.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

# #889: a path inside a fresh temporary directory that is never created, so
# no other process on a shared host can have a file there.
missing = Path.join([System.tmp_dir!(), "sw752-" <> Base.encode16(:crypto.strong_rand_bytes(8)), "pin752.pem"])

# Returns {connect_result, level asked or nil when the client never connected}.
session = fn opts ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()

  spawn(fn ->
    with {:ok, s} <- :gen_tcp.accept(lsock, 1_500) do
      for _ <- 1..2 do
        {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 5_000)
        {:ok, _} = :gen_tcp.recv(s, n - 4, 5_000)
        :ok = :gen_tcp.send(s, "N")
      end
      {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 5_000)
      {:ok, <<_op::16, level::32>>} = :gen_tcp.recv(s, n - 4, 5_000)
      send(parent, {:level, level})
      :gen_tcp.send(s, "N")
      Process.sleep(300)
      :gen_tcp.close(s)
    end
  end)

  res = SmartWire.connect([host: "127.0.0.1", port: port, database: "D", user: "u", password: "p"] ++ opts)
  level = receive do {:level, l} -> l after 2_000 -> nil end
  :gen_tcp.close(lsock)
  {res, level}
end

for cert <- [[ssl_verify: "ca"], [ssl_verify: " FULL "], [ssl_root_cert: missing]] do
  {res, level} = session.([security_level: 1] ++ cert)
  check.(match?({:error, m} when is_binary(m), res) and
           String.contains?(elem(res, 1), "needs TLS, but security_level=1 allows only cleartext") and
           not String.contains?(elem(res, 1), "on-path"),
         "level 1 #{inspect(cert)}: configuration error expected, got #{inspect(res)}")
  check.(level == nil, "level 1 #{inspect(cert)}: the refusal must come before any network I/O")
  IO.puts("ok #752 level 1 + #{inspect(cert)}: refused before any I/O")

  {_res, level} = session.([security_level: 0] ++ cert)
  check.(level == 2, "level 0 #{inspect(cert)}: must ask for TLS (level 2), asked #{inspect(level)}")
  IO.puts("ok #752 level 0 + #{inspect(cert)}: asks for TLS")
end

{_res, level} = session.(security_level: 0)
check.(level == 0, "control: level 0 stays 0, asked #{inspect(level)}")
IO.puts("ok #752 control: level 0 without a certificate check is unchanged")
