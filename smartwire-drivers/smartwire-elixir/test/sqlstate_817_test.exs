# Test for #817: a server error must carry a SQLSTATE in a separate field.
# NPS sends no SQLSTATE, so the driver maps the server text with the rows of
# error-rules.json, as the Python driver (core.py _server_error): the first
# active row, in rule_order, whose "match" is in the text (case ignored).
# No match gives nil. The server text stays unchanged.
# Plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

fail = fn m -> IO.puts("FAILED: #{m}"); System.halt(1) end
check = fn c, m -> unless c, do: fail.(m) end

# 1. Drift guard: the embedded table is the same file as the Python one.
py = Path.expand("../../smartwire-python/driver-src/smartwire/error-rules.json", __DIR__)
mine = Path.expand("../lib/smart_wire/error-rules.json", __DIR__)
check.(File.read!(py) == File.read!(mine), "error-rules.json differs from the Python copy: copy it again")
n_rows = length(Regex.scan(~r/"rule_order"/, File.read!(py)))
check.(length(SmartWire.Error.rules()) == n_rows,
  "the driver parsed #{length(SmartWire.Error.rules())} rows, the file has #{n_rows}")
IO.puts("ok #817 error-rules.json is byte-equal to the Python copy (#{n_rows} rows)")

# 2. The mapping itself: first active match in rule_order, case ignored.
check.(SmartWire.Error.map_sqlstate("ERROR:  Divide by 0") == {"22012", 30}, "divide by 0 must map to 22012")
check.(SmartWire.Error.map_sqlstate("ERROR:  no such words here") == {nil, nil}, "no match must give nil")

# 2b. The code goes only on an error that holds the server text.
src = {"22012", 30, "ERROR:  Divide by 0"}
check.(SmartWire.error_struct("ERROR:  Divide by 0; more", src).sqlstate == "22012", "guard: text present -> code")
check.(SmartWire.error_struct("connection is closed", src).sqlstate == nil, "guard: a later driver error must not carry the server code")

# 3. Through the API, on a fake appliance.
script = fn
  "SELECT 1/0" -> {:send, ScriptedNps.err("Divide by 0")}
  "SELECT ZZZ" -> {:send, ScriptedNps.err("something new")}
  sql -> {:send, ScriptedNps.select1(sql)}
end

{port, _st} = ScriptedNps.start(script)
{:ok, c} = ScriptedNps.connect(port)

# query/2 keeps {:error, text}: the text is the server text, unchanged.
check.(SmartWire.query(c, "SELECT 1/0") == {:error, "ERROR:  Divide by 0"}, "query/2 text changed")

r = try do
  SmartWire.query!(c, "SELECT 1/0")
  :no_raise
rescue
  e -> e
end
check.(match?(%{__struct__: SmartWire.Error, message: "ERROR:  Divide by 0", sqlstate: "22012", rule: 30}, r),
  "query!/2 must raise Error with sqlstate 22012 and the server text: #{inspect(r)}")

r = try do
  SmartWire.query!(c, "SELECT ZZZ")
rescue
  e -> e
end
check.(match?(%{__struct__: SmartWire.Error, message: "ERROR:  something new", sqlstate: nil, rule: nil}, r),
  "an unknown text must give sqlstate nil: #{inspect(r)}")

check.(match?({:ok, %{rows: [["X"]]}}, SmartWire.query(c, "X")), "the connection must stay usable")

SmartWire.close(c)
IO.puts("ok #817 server error: sqlstate 22012 (rule 30), unknown text nil, text unchanged")
