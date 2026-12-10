#!/usr/bin/env ruby
# Test for #817: a server error carries its SQLSTATE in Error#sqlstate. NPS
# sends no SQLSTATE, so the first active row (in rule_order) of
# error-rules.json that matches the text gives it. The message stays the
# server text. No match gives nil. The rules file must be the same as the
# one of the sync Python driver (drift check).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'json'
require_relative 'fake_nps_816'

# 1. Drift: lib/smartwire/error-rules.json must match the Python table.
here = File.expand_path('../lib/smartwire/error-rules.json', __dir__)
py = File.expand_path('../../smartwire-python/driver-src/smartwire/error-rules.json', __dir__)
check(JSON.parse(File.read(here)) == JSON.parse(File.read(py)),
      "drift: #{here} differs from #{py}; copy the Python file")
puts 'ok #817 error-rules.json matches the sync Python driver'

fake = FakeNps.new do |sql, c, _f|
  text = { 'BAD1' => 'ERROR:  relation does not exist SWTEST.ADMIN.NOPE',
           'BAD2' => 'ERROR:  Divide by 0',
           'BAD3' => 'ERROR:  something nobody mapped',
           'BAD4' => 'ERROR:  Query was cancelled.',
           'BAD5' => 'ERROR:  my new error text' }[sql]
  c.write(text ? server_error(text) : done(sql) + ready)
end
conn = connect(fake)
def err_of(conn, sql)
  conn.query(sql)
  nil
rescue SmartWire::Error => e
  e
end

e = err_of(conn, 'BAD1')
check(e&.sqlstate == '42P01', "relation does not exist must give 42P01, got #{e&.sqlstate.inspect}")
check(e&.message == 'ERROR:  relation does not exist SWTEST.ADMIN.NOPE', "the text must stay unchanged, got #{e&.message.inspect}")
check(e&.sqlstate_rule == 90, "the rule must be recorded, got #{e&.sqlstate_rule.inspect}")
e = err_of(conn, 'BAD2')
check(e&.sqlstate == '22012', "divide by 0 (any case) must give 22012, got #{e&.sqlstate.inspect}")
e = err_of(conn, 'BAD3')
check(e && e.sqlstate.nil? && e.sqlstate_rule.nil?, "no match must give nil, got #{e&.sqlstate.inspect}")
e = err_of(conn, 'BAD4')
check(e&.sqlstate == '57014', "a cancelled query must give 57014, got #{e&.sqlstate.inspect}")
puts 'ok #817 server errors: 42P01, 22012, nil, 57014; text unchanged'

# 2. The table is data: a new row changes the result with no code change.
e = err_of(conn, 'BAD5')
check(e && e.sqlstate.nil?, 'before the new row: nil')
SmartWire::ERROR_RULES << { 'rule_order' => 999, 'is_active' => true, 'match' => 'my new error', 'sqlstate' => 'XX999' }
e = err_of(conn, 'BAD5')
check(e&.sqlstate == 'XX999', "after the new row: XX999, got #{e&.sqlstate.inspect}")
SmartWire::ERROR_RULES.pop
r = conn.query('SELECT 1')
check(r.nil? || r.respond_to?(:rows), 'the connection stays usable after the errors')
puts 'ok #817 a new rule row changes the SQLSTATE'

# 3. The driver's own transaction errors keep their codes.
check(SmartWire::TransactionAbortedError.new('x').sqlstate == '25P02', 'own codes stay')
conn.close
fake.close
finish!
