# Regression test for #63: a cleartext 'N' answer to SSL_NEGOTIATE is fatal
# when the caller asked for certificate verification (:ssl_verify ca/full or
# :ssl_root_cert), at every security_level. A loopback fake server plays an
# on-path attacker that answers 'N' to every handshake frame; the entry point
# is SmartWire.connect/1. Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

# #889: a path inside a fresh temporary directory that is never created, so
# no other process on a shared host can have a file there.
missing = Path.join([System.tmp_dir!(), "sw63-" <> Base.encode16(:crypto.strong_rand_bytes(8)), "ca.pem"])

# Returns {connect_result, frame_after_ssl_negotiate | nil}.
strip = fn opts ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)
  parent = self()

  spawn(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)
    for _ <- 1..3 do
      {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
      {:ok, _} = :gen_tcp.recv(s, n - 4, 10_000)
      :ok = :gen_tcp.send(s, "N")
    end
    after_frame =
      case :gen_tcp.recv(s, 4, 5_000) do
        {:ok, <<n::32>>} ->
          case :gen_tcp.recv(s, n - 4, 5_000) do
            {:ok, b} -> b
            _ -> nil
          end
        _ -> nil
      end
    :gen_tcp.close(s)
    send(parent, {:after, after_frame})
  end)

  res = SmartWire.connect([host: "127.0.0.1", port: port, database: "D", user: "u", password: "p"] ++ opts)
  after_frame = receive do {:after, a} -> a after 10_000 -> :no_server_reply end
  :gen_tcp.close(lsock)
  {res, after_frame}
end

for opts <- [[security_level: 2, ssl_verify: "ca"],
             [security_level: 2, ssl_verify: " FULL "],
             [security_level: 0, ssl_root_cert: missing]] do
  {res, a} = strip.(opts)
  check.(match?({:error, m} when is_binary(m), res) and
           String.contains?(elem(res, 1), "certificate verification was requested"),
         "#{inspect(opts)}: must refuse 'N', got #{inspect(res)}")
  check.(a == nil, "#{inspect(opts)}: no frame may follow the stripped 'N', got #{inspect(a)}")
  IO.puts("ok #63 'N' refused #{inspect(opts)}")
end

{_res, a} = strip.([security_level: 2, ssl_verify: "none"])
check.(is_binary(a) and binary_part(a, 0, 3) == <<0, 3, ?u>>, "control: USER frame expected, got #{inspect(a)}")
IO.puts("ok #63 control: level 2 without verification still continues")

# #56: a DBOS field size above 64 KiB is refused at descriptor parse
desc = fn fs -> <<0::32, 0::32, 0::32, 0::32, 0::32, 0::32, 0::32, 0::32, 1::signed-32,
                  21::signed-32, fs::signed-32, 0::32, 0::32, 0::32, 0::32, 0::32, 0::32, 0::32>> end
for fs <- [65537, 2147483647, -1] do
  r = try do
        SmartWire.Dbos.parse(desc.(fs)); :parsed
      rescue
        e in ArgumentError -> e.message
      end
  check.(is_binary(r) and String.contains?(r, "field size"), "field size #{fs}: must raise, got #{inspect(r)}")
end
check.(SmartWire.Dbos.parse(desc.(65536)).num_fields == 1, "control: 65536 parses")
IO.puts("ok #56 Elixir field size bounded")

# #72: the varying index is bounded and every step must move forward
vdesc = fn idx -> <<0::32, 0::32, 0::32, 0::32, 0::32, 0::32, 2::32, 0::32, 1::signed-32,
                    16::signed-32, 10::signed-32, 0::32, idx::signed-32, 0::32, 0::32, 0::32, 0::32, 0::32>> end
for {idx, want} <- [{2147483647, "varying index"}, {-1, "varying index"}, {1, "varying field length 0"}] do
  task = Task.async(fn ->
    try do
      SmartWire.Dbos.decode_tuple(SmartWire.Dbos.parse(vdesc.(idx)), <<4::32, 0, 0, 0, 0>>, 1); :decoded
    rescue
      e in ArgumentError -> e.message
    end
  end)
  r = case Task.yield(task, 5000) || Task.shutdown(task, :brutal_kill) do
        {:ok, v} -> v
        nil -> :spinning
      end
  check.(is_binary(r) and String.contains?(r, want), "#72 idx #{idx}: want #{inspect(want)}, got #{inspect(r)}")
end
IO.puts("ok #72 Elixir varying walk bounded")
