# Regression test (#677): a Float parameter renders as
# CAST('<shortest text>' AS DOUBLE PRECISION), as JDBC does (#268/#358).
# NPS reads a bare number as NUMERIC first; a 17-digit float with a large
# or small exponent failed with "make_const: numeric value out of range".
require_relative '../lib/smartwire'
client = SmartWire::Client.allocate
fail_count = 0
[Float::MAX, Float::MIN, 1.2345678901234567e+38, -2.5, 0.1, 0.0].each do |v|
  got = client.send(:literal, v)
  want = " CAST('#{v}' AS DOUBLE PRECISION)"
  (fail_count += 1; warn "FAILED literal(#{v}) = #{got.inspect}, want #{want.inspect}") unless got == want
  text = got[/'([^']+)'/, 1]
  (fail_count += 1; warn "FAILED #{text} does not round-trip to #{v}") unless text.to_f == v
end
# the leading space still keeps '100-?' with -2.5 from forming a '--' comment
sql = '100-' + client.send(:literal, -2.5)
(fail_count += 1; warn "FAILED '#{sql}' contains --") if sql.include?('--')
# integers stay bare
(fail_count += 1; warn 'FAILED integer is not bare') unless client.send(:literal, 7) == ' 7'
exit 1 if fail_count > 0
puts 'OK: every Float binds as CAST(... AS DOUBLE PRECISION) with a round-trip text'
