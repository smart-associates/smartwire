# Test for #668: a query with no FROM (the text 'D' row path) gives the same
# BOOLEAN and VARBINARY value as the table path: "true"/"false" and the raw
# bytes. NPS sends t/f and the text X'00FF'. Before the fix the driver gave
# those texts as they came.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/text_row_types_668_test.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule TextRowTypes668Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #668 #{name}")
    else
      IO.puts("FAIL #668 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  # One text-row SELECT: cols = [{name, oid}], vals = the text of each column.
  def sel(cols, vals) do
    t = <<length(cols)::16>> <> Enum.map_join(cols, fn {n, o} -> n <> <<0, o::signed-32, 4::16, -1::signed-32, 0>> end)
    bits = Enum.reduce(0..(length(vals) - 1), 0, fn i, a -> Bitwise.bor(a, Bitwise.bsr(0x80, i)) end)
    d = <<bits>> <> Enum.map_join(vals, fn v -> <<byte_size(v) + 4::signed-32>> <> v end)
    msg("P", "") <> msg("T", t) <> msg("D", d) <> ctag("SELECT")
  end

  def run do
    Logger.configure(level: :error)

    script = fn
      "types" ->
        {:send, sel([{"B", 16}, {"F", 16}, {"VB", 2568}, {"HL", 2569}, {"E", 2568}, {"T", 25}],
                    ["t", "f", "X'00FF'", "X'0102'", "X''", "t"])}
      "bad" -> {:send, sel([{"VB", 2568}], ["00FF"])}
      "odd" -> {:send, sel([{"VB", 2568}], ["X'0'"])}
      _ -> {:send, ctag("SELECT")}
    end

    {port, _st} = start(script)
    {:ok, c} = connect(port)
    {:ok, r} = SmartWire.query(c, "types")
    [row] = r.rows
    check("BOOLEAN t is \"true\"", Enum.at(row, 0) == "true", inspect(row))
    check("BOOLEAN f is \"false\"", Enum.at(row, 1) == "false", inspect(row))
    check("VARBINARY X'00FF' is the bytes 00 ff", Enum.at(row, 2) == <<0, 255>>, inspect(row))
    check("hex literal X'0102' is the bytes 01 02", Enum.at(row, 3) == <<1, 2>>, inspect(row))
    check("VARBINARY X'' is the empty binary", Enum.at(row, 4) == "", inspect(row))
    check("a text column \"t\" is unchanged", Enum.at(row, 5) == "t", inspect(row))

    for k <- ["bad", "odd"] do
      res = try do SmartWire.query(c, k) rescue e -> {:raised, e} end
      check("malformed VARBINARY text (#{k}) is an error",
            String.contains?(inspect(res), "VARBINARY text is not"), inspect(res))
    end
  end
end

TextRowTypes668Test.run()
