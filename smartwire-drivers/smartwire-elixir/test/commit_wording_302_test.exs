# Test for #302: the error text of a COMMIT whose tag arrived before the
# cancel or the link loss. The error class and the SQLSTATE do not change.
#
# - after_cancel: a COMMIT tag that arrives after the read timeout says that
#   the COMMIT committed. It must not say "outcome is unknown".
# - after_cancel: a COMMIT tag followed by a later statement that was cancelled
#   says that an earlier COMMIT committed, and keeps "outcome is unknown" for
#   the later statement.
# - commit_outcome: a link lost after a COMMIT tag of the text, with a second
#   COMMIT still unanswered, keeps 08007 and says that an earlier COMMIT of
#   this text committed.
# - commit_outcome: a link lost before any COMMIT tag keeps 08007 without the
#   "earlier COMMIT" wording.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule CommitWording302Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #302 #{name}")
    else
      IO.puts("FAIL #302 #{name} #{detail}")
      System.halt(1)
    end
  end

  def run do
    Logger.configure(level: :error)

    {port, st} = start(fn _ -> {:send, ctag("SELECT")} end)

    # (1) after_cancel: the COMMIT tag arrives after the read timeout. The
    # cancel finds nothing to stop, so the server sends no error.
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      "COMMIT" -> {:delay, 1_500, ctag("COMMIT")}
    end)

    {:ok, c} = connect(port, timeout: 300)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    r = SmartWire.query(c, "COMMIT")
    m = elem(r, 1)

    check("late COMMIT tag: still a timeout error", match?({:error, "timeout" <> _}, r), inspect(r))
    check("late COMMIT tag: says the COMMIT committed", m =~ "that COMMIT committed", m)
    check("late COMMIT tag: no 'outcome is unknown'", not (m =~ "outcome is unknown"), m)
    SmartWire.close(c)

    # (1b) a COMMIT tag, then a later statement that the cancel hit and that
    # sent no tag. The later statement stays unknown, and the earlier COMMIT
    # is named.
    script(st, fn
      "BEGIN; COMMIT; SELECT 1" ->
        {:delay, 1_500, ctag("BEGIN") <> ctag("COMMIT") <> ctag("SELECT")}
    end)

    {:ok, c} = connect(port, timeout: 300)
    r = SmartWire.query_multi(c, "BEGIN; COMMIT; SELECT 1")
    m = elem(r, 1)

    check("COMMIT then a cancelled statement: still a timeout error",
      match?({:error, "timeout" <> _}, r), inspect(r))
    check("COMMIT then a cancelled statement: names the earlier COMMIT",
      m =~ "an earlier COMMIT of this text committed", m)
    check("COMMIT then a cancelled statement: keeps 'outcome is unknown'",
      m =~ "outcome is unknown", m)
    SmartWire.close(c)

    # (2) commit_outcome: BEGIN; COMMIT; BEGIN; COMMIT with the link lost after
    # the first COMMIT tag. The second COMMIT has no answer.
    script(st, fn
      "BEGIN; COMMIT; BEGIN; COMMIT" ->
        {:send_close, ctag("BEGIN") <> ctag("COMMIT")}
    end)

    {:ok, c} = connect(port)
    r = SmartWire.query_multi(c, "BEGIN; COMMIT; BEGIN; COMMIT")
    m = elem(r, 1)

    check("lost link after an earlier COMMIT tag: 08007", match?({:error, _}, r) and m =~ "08007", inspect(r))
    check("lost link after an earlier COMMIT tag: names the earlier COMMIT",
      m =~ "an earlier COMMIT of this text committed", m)
    check("lost link after an earlier COMMIT tag: still says outcome unknown",
      m =~ "commit outcome unknown", m)
    SmartWire.close(c)

    # (2b) the link lost before any COMMIT tag: no "earlier COMMIT" wording.
    script(st, fn
      "BEGIN; COMMIT; BEGIN; COMMIT" -> {:send_close, ctag("BEGIN")}
    end)

    {:ok, c} = connect(port)
    r = SmartWire.query_multi(c, "BEGIN; COMMIT; BEGIN; COMMIT")
    m = elem(r, 1)

    check("lost link before any COMMIT tag: 08007", match?({:error, _}, r) and m =~ "08007", inspect(r))
    check("lost link before any COMMIT tag: no 'earlier COMMIT' wording",
      not (m =~ "earlier COMMIT"), m)

    IO.puts("all #302 checks passed")
  end
end

CommitWording302Test.run()
