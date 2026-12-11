# Test for #254: the outcome of a COMMIT sent as SQL text.
#
# - A COMMIT that the server answers with the tag ROLLBACK did not commit:
#   {:error, "... (SQLSTATE 40000)"}, never {:ok, ...}.
# - A link lost before the COMMIT tag: "commit outcome unknown" (SQLSTATE
#   08007), and the driver sends nothing more on that socket.
# - A link lost after the COMMIT tag: the COMMIT committed; never 08007.
# - A call on a connection that the driver closed earlier sent no COMMIT:
#   "connection is closed", never 08007.
# - A cancel that comes after the statement completed: the error says that
#   the outcome is unknown, not only "cancelled".
# - The statement splitter handles nested comments, literals (a backslash is
#   no escape on NPS) and procedure bodies, and says :unknown when in doubt.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Commit254Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #254 #{name}")
    else
      IO.puts("FAIL #254 #{name} #{detail}")
      System.halt(1)
    end
  end

  def run do
    Logger.configure(level: :error)

    # ---- the statement splitter ------------------------------------------
    kw = &SmartWire.statement_keywords/1
    check("splitter: two statements", kw.("INSERT INTO t VALUES (1); COMMIT") == ["INSERT", "COMMIT"])
    check("splitter: a ';' in a literal", kw.("SELECT 'a;b'; commit work") == ["SELECT", "COMMIT"])
    check("splitter: a backslash is no escape", kw.("SELECT 'a\\'; COMMIT") == ["SELECT", "COMMIT"])
    check("splitter: a doubled quote", kw.("SELECT 'it''s; x'; COMMIT") == ["SELECT", "COMMIT"])
    check("splitter: a quoted identifier", kw.("SELECT 1 AS \"a;\"\"b\"; COMMIT") == ["SELECT", "COMMIT"])
    check("splitter: nested comments",
      kw.("/* a /* b; */ COMMIT; */ SELECT 1; -- x; COMMIT\nROLLBACK") == ["SELECT", "ROLLBACK"])
    check("splitter: empty statements", kw.(";; COMMIT ;") == ["COMMIT"])
    check("splitter: unterminated comment", kw.("COMMIT /* a") == :unknown)
    check("splitter: unterminated literal", kw.("SELECT 'a; COMMIT") == :unknown)
    check("splitter: an E'' literal", kw.("SELECT E'a\\'; COMMIT'; COMMIT") == :unknown)

    proc =
      "CREATE OR REPLACE PROCEDURE p() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC " <>
        "BEGIN COMMIT; RAISE NOTICE 'x;END_PROC'; END; END_PROC; COMMIT"

    check("splitter: a procedure body", kw.(proc) == ["CREATE", "COMMIT"], inspect(kw.(proc)))
    check("splitter: BEGIN_PROC elsewhere", kw.("SELECT 1 AS BEGIN_PROC; COMMIT") == :unknown)
    check("splitter: no END_PROC", kw.("CREATE PROCEDURE p() AS BEGIN_PROC x; COMMIT") == :unknown)

    # ---- the fake appliance ------------------------------------------------
    {port, st} = start(fn _ -> {:send, ctag("SELECT")} end)

    # (a) COMMIT answered with ROLLBACK
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      "COMMIT" -> {:send, ctag("ROLLBACK")}
      "INSERT INTO t VALUES (1); COMMIT" -> {:send, ctag("INSERT 0 1") <> ctag("ROLLBACK")}
      _ -> {:send, ctag("INSERT 0 1")}
    end)

    {:ok, c} = connect(port)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    {:ok, _} = SmartWire.query(c, "INSERT INTO t VALUES (1)")
    r = SmartWire.query(c, "COMMIT")
    check("COMMIT answered with ROLLBACK gives 40000", match?({:error, _}, r) and elem(r, 1) =~ "40000", inspect(r))
    check("transaction_status is :idle after the rolled-back COMMIT", SmartWire.transaction_status(c) == :idle)
    check("the connection stays usable", match?({:ok, _}, SmartWire.query(c, "INSERT INTO t VALUES (2)")))

    # the same as the second statement of one text
    {:ok, _} = SmartWire.query(c, "BEGIN")
    r = SmartWire.query(c, "INSERT INTO t VALUES (1); COMMIT")
    check("INSERT; COMMIT answered with ROLLBACK gives 40000", match?({:error, _}, r) and elem(r, 1) =~ "40000", inspect(r))

    # "COMMIT; ROLLBACK" with the tags COMMIT and ROLLBACK is a success
    script(st, fn _ -> {:send, ctag("COMMIT") <> ctag("ROLLBACK")} end)
    r = SmartWire.query_multi(c, "COMMIT; ROLLBACK")
    check("COMMIT; ROLLBACK with matching tags is no error", match?({:ok, [_, _]}, r), inspect(r))

    # a procedure call before the COMMIT may send tags of its own: miss, never invent
    script(st, fn _ -> {:send, ctag("SELECT") <> ctag("ROLLBACK")} end)
    r = SmartWire.query_multi(c, "SELECT p(); COMMIT")
    check("a ROLLBACK tag after a SELECT is not taken as the COMMIT answer", match?({:ok, _}, r), inspect(r))
    SmartWire.close(c)

    # (b) the server closes the socket after it reads COMMIT
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      "COMMIT" -> {:send_close, ""}
      _ -> {:send, ctag("INSERT 0 1")}
    end)

    {:ok, c} = connect(port)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    clear(st)
    r = SmartWire.query(c, "COMMIT")
    check("a lost link during COMMIT gives 08007", match?({:error, _}, r) and elem(r, 1) =~ "08007", inspect(r))
    check("... and says the outcome is unknown", elem(r, 1) =~ "commit outcome unknown", inspect(r))
    check("... and never says rolled back", not (elem(r, 1) =~ "rolled back"), inspect(r))
    check("... and sends no ROLLBACK", "ROLLBACK" not in seen(st), inspect(seen(st)))
    check("a later call: connection is closed", SmartWire.query(c, "SELECT 1") == {:error, "connection is closed"})

    # the COMMIT is the second statement; the link drops after the INSERT tag
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      _ -> {:send_close, ctag("INSERT 0 1")}
    end)

    {:ok, c} = connect(port)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    r = SmartWire.query(c, "INSERT INTO t VALUES (1); COMMIT")
    check("a lost link before the second statement's COMMIT tag gives 08007", elem(r, 1) =~ "08007", inspect(r))

    # (c) the COMMIT tag arrives, then the link drops before 'Z'
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      _ -> {:send_close, ctag("COMMIT")}
    end)

    {:ok, c} = connect(port)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    r = SmartWire.query(c, "COMMIT")
    check("a COMMIT tag before the loss is no 08007", match?({:error, _}, r) and not (elem(r, 1) =~ "08007"), inspect(r))
    check("... and says committed", elem(r, 1) =~ "committed" and not (elem(r, 1) =~ "not committed"), inspect(r))

    # (d) a call on a connection that the driver closed earlier
    script(st, fn _ -> {:send, ctag("COMMIT")} end)
    {:ok, c} = connect(port)
    :ok = SmartWire.close(c)
    r = SmartWire.query(c, "COMMIT")
    check("COMMIT on a closed connection: connection is closed, no 08007", r == {:error, "connection is closed"}, inspect(r))

    # (e) a known failed transaction whose ROLLBACK cannot be sent: still 40000
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      "ROLLBACK" -> {:send_close, ""}
      _ -> {:send, err("division by zero")}
    end)

    {:ok, c} = connect(port)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    {:error, _} = SmartWire.query(c, "SELECT 1/0")
    r = SmartWire.query(c, "COMMIT")
    check("COMMIT of a failed transaction with a lost ROLLBACK still says 40000", elem(r, 1) =~ "40000", inspect(r))

    # (f) the cancel comes after the statement completed
    script(st, fn
      "BEGIN" -> {:send, ctag("BEGIN")}
      _ -> {:delay, 700, ctag("INSERT 0 1")}
    end)

    {:ok, c} = connect(port, timeout: 300)
    {:ok, _} = SmartWire.query(c, "BEGIN")
    r = SmartWire.query(c, "INSERT INTO t VALUES (1)")
    check("a late cancel: the error says the outcome is unknown", match?({:error, _}, r) and elem(r, 1) =~ "outcome is unknown", inspect(r))
    check("... and the transaction stays active", SmartWire.transaction_status(c) == :active)
    SmartWire.close(c)

    IO.puts("ALL #254 TESTS PASSED")
  end
end

Commit254Test.run()
