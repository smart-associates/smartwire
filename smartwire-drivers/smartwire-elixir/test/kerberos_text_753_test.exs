# Test for #753: a Kerberos-mapped user (the server answers authentication
# code 2) gets a text that says Kerberos, says this driver does not support it
# and names the drivers that do. Other unknown codes keep the old text.
#
# Offline: a loopback fake appliance plays the handshake, then sends the code.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn cond, m -> if not cond, do: fail.(m) end

login = fn code ->
  {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
  {:ok, port} = :inet.port(lsock)

  spawn(fn ->
    {:ok, s} = :gen_tcp.accept(lsock, 10_000)

    answer = fn answer ->
      {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 10_000)
      {:ok, <<op::16, _::binary>>} = :gen_tcp.recv(s, n - 4, 10_000)

      if op == 1000 do
        :gen_tcp.send(s, "R" <> <<code::32>>)
        Process.sleep(500)
      else
        :gen_tcp.send(s, "N")
        answer.(answer)
      end
    end

    answer.(answer)
    :gen_tcp.close(s)
  end)

  r = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "adam", password: "x", timeout: 2_000)
  :gen_tcp.close(lsock)
  r
end

{:error, m} = login.(2)
# (#1072) The driver now has the Kerberos login: the text names the option.
check.(m =~ "Kerberos" and m =~ "authentication code 2" and m =~ "kerberos: true" and
         m =~ "README" and m =~ "user does not exist",
       "code 2: Kerberos text expected, got #{inspect(m)}")
check.(not String.starts_with?(m, "unsupported auth code"), "code 2: the old text must be gone")
IO.puts("ok #753 code 2 names Kerberos, the README and the option kerberos: true")

{:error, m} = login.(99)
check.(m =~ "unsupported auth code 99", "code 99: unchanged text expected, got #{inspect(m)}")
IO.puts("ok #753 an unknown code keeps its text")
