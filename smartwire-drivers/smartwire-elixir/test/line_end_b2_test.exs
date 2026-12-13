# Test of batch B2, item 1 (security): NPS ends a '--' comment at the first
# "\r" OR "\n" (live on NPS 7.2 and 11.2: 'SELECT 1 AS a --x\r, 2 AS b' gives
# two columns). Every statement scanner of the driver must read the text the
# same way, or text that the server runs as code is read as a comment:
#   - the ';' check of a DDL fragment (SmartWire.Catalog.code_chars/2);
#   - the placeholder scan (SmartWire.interpolate/2);
#   - the first-keyword scan (SmartWire.first_keyword_is?/2);
#   - the statement lexer (statement_keywords/1, changes_session?/1, the
#     SET DATESTYLE guard and the transaction text check of transaction/2).
# The injection case "SELECT 1 --'\r, '\n ?" with one bound value: after the
# CR the server reads an unterminated literal, so the driver must refuse and
# never put the value into the text.
#
# QUOTED SET NAME (review of #1126, live on 7.2 and 11.2): NPS takes
# SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL'; the guard must refuse
# both before the send.
#
# Offline: the transaction check uses the loopback fake appliance.
# Run: elixir test/line_end_b2_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

# GUARD TESTS NEVER HANG: a whole-file limit, so a broken guard fails the
# test instead of a hung CI job.
spawn(fn -> Process.sleep(120_000); IO.puts("FAIL line-end: the test did not end within 120 s"); System.halt(1) end)

