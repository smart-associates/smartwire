# Test for #179: the driver offers nothing below TLS 1.2 and no suite weaker
# than OpenSSL security level 1 allows (no RC4, DES, 3DES or MD5). A server
# that offers only TLS 1.0 or only TLS 1.1 is refused, and the error names the
# fix (enable_tls_v12 on NPS 7.x). TLS 1.2 with the static-RSA suite
# AES256-SHA256 (the NPS 7.2 shape) still connects.
#
# Offline: a loopback fake appliance answers the NPS handshake, then runs an
# Erlang :ssl server with the given protocol version and cipher suites.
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
key_usage = {:Extension, {2, 5, 29, 15}, true, [:digitalSignature, :keyEncipherment]}
%{server_config: server_config} =
  :public_key.pkix_test_data(%{
    server_chain: %{root: [key: rsa, digest: :sha256], intermediates: [], peer: [key: rsa, digest: :sha256, extensions: [key_usage]]},
    client_chain: %{root: [key: rsa, digest: :sha256], intermediates: [], peer: [key: rsa, digest: :sha256]}
  })

recv_frame = fn s ->
  {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
  {:ok, <<op::16, _::binary>>} = :gen_tcp.recv(s, n - 4, 10_000)
  op
end

# Returns {connect result, server result}.
run_session = fn version, suites ->
  server_opts =
    Keyword.take(server_config, [:cert, :key, :cacerts]) ++ [versions: [version], ciphers: suites]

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
          {:ok, info} = :ssl.connection_information(tls, [:protocol])
          :ssl.close(tls)
          {:ok, info[:protocol]}

        other ->
          :gen_tcp.close(s)
          {:failed, other}
      end
    send(parent, {:server, result})
  end)

  res =
    try do
      SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u",
                        password: "p", security_level: 2)
    rescue
      e -> {:raised, Exception.message(e)}
    end
  srv = receive do {:server, r} -> r after 15_000 -> :no_server_result end
  :gen_tcp.close(lsock)
  {res, srv}
end

fix = "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"
rsa_aes = fn v ->
  :ssl.cipher_suites(:all, v)
  |> Enum.filter(&(&1.key_exchange == :rsa and &1.cipher == :aes_256_cbc))
end

for {v, name} <- [{:tlsv1, "TLS 1.0"}, {:"tlsv1.1", "TLS 1.1"}] do
  {res, srv} = run_session.(v, rsa_aes.(v))
  check.(match?({:failed, _}, srv), "#{name}: the client must not negotiate #{name}, server got #{inspect(srv)}")
  # connect/1 returns {:error, message}; a raise is also accepted.
  check.(match?({tag, m} when tag in [:error, :raised] and is_binary(m), res) and
           String.contains?(elem(res, 1), fix),
         "#{name}: the error must name the fix, got #{inspect(res)}")
  IO.puts("ok #179 #{name}-only server refused, the error names the fix")
end

# The ClientHello offers no weak suite: a TLS 1.2 server with only 3DES or RC4
# must not negotiate.
weak =
  :ssl.cipher_suites(:all, :"tlsv1.2")
  |> Enum.filter(&(&1.key_exchange == :rsa and &1.cipher in [:"3des_ede_cbc", :rc4_128, :des_cbc]))
{_res, srv} = run_session.(:"tlsv1.2", weak)
check.(match?({:failed, _}, srv), "weak suites: the client must not offer 3DES, RC4 or DES, server got #{inspect(srv)}")
IO.puts("ok #179 the ClientHello offers no 3DES, RC4 or DES suite")

sha256 =
  :ssl.cipher_suites(:all, :"tlsv1.2")
  |> Enum.filter(&(&1.key_exchange == :rsa and &1.cipher == :aes_256_cbc and &1.mac == :sha256))
{_res, srv} = run_session.(:"tlsv1.2", sha256)
check.(srv == {:ok, :"tlsv1.2"}, "TLS 1.2 AES256-SHA256 (NPS 7.2): must connect, server got #{inspect(srv)}")
IO.puts("ok #179 TLS 1.2 with the static-RSA suite AES256-SHA256 still connects")

# Non-TLS bytes after 'S' (a plaintext 'E' frame, a proxy, the wrong port) are
# not a TLS version problem: the error must not name enable_tls_v12.
{:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
{:ok, port} = :inet.port(lsock)
spawn(fn ->
  {:ok, s} = :gen_tcp.accept(lsock, 10_000)
  1 = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
  2 = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
  11 = recv_frame.(s); :ok = :gen_tcp.send(s, "S")
  12 = recv_frame.(s)
  :ok = :gen_tcp.send(s, String.duplicate("EFATAL:  not a TLS server\0", 4))
  Process.sleep(1000)
  :gen_tcp.close(s)
end)
res =
  try do
    SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u",
                      password: "p", security_level: 2)
  rescue
    e -> {:raised, Exception.message(e)}
  end
:gen_tcp.close(lsock)
check.(match?({tag, m} when tag in [:error, :raised] and is_binary(m), res) and
         not String.contains?(elem(res, 1), "enable_tls_v12") and
         String.contains?(elem(res, 1), "non-TLS bytes after accepting TLS; check the host and port"),
       "non-TLS answer: the error must not name enable_tls_v12, got #{inspect(res)}")
IO.puts("ok #179 non-TLS bytes after S: no enable_tls_v12 text (#{inspect(res)})")
