# Guard test for #134: offering TLS 1.3 must not lose a TLS 1.2-only server
# with RSA key exchange (the NPS 7.2 shape: TLS 1.2, static RSA).
#
# A loopback fake appliance answers the NPS handshake, then runs an Erlang
# :ssl SERVER that accepts only TLS 1.2 and only RSA-key-exchange suites.
# The test asserts that the TLS handshake succeeds and negotiates TLS 1.2
# with key_exchange :rsa. With a client versions list of [:"tlsv1.3"] only,
# the handshake fails and this test fails.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

{:ok, _} = Application.ensure_all_started(:ssl)

rsa = {:rsa, 2048, 65537}
# RSA key exchange needs keyEncipherment in the server certificate.
key_usage = {:Extension, {2, 5, 29, 15}, true, [:digitalSignature, :keyEncipherment]}
%{server_config: server_config} =
  :public_key.pkix_test_data(%{
    server_chain: %{root: [key: rsa, digest: :sha256], intermediates: [], peer: [key: rsa, digest: :sha256, extensions: [key_usage]]},
    client_chain: %{root: [key: rsa, digest: :sha256], intermediates: [], peer: [key: rsa, digest: :sha256]}
  })

rsa_suites =
  :ssl.cipher_suites(:all, :"tlsv1.2")
  |> Enum.filter(&(&1.key_exchange == :rsa))

check.(rsa_suites != [], "OTP offers no RSA key-exchange suite for TLS 1.2")

server_opts =
  Keyword.take(server_config, [:cert, :key, :cacerts]) ++
    [versions: [:"tlsv1.2"], ciphers: rsa_suites]

recv_frame = fn s ->
  {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
  {:ok, <<op::16, _::binary>>} = :gen_tcp.recv(s, n - 4, 10_000)
  op
end

for lvl <- [2, 3] do
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()

  spawn(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    1 = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
    2 = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
    11 = recv_frame.(s); :ok = :gen_tcp.send(s, "S")
    12 = recv_frame.(s)
    result =
      case :ssl.handshake(s, server_opts, 10_000) do
        {:ok, tls} ->
          {:ok, info} = :ssl.connection_information(tls, [:protocol, :selected_cipher_suite])
          :ssl.close(tls)
          {:ok, info[:protocol], info[:selected_cipher_suite].key_exchange}

        other ->
          :gen_tcp.close(s)
          {:failed, other}
      end
    send(parent, {:server, result})
  end)

  # The fake closes after the TLS handshake, so connect/1 itself returns an
  # error after TLS. Only the server's view of the handshake matters here.
  _ = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u",
                        password: "p", security_level: lvl)
  result = receive do {:server, r} -> r after 15_000 -> :no_server_result end
  :gen_tcp.close(lsock)

  check.(result == {:ok, :"tlsv1.2", :rsa},
         "security_level #{lvl}: TLS 1.2 RSA-only server must still connect, got #{inspect(result)}")
  IO.puts("ok #134 security_level #{lvl}: TLS 1.2-only RSA server -> tlsv1.2, key_exchange :rsa")
end
