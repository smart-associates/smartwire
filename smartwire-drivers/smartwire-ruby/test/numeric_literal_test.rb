# Regression test (#46): a number renders with a leading space, so a
# negative value after a '-' in the caller's template cannot form the '--'
# line comment ("100-?" with -1 gave "100--1" and dropped the rest).
require_relative '../lib/smartwire'
client = SmartWire::Client.allocate
fail_count = 0
{ -1 => ' -1', 5 => ' 5', -2.5 => ' -2.5' }.each do |v, want|
  got = client.send(:literal, v)
  (fail_count += 1; warn "FAILED literal(#{v}) = #{got.inspect}, want #{want.inspect}") unless got == want
end
sql = '100-' + client.send(:literal, -1)
(fail_count += 1; warn "FAILED '#{sql}' contains --") if sql.include?('--')
exit 1 if fail_count > 0
puts 'OK: numeric literals have a leading space, no -- from 100-? with -1'
