# Test for #635: for one query or execute of a text with several statements,
# the row count is the TOTAL of its INSERT, UPDATE and DELETE statements (owner
# rule, as the Go driver). A text with none of them keeps the last count (-1: a
# SELECT or DDL statement has no count). Before, update_count was the count of
# the LAST statement that had one, so "insert 3; update 2" gave 2.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs) with the
# frames of the live NPS 7.2 and 11.2 (a tag per statement, one 'Z').
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule RowcountTotal635Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #635 #{name}")
    else
      IO.puts("FAIL #635 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  def run do
    Logger.configure(level: :error)

    script = fn
      "ins; upd; sel" -> {:send, ctag("INSERT 0 3") <> ctag("UPDATE 2") <> select1("1")}
      "del; ins" -> {:send, ctag("DELETE 4") <> ctag("INSERT 0 1")}
      "ddl; sel" -> {:send, ctag("CREATE TABLE") <> select1("5")}
      "upd" -> {:send, ctag("UPDATE 2")}
      "ins; err" -> {:send, ctag("INSERT 0 1") <> err("Divide by 0")}
      _ -> {:send, ctag("SELECT")}
    end

    {port, _st} = start(script)
    {:ok, c} = connect(port)

    {:ok, r} = SmartWire.query(c, "ins; upd; sel")
    check("query: insert 3 + update 2 + select = 5", r.update_count == 5, inspect(r.update_count))
    check("execute: insert 3 + update 2 + select = 5", SmartWire.execute(c, "ins; upd; sel") == {:ok, 5})
    check("execute: delete 4 + insert 1 = 5", SmartWire.execute(c, "del; ins") == {:ok, 5})
    {:ok, multi} = SmartWire.query_multi(c, "ins; upd; sel")
    check("query_multi keeps the count of each statement", Enum.map(multi, & &1.update_count) == [3, 2, -1])
    {:ok, r2} = SmartWire.query(c, "ddl; sel")
    check("no DML: the last statement count stays (-1)", r2.update_count == -1)
    check("execute with no DML gives 0", SmartWire.execute(c, "ddl; sel") == {:ok, 0})
    check("one UPDATE keeps its count", SmartWire.execute(c, "upd") == {:ok, 2})
    check("an error in statement 2 is an error", match?({:error, "Divide by 0" <> _}, SmartWire.execute(c, "ins; err")) or match?({:error, _}, SmartWire.execute(c, "ins; err")))
  end
end

RowcountTotal635Test.run()
