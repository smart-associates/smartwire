# Test for #282: NPS answers the COMMIT of a transaction that the server
# aborted with the tag COMMIT and the notice "transaction is aborted, COMMIT
# ignored; now accepting queries". It never sends the tag ROLLBACK there. The
# server rolled back, so the driver must return SQLSTATE 40000.
#
# The notice counts only for its own COMMIT statement: a notice of another
# statement with the same words must never give a 40000.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Commit282Test do
  import ScriptedNps

  @ci "transaction is aborted, COMMIT ignored; now accepting queries"

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #282 #{name}")
    else
      IO.puts("FAIL #282 #{name} #{detail}")
      (if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1))
    end
  end

  def is40000(r), do: match?({:error, m} when is_binary(m), r) and inspect(r) =~ "40000"

  def run do
    Logger.configure(level: :error)
    {port, st} = start(fn _ -> {:send, ctag("SELECT")} end)
    {:ok, c} = connect(port)

    # each case: the SQL text, the answer, and the expected 40000 (true/false)
    cases = [
      {"the real notice before the tag", "COMMIT", notice(@ci) <> ctag("COMMIT"), true},
      {"the notice in other case", "COMMIT", notice("transaction is aborted, commit IGNORED") <> ctag("COMMIT"), true},
      {"COMMIT WORK", "COMMIT WORK", notice(@ci) <> ctag("COMMIT"), true},
      {"the notice after the tag", "COMMIT", ctag("COMMIT") <> notice(@ci), true},
      {"COMMIT as the second statement", "INSERT INTO t VALUES (1); COMMIT",
       ctag("INSERT 0 1") <> notice(@ci) <> ctag("COMMIT"), true},
      {"COMMIT as the second statement, notice after its tag", "INSERT INTO t VALUES (1); COMMIT",
       ctag("INSERT 0 1") <> ctag("COMMIT") <> notice(@ci), true},
      {"a later statement fails: the 40000 stays", "COMMIT; INSERT INTO t VALUES (1)",
       notice(@ci) <> ctag("COMMIT") <> err("relation does not exist"), true},
      {"the notice belongs to a procedure call before COMMIT", "SELECT p(); COMMIT",
       notice("RAISE: COMMIT ignored") <> select1("1") <> ctag("COMMIT"), false},
      {"the notice belongs to a statement after COMMIT", "COMMIT; SELECT p()",
       ctag("COMMIT") <> notice("RAISE: COMMIT ignored") <> select1("1"), false},
      {"another notice", "COMMIT", notice("COMMIT: no transaction in progress") <> ctag("COMMIT"), false}
    ]

    for {name, sql, answer, want} <- cases do
      script(st, fn _ -> {:send, answer} end)
      r = SmartWire.query_multi(c, sql)
      check(name, is40000(r) == want, inspect(r))
      if want, do: check(name <> ": the error keeps the notice", inspect(r) =~ ~r/commit ignored/i, inspect(r))
      if want, do: check(name <> ": transaction_status is not :active", SmartWire.transaction_status(c) != :active)
      # the next call is clean: the notice does not leak into it
      script(st, fn _ -> {:send, ctag("COMMIT")} end)
      check(name <> ": the next COMMIT succeeds", match?({:ok, _}, SmartWire.query(c, "COMMIT")))
    end

    # the link drops after the notice and the COMMIT tag: 40000, not "committed"
    for {name, answer} <- [{"before", notice(@ci) <> ctag("COMMIT")}, {"after", ctag("COMMIT") <> notice(@ci)}] do
      {:ok, c2} = connect(port)
      script(st, fn _ -> {:send_close, answer} end)
      r = SmartWire.query(c2, "COMMIT")
      check("notice #{name} the tag, then a lost link: 40000", is40000(r), inspect(r))
      check("notice #{name} the tag, then a lost link: no 'COMMIT committed'", not (inspect(r) =~ "COMMIT committed"), inspect(r))
    end

    # a notice after a COMMIT tag that is not the last statement, then a lost
    # link: it may belong to the next statement, so no 40000, and never "committed"
    {:ok, c2} = connect(port)
    script(st, fn _ -> {:send_close, ctag("COMMIT") <> notice(@ci)} end)
    r = SmartWire.query(c2, "COMMIT; SELECT p()")
    check("an unattributable notice and a lost link: no 40000", not is40000(r), inspect(r))
    check("... and the outcome is unknown (08007)", inspect(r) =~ "08007", inspect(r))

    # the drain after a broken frame fails: the 40000 stays
    {:ok, c2} = connect(port)
    bad = "Q" <> <<0xFF, 0xFF, 0xFF, 0xFF, -5::signed-32>>
    script(st, fn _ -> {:send, notice(@ci) <> ctag("COMMIT") <> bad} end)
    r = SmartWire.query(c2, "COMMIT")
    check("a broken frame after the rolled-back COMMIT: the 40000 stays", is40000(r), inspect(r))

    IO.puts("ALL #282 TESTS PASSED")
  end
end

Commit282Test.run()
