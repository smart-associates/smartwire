# Regression test (#534): an unknown connect option key was ignored, so a
# misspelled security option ("ssl_verfy", "securitylevl") connected with no
# TLS and no certificate check. Now connect/1 returns {:error, message} that
# names each unknown key, with a "did you mean" hint, before any dial.
# Port 1 on loopback is closed: a driver that does not refuse the key would
# return a connection error that does not name the key.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

base = [host: "127.0.0.1", port: 1, database: "X", user: "U", password: "P"]

check = fn what, ok ->
  if ok, do: IO.puts("ok #{what}"), else: (IO.puts("FAILED: #{what}"); System.halt(1))
end

{:error, m1} = SmartWire.connect(base ++ [security_level: 2, ssl_verfy: "full"])
check.("typo_names_key", String.contains?(m1, ":ssl_verfy"))
check.("typo_has_hint", String.contains?(m1, "did you mean :ssl_verify"))
check.("nothing_sent", String.contains?(m1, "nothing was sent"))

{:error, m2} = SmartWire.connect(base ++ [securitylevl: 3, sslverfy: "full", bogus: 1])
check.("all_unknown_keys_named",
  Enum.all?([":securitylevl", ":sslverfy", ":bogus"], &String.contains?(m2, &1)))
check.("hint_security_level", String.contains?(m2, "did you mean :security_level"))
check.("no_hint_for_far_key", not String.contains?(m2, ":bogus (did you mean"))

# Known keys still pass the check (the connect then fails at the closed port).
{:error, m3} = SmartWire.connect(base ++ [ssl_verify: "full", ssl_root_cert: "x", timeout: 100,
  tcp_keepalive: false, local_data_dir: "/tmp", require_forward_secrecy: false])
check.("known_keys_accepted", not String.contains?(inspect(m3), "unknown connect option"))

IO.puts("[OK] unknown_option_534_test")
