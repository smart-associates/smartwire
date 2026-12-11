# Regression test for #134: the TLS ClientHello must offer TLS 1.3.
#
# The driver pinned :versions to TLS 1.2 and lower, so it could never use
# TLS 1.3 and never a post-quantum key exchange, even with an appliance that
# offers them. A loopback fake appliance answers the NPS handshake, asks for
# TLS ('S'), then reads the ClientHello and parses its supported_versions
# extension. The entry point is SmartWire.connect/1. The fake closes after the
# ClientHello, so connect/1 returns an error: that is expected.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

recv_frame = fn s ->
  {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
  {:ok, <<op::16, rest::binary>>} = :gen_tcp.recv(s, n - 4, 10_000)
  {op, rest}
end

# Walk the extension block and return a map of type => data.
parse_exts = fn parse_exts, bin, acc ->
  case bin do
    <<t::16, l::16, d::binary-size(l), rest::binary>> -> parse_exts.(parse_exts, rest, Map.put(acc, t, d))
    _ -> acc
  end
end

u16_list = fn bin -> for <<v::16 <- bin>>, do: v end

capture_hello = fn opts ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()

  spawn(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    # CLIENT_BEGIN (1) and DB (2) get 'N'; SSL_NEGOTIATE (11) gets 'S'.
    {1, _} = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
    {2, _} = recv_frame.(s); :ok = :gen_tcp.send(s, "N")
    {11, _} = recv_frame.(s); :ok = :gen_tcp.send(s, "S")
    {12, _} = recv_frame.(s)
    {:ok, <<0x16, _::16, len::16>>} = :gen_tcp.recv(s, 5, 10_000)
    {:ok, record} = :gen_tcp.recv(s, len, 10_000)
    :gen_tcp.close(s)
    send(parent, {:hello, record})
  end)

  res = SmartWire.connect([host: "127.0.0.1", port: port, database: "D", user: "u", password: "p"] ++ opts)
  hello = receive do {:hello, h} -> h after 10_000 -> nil end
  :gen_tcp.close(lsock)
  {res, hello}
end

for opts <- [[security_level: 3], [security_level: 2]] do
  {_res, hello} = capture_hello.(opts)
  check.(is_binary(hello), "#{inspect(opts)}: no ClientHello captured")

  <<1, hlen::24, body::binary-size(hlen), _::binary>> = hello
  <<_legacy::16, _random::binary-size(32), sid_len, _::binary-size(sid_len),
    cs_len::16, _::binary-size(cs_len), c_len, _::binary-size(c_len),
    ext_len::16, exts::binary-size(ext_len), _::binary>> = body
  exts = parse_exts.(parse_exts, exts, %{})

  check.(Map.has_key?(exts, 0x002B),
         "#{inspect(opts)}: ClientHello has no supported_versions extension (TLS 1.2 maximum)")
  <<n, list::binary-size(n), _::binary>> = exts[0x002B]
  versions = u16_list.(list)
  check.(0x0304 in versions, "#{inspect(opts)}: TLS 1.3 not offered, versions #{inspect(versions)}")
  check.(0x0303 in versions, "#{inspect(opts)}: TLS 1.2 not offered, versions #{inspect(versions)}")
  check.(Map.has_key?(exts, 0x0033), "#{inspect(opts)}: TLS 1.3 needs a key_share extension")
  IO.puts("ok #134 TLS 1.3 offered #{inspect(opts)}: versions #{inspect(Enum.map(versions, &Integer.to_string(&1, 16)))}")
end
