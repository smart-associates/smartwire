# Regression test for issue #4: a parameter value containing an embedded NUL
# byte must be REJECTED, not silently rendered into the SQL text. The
# simple-query wire frame is a single NUL-terminated string, so an embedded
# NUL in a value would truncate the rendered query on the wire -- dropping
# the closing quote and anything after it, including a trailing security
# predicate an application relies on for authorization.
#
# query_params/3 evaluates interpolate(sql, params) (which calls the private
# literal/1) before touching the connection, so passing `nil` as the conn
# exercises the rejection path with no socket needed. Follows this
# directory's plain-script convention (no ExUnit dependency).
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

case SmartWire.query_params(nil, "SELECT * FROM t WHERE x = ?", ["evil\0 OR 1=1"]) do
  {:error, msg} ->
    if String.contains?(msg, "NUL") do
      IO.puts("ok literal_rejects_embedded_nul: #{msg}")
    else
      IO.puts("FAILED: error message should mention NUL, got: #{msg}")
      System.halt(1)
    end

  other ->
    IO.puts("FAILED: embedded NUL must be rejected, got: #{inspect(other)}")
    System.halt(1)
end

# Sanity: a value without NUL is unaffected -- it proceeds past interpolation
# and fails only because conn is nil (proves the fix doesn't over-reject).
try do
  SmartWire.query_params(nil, "SELECT * FROM t WHERE x = ?", ["ok"])
  IO.puts("FAILED: expected transport_send to raise on nil conn")
  System.halt(1)
rescue
  FunctionClauseError ->
    IO.puts("ok ordinary_value_not_rejected (reached transport_send, past literal/1)")
end

IO.puts("[OK] literal_nul_test")
