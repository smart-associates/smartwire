# Test for #1024 (owner decision 2026-12-11): the FIRST session statement
# after the login is SET CLIENT_VERSION = 'Release 12.0.5.0', the same value
# in every driver. NPS 11.2 refuses JSON, JSONB and JSONPATH to a client that
# does not announce a new enough version. A server that refuses the
# statement fails the connect, and the driver closes the socket: a failed
# session statement is never skipped.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/client_version_1024_test.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule ClientVersion1024Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1024 #{name}")
    else
      IO.puts("FAIL #1024 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  def run do
    Logger.configure(level: :error)
    check("the value is Release 12.0.5.0", SmartWire.client_version() == "Release 12.0.5.0",
          SmartWire.client_version())

    {port, st} = start(fn _ -> {:send, ctag("SELECT")} end)
    {:ok, c} = connect(port)
    {:ok, _} = SmartWire.query(c, "SELECT 1")
    log = log(st)

    check("the first statement after the login is SET CLIENT_VERSION",
          List.first(log) == "set client_version = 'Release 12.0.5.0'", inspect(log))
    check("then the encoding and the date style, then the caller's statement",
          Enum.drop(log, 1) == ["set nz_encoding to 'utf8'", "set DateStyle to 'ISO'", "SELECT 1"], inspect(log))
    check("the statement is sent once", Enum.count(log, &String.contains?(&1, "client_version")) == 1, inspect(log))
    SmartWire.close(c)

    # A server that refuses the statement: the connect fails, nothing more is sent.
    {port2, st2} = start(fn _ -> {:send, ctag("SELECT")} end, fail_set: "set client_version")
    res = connect(port2)
    check("a refused SET CLIENT_VERSION fails the connect",
          match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), "not a valid option name"),
          inspect(res))
    check("no statement after the refused one", log(st2) == ["set client_version = 'Release 12.0.5.0'"], inspect(log(st2)))
  end
end

ClientVersion1024Test.run()
