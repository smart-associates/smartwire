#!/usr/bin/env ruby
# Regression test for issue #4: a parameter value containing an embedded NUL
# byte must be REJECTED by Client#literal, not silently rendered into the
# SQL text. The simple-query wire frame is a single NUL-terminated string
# (see send_msg's "P" frame), so an embedded NUL in a value would truncate
# the rendered query on the wire -- dropping the closing quote and anything
# after it, including a trailing security predicate an application relies
# on for authorization. That's a NUL-truncation injection vector.
#
# Follows this project's plain-script E2E convention (no test framework
# dependency). #literal is private, reached via `.send` like the other
# tests in this directory reach private connection internals.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

failures = 0

def check(cond, msg)
  return if cond
  warn "FAILED: #{msg}"
  yield
end

client = SmartWire::Client.allocate # no socket needed; #literal touches no I/O

begin
  client.send(:literal, "evil\0 OR 1=1")
  warn 'FAILED: literal() must raise on an embedded NUL byte'
  failures += 1
rescue SmartWire::Error => e
  check(e.message.include?('NUL'), "error message should mention NUL, got: #{e.message}") { failures += 1 }
end

# Sanity: ordinary strings still escape correctly (unaffected by the fix).
result = client.send(:literal, "o'brien; DROP TABLE x--")
check(result == "'o''brien; DROP TABLE x--'", "expected escaped literal, got: #{result}") { failures += 1 }
check(client.send(:literal, nil) == 'NULL', 'nil must render as NULL') { failures += 1 }

if failures.zero?
  puts 'OK: literal() rejects embedded NUL bytes, ordinary escaping unaffected'
else
  warn "#{failures} failure(s)"
  exit 1
end
