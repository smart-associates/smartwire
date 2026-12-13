# Regression test (#85): under ssl_verify "full", a certificate that matches
# a pin must also name the host. Under "ca" a pin match alone passes.
# Real TLS handshakes on loopback against two self-signed certificates that
# openssl makes locally. Also #80: the placeholder scanner. Dummy data only.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
{:ok, _} = Application.ensure_all_started(:ssl)

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

dir = "/tmp/sw85_#{System.pid()}"
File.mkdir_p!(dir)

mk = fn name ->
  {_, 0} =
    System.cmd("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
      "-subj", "/CN=#{name}", "-addext", "subjectAltName=DNS:#{name}",
      "-keyout", "#{dir}/#{name}.key", "-out", "#{dir}/#{name}.pem"], stderr_to_stdout: true)
  {"#{dir}/#{name}.pem", "#{dir}/#{name}.key"}
end

{a_pem, a_key} = mk.("appa.example")
{b_pem, _b_key} = mk.("appb.example")

# Serve certificate A; connect with the given mode, pins and host.
handshake = fn mode, pins, host ->
  {:ok, l} = :ssl.listen(0, certfile: String.to_charlist(a_pem), keyfile: String.to_charlist(a_key),
    reuseaddr: true, versions: [:"tlsv1.2"])
  {:ok, {_, port}} = :ssl.sockname(l)
  spawn(fn ->
    {:ok, t} = :ssl.transport_accept(l, 10_000)
    _ = :ssl.handshake(t, 10_000)
  end)
  opts = [server_name_indication: String.to_charlist(host), versions: [:"tlsv1.2"]] ++
    SmartWire.verify_opts(mode, pins, host)
  r = :ssl.connect(~c"127.0.0.1", port, opts, 10_000)
  :ssl.close(l)
  r
end

r = handshake.("full", [a_pem, b_pem], "appb.example")
check.(match?({:error, _}, r), "full: pin A presented for host B must fail, got #{inspect(r)}")
r = handshake.("full", [a_pem, b_pem], "appa.example")
check.(match?({:ok, _}, r), "full: pin A for host A must pass, got #{inspect(r)}")
r = handshake.("full", [b_pem], "appb.example")
check.(match?({:error, _}, r), "full: no pin match must fail")
r = handshake.("ca", [a_pem, b_pem], "appb.example")
check.(match?({:ok, _}, r), "ca: a pin match alone must pass, got #{inspect(r)}")
IO.puts("ok #85 full mode checks the host name on the pinned path")

# ---- #80 placeholder scanner ----
pay = "' OR 1=1 --"
safe = "''' OR 1=1 --'"
for q <- ["SELECT * FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?",
          "SELECT /* it's */ * FROM t WHERE a = '?' AND b = ?",
          "SELECT * FROM t WHERE \"o'brien\" = 1 AND c = '?' AND d = ?"] do
  got = SmartWire.interpolate(q, [pay])
  check.(got == String.slice(q, 0..-2//1) <> safe, "#80 #{inspect(q)} -> #{inspect(got)}")
end
check.(SmartWire.interpolate("SELECT 1 -- what?\nWHERE a = ?", [7]) == "SELECT 1 -- what?\nWHERE a =  7", "#80 -- ?")
q = "SELECT 'it''s ?', \"a\"\"?\", 'é' FROM t WHERE a = ?"
check.(SmartWire.interpolate(q, [7]) == String.slice(q, 0..-2//1) <> " 7", "#80 escapes")
check.(SmartWire.interpolate("SELECT a - ? FROM t WHERE b = ?", [1, "x"]) == "SELECT a -  1 FROM t WHERE b = 'x'", "#80 ordinary")
check.(SmartWire.interpolate("SELECT 1", []) == "SELECT 1", "#80 none")
# NPS nests block comments (live, NPS 7.2 and 11.2): the comment ends at the
# "*/" that closes the outermost "/*", so the first "?" is inside it.
check.(SmartWire.interpolate("SELECT /* /* */ ? */ WHERE a = ?", [1]) == "SELECT /* /* */ ? */ WHERE a =  1", "#80 nested comment")
for bad <- ["SELECT 'abc WHERE a = ?", "SELECT \"abc WHERE a = ?", "SELECT /* abc WHERE a = ?",
            "SELECT /* /* */ ? WHERE a = ?"] do
  r = try do
    SmartWire.interpolate(bad, [1]); :rendered
  rescue
    SmartWire.Error -> :raised
  end
  check.(r == :raised, "#80 #{inspect(bad)} must raise")
end
IO.puts("ok #80 placeholder scanner")
File.rm_rf!(dir)
IO.puts("[OK] pinned_hostname_85_test")
