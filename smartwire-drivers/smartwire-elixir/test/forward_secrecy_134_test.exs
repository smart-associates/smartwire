# Test for #134 phase 2: a TLS session without forward secrecy (TLS 1.2 with
# RSA key exchange, the NPS 7.2 shape) logs ONE Logger warning per
# connection, and require_forward_secrecy: true refuses it before any
# authentication byte.
#
# Offline: a loopback fake appliance answers the NPS handshake, then runs an
# Erlang :ssl server that accepts only TLS 1.2 and only RSA key exchange
# (AES256-SHA256) or only ECDHE-RSA. The fake reports the negotiated suite
# and the application bytes that the client sent after the TLS handshake.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

defmodule FsCapture do
  # An Erlang :logger handler that forwards each event to the test process.
  def log(%{level: level, msg: msg}, %{config: %{pid: pid}}) do
    text =
      case msg do
        {:string, s} -> IO.chardata_to_string(s)
        {:report, r} -> inspect(r)
        {f, a} when is_list(a) -> :io_lib.format(f, a) |> IO.chardata_to_string()
      end

    send(pid, {:log, level, text})
  end
end

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

{:ok, _} = Application.ensure_all_started(:ssl)
:ok = :logger.add_handler(:fs_capture, FsCapture, %{config: %{pid: self()}})

rsa = {:rsa, 2048, 65537}
key_usage = {:Extension, {2, 5, 29, 15}, true, [:digitalSignature, :keyEncipherment]}
%{server_config: server_config} =
  :public_key.pkix_test_data(%{
    server_chain: %{root: [key: rsa, digest: :sha256], intermediates: [], peer: [key: rsa, digest: :sha256, extensions: [key_usage]]},
    client_chain: %{root: [key: rsa, digest: :sha256], intermediates: [], peer: [key: rsa, digest: :sha256]}
  })

suites = fn kx, cipher ->
  :ssl.cipher_suites(:all, :"tlsv1.2")
  |> Enum.filter(&(&1.key_exchange == kx and &1.cipher == cipher and &1.mac in [:sha256, :aead]))
end

rsa_suites = suites.(:rsa, :aes_256_cbc)
ecdhe_suites = suites.(:ecdhe_rsa, :aes_256_gcm)
check.(rsa_suites != [] and ecdhe_suites != [], "OTP lacks the test suites")

