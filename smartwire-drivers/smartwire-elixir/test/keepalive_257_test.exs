# Test for #257: TCP keepalive is on by default (idle 60 s, interval 15 s,
# count 4), the options are tcp_keepalive, tcp_keepalive_idle,
# tcp_keepalive_interval and tcp_keepalive_count (as Python PR #306), a bad
# value is refused before any network I/O, and the socket of a connection
# reads back the values. Linux checks read the real socket; macOS and Windows
# are checked by the option list only.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Keepalive257Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #257 #{name}")
    else
      IO.puts("FAIL #257 #{name} #{detail}")
      System.halt(1)
    end
  end

  def readback(sock, opt) do
    {:ok, [{:raw, 6, ^opt, <<v::native-32>>}]} = :inet.getopts(sock, [{:raw, 6, opt, 4}])
    v
  end

  def run do
    Logger.configure(level: :error)
    {port, _st} = start(fn _ -> {:send, select1("1")} end)

    if match?({:unix, :linux}, :os.type()) do
      {:ok, c} = connect(port)
      {:ok, [keepalive: ka]} = :inet.getopts(c.sock, [:keepalive])
      check("default: SO_KEEPALIVE on", ka == true)
      check("default idle 60", readback(c.sock, 4) == 60)
      check("default interval 15", readback(c.sock, 5) == 15)
      check("default count 4", readback(c.sock, 6) == 4)

      {:ok, c2} = connect(port, tcp_keepalive_idle: 30, tcp_keepalive_interval: 7, tcp_keepalive_count: 3)
      check("custom values read back",
        {readback(c2.sock, 4), readback(c2.sock, 5), readback(c2.sock, 6)} == {30, 7, 3})
      check("the connection still works", match?({:ok, _}, SmartWire.query(c2, "SELECT 1")))

      {:ok, c3} = connect(port, tcp_keepalive: false)
      {:ok, [keepalive: ka3]} = :inet.getopts(c3.sock, [:keepalive])
      check("tcp_keepalive: false leaves the OS default", ka3 == false)
    end

    # other systems: option lists
    {:ok, mac} = SmartWire.keepalive_options([], {:unix, :darwin})
    check("macOS list", {:raw, 6, 0x10, <<60::native-32>>} in mac and {:raw, 6, 0x102, <<4::native-32>>} in mac)
    {:ok, win} = SmartWire.keepalive_options([], {:win32, :nt})
    check("Windows: only SO_KEEPALIVE", win == [keepalive: true])

    # bad values: refused before I/O. Port 1 has no listener: a connect error
    # would show as a different message.
    for {opt, bad} <- [
          tcp_keepalive_idle: 0, tcp_keepalive_idle: -1, tcp_keepalive_idle: 32768,
          tcp_keepalive_idle: "60", tcp_keepalive_idle: 1.5, tcp_keepalive_idle: true,
          tcp_keepalive_interval: 0, tcp_keepalive_count: 128, tcp_keepalive_count: nil,
          tcp_keepalive: "maybe", tcp_keepalive: 1
        ] do
      r = SmartWire.connect([host: "127.0.0.1", port: 1, database: "d", user: "u", password: "p"] ++ [{opt, bad}])
      check("#{opt}=#{inspect(bad)} refused before I/O",
        match?({:error, m} when is_binary(m), r) and elem(r, 1) =~ "nothing was sent", inspect(r))
    end

    IO.puts("[OK] keepalive_257_test")
  end
end

Keepalive257Test.run()
