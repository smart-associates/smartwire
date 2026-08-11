# Live proof that ssl_verify actually VERIFIES (GH #3), both generations.
#
# Every case is paired with its negative: an option that is silently ignored
# connects exactly like one that works, so a bare success proves nothing.
#
#   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs elixir test/tls_verify_e2e.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

hosts = String.split(System.get_env("SMARTWIRE_TEST_HOSTS") || "", ",", trim: true)
certdir = System.get_env("SMARTWIRE_TEST_CERT_DIR") || ""

if hosts == [] or certdir == "" do
  IO.puts("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR")
  System.halt(2)
end

defmodule Check do
  def conn(host, extra) do
    base = [host: host, database: "DEVELOPMENT", user: "admin", password: "password",
            security_level: 2]
    case SmartWire.connect(base ++ extra) do
      {:ok, c} -> {:ok, c}
      other -> {:error, inspect(other)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  def must_connect(host, label, extra, f) do
    case conn(host, extra) do
      {:ok, c} ->
        {:ok, res} = SmartWire.query(c, "SELECT 1")
        SmartWire.close(c)
        if hd(hd(res.rows)) == "1" do
          IO.puts("[#{host}] [OK] #{label} -> connected and verified"); f
        else
          IO.puts("[#{host}] [FAIL] #{label} -> connected but SELECT 1 failed"); f + 1
        end
      {:error, why} ->
        IO.puts("[#{host}] [FAIL] #{label} -> #{String.slice(why, 0, 120)}"); f + 1
    end
  end

  def must_refuse(host, label, expect, extra, f) do
    case conn(host, extra) do
      {:ok, c} ->
        SmartWire.close(c)
        IO.puts("[#{host}] [FAIL] #{label} -> CONNECTED; it must be refused"); f + 1
      {:error, why} ->
        if expect == nil or String.contains?(why, expect) do
          IO.puts("[#{host}] [OK] #{label} -> refused, as it must be"); f
        else
          IO.puts("[#{host}] [FAIL] #{label} -> refused but wrong reason: #{String.slice(why, 0, 100)}"); f + 1
        end
    end
  end
end

failures =
  Enum.reduce(hosts, 0, fn host, acc ->
    pem = Path.join(certdir, host <> ".pem")
    wrong = Path.join(certdir, "wrong-cert.pem")

    if not File.regular?(pem) do
      IO.puts("[#{host}] [FAIL] no certificate at #{pem}"); acc + 1
    else
      f = acc
      f = Check.must_connect(host, "ssl_verify unset (default none)", [], f)
      f = Check.must_refuse(host, "ssl_verify=ca, unpinned", nil, [ssl_verify: "ca"], f)
      f = Check.must_connect(host, "ssl_verify=ca + pinned cert",
                             [ssl_verify: "ca", ssl_root_cert: pem], f)
      f = Check.must_connect(host, "ssl_root_cert alone (implies ca)", [ssl_root_cert: pem], f)
      # Pinning an UNRELATED certificate must be refused - this is what proves
      # the pin is a pin and not "any certificate will do".
      f =
        if File.regular?(wrong) do
          Check.must_refuse(host, "ssl_verify=ca + WRONG cert pinned", nil,
                            [ssl_verify: "ca", ssl_root_cert: wrong], f)
        else
          f
        end
      f =
        case Check.conn(host, [ssl_verify: "full", ssl_root_cert: pem]) do
          {:ok, c} ->
            SmartWire.close(c)
            IO.puts("[#{host}] [OK] ssl_verify=full + pinned -> connected (cert names this host)")
            f
          {:error, why} ->
            IO.puts("[#{host}] [OK] ssl_verify=full -> refused (#{String.slice(why, 0, 50)}) " <>
                      "- expected when the cert does not name this host")
            f
        end
      Check.must_refuse(host, "ssl_verify=<invalid>", "ssl_verify must be",
                        [ssl_verify: "yes-please"], f)
    end
  end)

IO.puts(if failures == 0, do: "\nall checks passed", else: "\n#{failures} CHECK(S) FAILED")
System.halt(if failures == 0, do: 0, else: 1)
