# Test for #716: when statement k of a text fails, the error names k, gives the
# rows of statements 1..k-1 and says if they are committed (autocommit) or not
# (transaction). Before, the error was the bare server text.
# "committed" is said only for a session in autocommit before and after the
# text and a plain statement error. Else the plain error stays.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Multi716Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #716 #{name}")
    else
      IO.puts("FAIL #716 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  def emsg({:error, m}) when is_binary(m), do: m
  def emsg(other), do: "NOT AN ERROR: #{inspect(other)}"

  def claims?(m), do: m =~ "are committed" or m =~ "is committed"

  def run do
    Logger.configure(level: :error)
    {port, st} = start(fn _ -> {:send, ctag("SELECT")} end)
    {:ok, c} = connect(port)
    ins = "INSERT INTO t VALUES (1); INSERT INTO t VALUES (2), (3); INSERT INTO t VALUES ('x')"
    two = ctag("INSERT 0 1") <> ctag("INSERT 0 2")
    bad = err("value 'x' too large")

    # autocommit
    script(st, fn _ -> {:send, two <> bad} end)

    for {label, r} <- [
          query_multi: SmartWire.query_multi(c, ins),
          query: SmartWire.query(c, ins),
          execute: SmartWire.execute(c, ins)
        ] do
      m = emsg(r)
      check("autocommit #{label}: names statement 3", m =~ "statement 3 failed", m)
      check("autocommit #{label}: gives 3 rows", m =~ "statements 1-2 ran (3 rows)", m)
      check("autocommit #{label}: says committed", m =~ "are committed", m)
      check("autocommit #{label}: keeps the server text", m =~ "too large", m)
    end

    # one statement before the failure: singular
    script(st, fn _ -> {:send, ctag("INSERT 0 1") <> bad} end)
    m = emsg(SmartWire.query_multi(c, "INSERT INTO t VALUES (1); INSERT INTO t VALUES ('x')"))
    check("one earlier statement is singular", m =~ "statement 1 ran (1 row) and is committed", m)

    # failure of statement 1: the plain error
    script(st, fn _ -> {:send, bad} end)
    m = emsg(SmartWire.query_multi(c, ins))
    check("statement 1 failure is plain", not (m =~ "statement 1") and m =~ "too large", m)

    # transaction
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      _ -> {:send, ctag("INSERT 0 1") <> bad}
    end)

    {:ok, _} = SmartWire.query(c, "BEGIN")
    m = emsg(SmartWire.query_multi(c, "INSERT INTO t VALUES (1); INSERT INTO t VALUES ('x')"))
    check("transaction: not committed, aborted", m =~ "not committed, the transaction is aborted", m)
    check("transaction: never claims committed", not claims?(m), m)
    check("transaction status is failed", SmartWire.transaction_status(c) == :failed)

    script(st, fn
      "ROLLBACK" -> {:send, ctag("ROLLBACK")}
      _ -> {:send, ctag("SELECT")}
    end)

    {:ok, _} = SmartWire.query(c, "ROLLBACK")

    # a text with BEGIN: no claim
    script(st, fn _ -> {:send, ctag("BEGIN") <> ctag("INSERT 0 1") <> bad} end)
    m = emsg(SmartWire.query_multi(c, "BEGIN; INSERT INTO t VALUES (1); INSERT INTO t VALUES ('x')"))
    check("text with BEGIN: plain error", not claims?(m) and not (m =~ "statement 3") and m =~ "too large", m)
    script(st, fn _ -> {:send, ctag("ROLLBACK")} end)
    {:ok, _} = SmartWire.query(c, "ROLLBACK")

    # a text with COMMIT: no claim
    script(st, fn _ -> {:send, ctag("INSERT 0 1") <> ctag("COMMIT") <> bad} end)
    m = emsg(SmartWire.query_multi(c, "INSERT INTO t VALUES (1); COMMIT; INSERT INTO t VALUES ('x')"))
    check("text with COMMIT: plain error", not claims?(m) and not (m =~ "statement 3"), m)

    # COMMIT rolled back (40000): no claim
    script(st, fn _ ->
      {:send,
       ctag("INSERT 0 1") <>
         notice("transaction is aborted, COMMIT ignored; now accepting queries") <> ctag("COMMIT")}
    end)

    m = emsg(SmartWire.query_multi(c, "INSERT INTO t VALUES (1); COMMIT"))
    check("commit ignored: 40000 stays, no committed claim", m =~ "40000" and not claims?(m), m)

    # a text that cannot be split: no claim
    script(st, fn _ -> {:send, ctag("INSERT 0 1") <> bad} end)
    m = emsg(SmartWire.query_multi(c, "INSERT INTO t VALUES ('a; INSERT INTO t VALUES ('x')"))
    check("unsplittable text: plain error", not claims?(m), m)

    # connection lost after tag 1: no claim
    script(st, fn _ -> {:send_close, ctag("INSERT 0 1")} end)
    m = emsg(SmartWire.query_multi(c, ins))
    check("connection lost: no committed claim", not claims?(m), m)
  end
end

Multi716Test.run()
IO.puts("ALL #716 TESTS PASSED")