defmodule LineEndB2Test do
  import ScriptedNps
  alias SmartWire.Catalog

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok line-end #{name}")
    else
      IO.puts("FAIL line-end #{name} #{detail}")
      System.halt(1)
    end
  end

  def raised(fun) do
    try do
      {:no_error, fun.()}
    rescue
      e in SmartWire.Error -> e.message
    end
  end

  def run do
    Logger.configure(level: :error)

    # The DDL fragment check: the ';' after the CR is code.
    check("fragment check: 'x --c\\r; DROP TABLE t' has a ';' in code",
          Catalog.code_chars("x --c\r; DROP TABLE t", []) == {:ok, ~c"x;DROPTABLEt"})

    # The placeholder scan.
    check("placeholder scan: a '?' after '--c\\r' is bound",
          raised(fn -> SmartWire.interpolate("SELECT 1 --c\r, ?", [7]) end) == {:no_error, "SELECT 1 --c\r,  7"})

    # The injection case: the value must never reach the text.
    r = raised(fn -> SmartWire.interpolate("SELECT 1 --'\r, '\n ?", ["x' OR 1=1 --"]) end)
    check("injection: \"SELECT 1 --'\\r, '\\n ?\" is refused as an unterminated literal",
          is_binary(r) and r =~ "unterminated string literal", inspect(r))

    # The first-keyword scan.
    check("first keyword: COMMIT after '--x\\r' is found", SmartWire.first_keyword_is?("--x\rCOMMIT", "COMMIT"))

    # The statement lexer.
    check("statement lexer: '--c\\r; COMMIT' holds a COMMIT statement",
          SmartWire.statement_keywords("SELECT 1 --c\r; COMMIT") == ["SELECT", "COMMIT"])
    check("session check: a SET after '--c\\r' changes the session",
          SmartWire.changes_session?("SELECT 1 --c\r; SET x = 1"))
    check("DATESTYLE guard: SET DATESTYLE after '--c\\r' is found",
          SmartWire.sets_datestyle?("SELECT 1 --c\r; SET DATESTYLE TO 'SQL'"))

    # QUOTED SET NAME.
    check("DATESTYLE guard: SET \"DATESTYLE\" TO 'SQL' is found", SmartWire.sets_datestyle?(~s(SET "DATESTYLE" TO 'SQL')))
    check("DATESTYLE guard: SET \"datestyle\" TO 'SQL' is found", SmartWire.sets_datestyle?(~s(SET "datestyle" TO 'SQL')))
    check("DATESTYLE guard: SET SESSION \"DateStyle\" is found", SmartWire.sets_datestyle?(~s(SET SESSION "DateStyle" TO 'SQL')))
    check("DATESTYLE guard: SET \"DATESTYLE\" after '--c\\r' is found", SmartWire.sets_datestyle?(~s(--c\rSET "DATESTYLE" TO 'SQL')))
    check("DATESTYLE guard: an unsplittable text with SET \"datestyle\" is found",
          SmartWire.sets_datestyle?(~s(SET "datestyle" TO 'SQL'; SELECT E'x')))
    check("DATESTYLE guard: a quoted name that only holds the word is not it",
          not SmartWire.sets_datestyle?(~s(SET "DATESTYLE2" TO 'SQL')))
    check("DATESTYLE guard: \"\" inside the name is one quote", not SmartWire.sets_datestyle?(~s(SET "DATE""STYLE" TO 'SQL')))
    check("DATESTYLE guard: SELECT \"DATESTYLE\" is not a SET", not SmartWire.sets_datestyle?(~s(SELECT "DATESTYLE" FROM t)))

    # DATESTYLE GUARD WITH COMMENTS (node #1114 and dotnet #1122 reviews):
    # a comment is a blank between the words.
    check("DATESTYLE guard: SET/**/DATESTYLE is found", SmartWire.sets_datestyle?("SET/**/DATESTYLE TO 'SQL'"))
    check("DATESTYLE guard: SET --x<LF>\"DATESTYLE\" is found", SmartWire.sets_datestyle?(~s(SET --x\n"DATESTYLE" TO 'SQL')))
    check("DATESTYLE guard: SET --x<CR>\"datestyle\" is found", SmartWire.sets_datestyle?(~s(SET --x\r"datestyle" TO 'SQL')))
    check("DATESTYLE guard: SET /* a /* b */ */ SESSION/**/\"DateStyle\" is found",
          SmartWire.sets_datestyle?(~s(SET /* a /* b */ */ SESSION/**/"DateStyle" TO 'SQL')))

    # The FALLBACK (review of #1119): when the lexer cannot read the text
    # (here BEGIN_PROC and E'x' make it give up), the regex check runs on the
    # raw text and on the text with blanked comments. The first check proves
    # that each case really takes the fallback.
    for t <- ["SET/**/DATESTYLE TO 'SQL'; SELECT 1 AS BEGIN_PROC", "SET/**/DATESTYLE TO 'SQL'; SELECT E'x'",
              ~s(SET --c\r"datestyle" TO 'SQL'; SELECT E'x'), ~s(SELECT '--'; SET/**/DATESTYLE TO 'SQL'; SELECT E'x')] do
      check("DATESTYLE fallback: #{inspect(t)} takes the fallback", SmartWire.statement_keywords(t) == :unknown)
      check("DATESTYLE fallback: #{inspect(t)} is found", SmartWire.sets_datestyle?(t))
    end

    check("DATESTYLE fallback: a SET of another name is not refused", not SmartWire.sets_datestyle?("SET/**/TIMEZONE TO 'UTC'; SELECT E'x'"))
    check("blank_comments: '--' ends at CR, /* */ nests, a literal is kept",
          SmartWire.blank_comments("a--x\rb/*1/*2*/3*/c'--'d", []) == "a \rb c'--'d")

    {port, st} =
      start(fn sql ->
        case String.upcase(sql) do
          "BEGIN" -> {:send, ctag("BEGIN")}
          "COMMIT" -> {:send, ctag("COMMIT")}
          "ROLLBACK" -> {:send, ctag("ROLLBACK")}
          _ -> {:send, select1("1")}
        end
      end)

    {:ok, c} = connect(port)
    clear(st)

    for text <- [~s(SET "DATESTYLE" TO 'SQL'), ~s(SET "datestyle" TO 'SQL')] do
      {:error, m} = SmartWire.query(c, text)
      check("query/2 refuses #{inspect(text)} and sends nothing", m =~ "SET DATESTYLE is refused" and seen(st) == [], inspect({m, seen(st)}))
    end

    # The transaction text check inside transaction/2.
    r =
      SmartWire.transaction(c, fn c ->
        clear(st)
        a = SmartWire.query(c, "SELECT 1 --x\r; COMMIT")
        {a, seen(st)}
      end)

    {:ok, {a, sent}} = r
    check("transaction text check: '--x\\r; COMMIT' is refused and nothing is sent",
          match?({:error, _}, a) and sent == [], inspect({a, sent}))

    SmartWire.close(c)
    IO.puts("pass line-end")
  end
end

LineEndB2Test.run()