recv_frame = fn s ->
  {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
  {:ok, <<op::16, _::binary>>} = :gen_tcp.recv(s, n - 4, 10_000)
  op
end

# Reads until EOF or until the client sent its next frame (>= 4 bytes).
# Returns {bytes, eof?}.
read_after = fn s ->
  Enum.reduce_while(1..100, <<>>, fn _, acc ->
    case :gen_tcp.recv(s, 0, 5_000) do
      {:ok, d} when byte_size(acc <> d) >= 4 -> {:halt, {acc <> d, false}}
      {:ok, d} -> {:cont, acc <> d}
      {:error, :closed} -> {:halt, {acc, true}}
      {:error, _} -> {:halt, {acc, false}}
    end
  end)
end

# Returns {connect result, [log lines], server result}. Option _decline: true
# makes the fake answer 'N' (no TLS) at every level; without it the fake
# answers 'S' only at level 2 or 3, like an appliance that allows both. A
# declined session gives the server result {:declined, level, bytes, eof?}.
run = fn ciphers, extra ->
  {decline, extra} = Keyword.pop(extra, :_decline, false)
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()
  server_opts =
    Keyword.take(server_config, [:cert, :key, :cacerts]) ++ [versions: [:"tlsv1.2"], ciphers: ciphers]

  spawn(fn ->
    case :gen_tcp.accept(lsock, 3_000) do
      {:error, :timeout} -> send(parent, {:server, :no_connection})
      {:ok, s} ->
    1 = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
    2 = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
    {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
    {:ok, <<11::16, lvl::32, _::binary>>} = :gen_tcp.recv(s, n - 4, 10_000)
    if decline or lvl < 2 do
      :ok = :gen_tcp.send(s, "N")
      {bytes, eof} = read_after.(s)
      :gen_tcp.close(s)
      send(parent, {:server, {:declined, lvl, byte_size(bytes), eof}})
    else
    :ok = :gen_tcp.send(s, "S")
    12 = recv_frame.(s)
    result =
      case :ssl.handshake(s, server_opts, 10_000) do
        {:ok, tls} ->
          {:ok, info} = :ssl.connection_information(tls, [:selected_cipher_suite])
          name = to_string(:ssl.suite_to_openssl_str(info[:selected_cipher_suite]))
          got =
            case :ssl.recv(tls, 0, 5_000) do
              {:ok, data} -> byte_size(data)
              _ -> 0
            end
          :ssl.close(tls)
          {:ok, name, got}

        other ->
          :gen_tcp.close(s)
          {:failed, other}
      end
    send(parent, {:server, result})
    end
    end
  end)

  res = SmartWire.connect(Keyword.merge([host: "127.0.0.1", port: port, database: "D", user: "u",
                                         password: "p", security_level: 2], extra))
  srv = receive do {:server, r} -> r after 20_000 -> :no_server_result end
  :gen_tcp.close(lsock)
  :timer.sleep(100)
  logs = Stream.repeatedly(fn -> receive do {:log, l, t} -> {l, t} after 0 -> nil end end)
         |> Enum.take_while(& &1)
  {res, logs, srv}
end

fs_lines = fn logs ->
  for {lvl, t} <- logs, String.contains?(t, "TLS session without forward secrecy"), do: {lvl, t}
end

# 1. RSA key exchange, default: one warning naming protocol and cipher; goes on.
{res, logs, srv} = run.(rsa_suites, [])
check.(match?({:ok, "AES256-SHA256", n} when n > 0, srv),
       "rsa default: server must see the client go on, got #{inspect(srv)}")
lines = fs_lines.(logs)
check.(length(lines) == 1, "rsa default: exactly one warning expected, got #{inspect(logs)}")
check.(match?([{:warning, _}], lines), "rsa default: level must be :warning, got #{inspect(lines)}")
check.(match?([{_, t}] when is_binary(t), lines) and
         String.contains?(elem(hd(lines), 1), "TLSv1.2 AES256-SHA256"),
       "rsa default: warning must name protocol and cipher: #{inspect(lines)}")
check.(not match?({:error, "TLS session without forward secrecy" <> _}, res),
       "rsa default: must not refuse, got #{inspect(res)}")
IO.puts("ok #134 rsa default: one warning, connection continues")

# 2. RSA key exchange, require_forward_secrecy: refusal, no byte after TLS.
{res, _logs, srv} = run.(rsa_suites, require_forward_secrecy: true)
check.(match?({:error, msg} when is_binary(msg), res) and
         String.contains?(elem(res, 1), "forward secrecy") and
         String.contains?(elem(res, 1), "protocol TLSv1.2, cipher AES256-SHA256"),
       "rsa required: must refuse naming protocol and cipher, got #{inspect(res)}")
check.(match?({:ok, "AES256-SHA256", 0}, srv),
       "rsa required: no byte may follow the TLS handshake, got #{inspect(srv)}")
IO.puts("ok #134 rsa require_forward_secrecy: refused, 0 bytes sent after TLS")

# 3. ECDHE: no warning; the option does not block it.
for extra <- [[], [require_forward_secrecy: true]] do
  {res, logs, srv} = run.(ecdhe_suites, extra)
  check.(match?({:ok, "ECDHE-RSA-AES256-GCM-SHA384", n} when n > 0, srv),
         "ecdhe #{inspect(extra)}: server must see the client go on, got #{inspect(srv)} #{inspect(res)}")
  check.(fs_lines.(logs) == [], "ecdhe #{inspect(extra)}: no warning expected, got #{inspect(logs)}")
  IO.puts("ok #134 ecdhe #{inspect(extra)}: no warning, connection continues")
end

# 4. The pure rule and option validation.
check.(SmartWire.forward_secret?(:"tlsv1.3", :any), "TLS 1.3 is forward secret")
check.(SmartWire.forward_secret?(:"tlsv1.2", :dhe_rsa), "DHE is forward secret")
check.(not SmartWire.forward_secret?(:"tlsv1.2", :rsa), "RSA kx is not forward secret")
bad = try do
  SmartWire.connect(host: "127.0.0.1", port: 1, database: "D", user: "u", password: "p",
                    require_forward_secrecy: "yes")
rescue
  e in ArgumentError -> {:raised, e.message}
end
check.(match?({:raised, m} when is_binary(m), bad) and String.contains?(elem(bad, 1), "require_forward_secrecy"),
       "a non-boolean option must be refused, got #{inspect(bad)}")
IO.puts("ok #134 forward_secret? rule and option validation")

# 5. Cleartext (amendments 1 and 2): the option needs a TLS session.
clear = "require_forward_secrecy needs a TLS session, but the server declined TLS " <>
          "(or the security level allows cleartext); the connection was closed before authentication."
for level <- [0, 2] do
  {res, _logs, srv} = run.(ecdhe_suites, _decline: true, security_level: level, require_forward_secrecy: true)
  check.(res == {:error, clear}, "cleartext level #{level}: refusal expected, got #{inspect(res)}")
  check.(match?({:declined, 2, 0, true}, srv),
         "cleartext level #{level}: level 2 asked, EOF before any login byte expected, got #{inspect(srv)}")
  IO.puts("ok #134 cleartext level #{level} + require_forward_secrecy: refused, EOF before any login byte")
end
{res, _logs, srv} = run.(ecdhe_suites, security_level: 1, require_forward_secrecy: true)
check.(res == {:error, clear}, "level 1: refusal expected, got #{inspect(res)}")
check.(srv == :no_connection, "level 1: the refusal must come before any network I/O, got #{inspect(srv)}")
IO.puts("ok #134 level 1 (only unsecured) + require_forward_secrecy: refused before any I/O")
{_res, _logs, srv} = run.(ecdhe_suites, _decline: true, security_level: 0)
check.(match?({:declined, 0, n, _} when n >= 4, srv), "cleartext without the option: unchanged, got #{inspect(srv)}")
IO.puts("ok #134 cleartext without the option: unchanged")
{res, _logs, srv} = run.(ecdhe_suites, security_level: 0, require_forward_secrecy: true)
check.(match?({:ok, "ECDHE-RSA-AES256-GCM-SHA384", n} when n > 0, srv),
       "level 0 + option, TLS offered: must connect over TLS, got #{inspect(srv)} #{inspect(res)}")
IO.puts("ok #134 level 0 + require_forward_secrecy, TLS offered: connects over TLS")
