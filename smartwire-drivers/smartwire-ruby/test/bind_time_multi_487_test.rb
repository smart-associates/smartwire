# Regression test (#487): a Time or DateTime parameter keeps its
# microseconds and renders in a form NPS accepts; a query text that gives
# more than one row set raises and keeps every result (no silent drop).
require_relative '../lib/smartwire'
require 'date'
client = SmartWire::Client.allocate
fails = 0
check = ->(cond, msg) { cond ? puts("  ok   #{msg}") : (fails += 1; warn "FAILED #{msg}") }

{
  Time.utc(2020, 1, 2, 3, 4, 5, 123456) => "'2020-01-02 03:04:05.123456'",
  Time.new(2020, 1, 2, 3, 4, 5.5r, '+02:00') => "'2020-01-02 03:04:05.500000'",
  Time.utc(2020, 1, 2, 3, 4, 5) => "'2020-01-02 03:04:05.000000'",
  DateTime.new(2020, 1, 2, 3, 4, 5.25r) => "'2020-01-02 03:04:05.250000'",
  Date.new(2020, 1, 2) => "'2020-01-02'"
}.each do |v, want|
  got = client.send(:literal, v)
  check.(got == want, "literal(#{v.inspect}) = #{got.inspect}, want #{want}")
end

# A fake run: execute gives two row sets; query must raise, not drop one.
r1 = SmartWire::Result.new; r1.mark_row_set!
r2 = SmartWire::Result.new; r2.mark_row_set!
client.define_singleton_method(:execute) { |_sql| [r1, r2] }
begin
  client.query('SELECT 1; SELECT 2')
  check.(false, 'query with two row sets raises')
rescue SmartWire::Error => e
  check.(e.results == [r1, r2], 'query with two row sets raises and Error#results keeps both')
end
# One row set among DDL/DML results stays a normal result.
d = SmartWire::Result.new
client.define_singleton_method(:execute) { |_sql| [d, r1] }
check.(client.query('CREATE ...; SELECT 1').equal?(r1), 'query with one row set returns it')

exit 1 if fails > 0
puts 'OK: #487 Time binds and multi-statement results'
