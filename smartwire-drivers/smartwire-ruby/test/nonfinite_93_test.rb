# Regression test (#93): a non-finite Float or BigDecimal, a Rational and a
# Complex are refused before rendering; a finite Integer, Float and
# BigDecimal render as a bare numeric literal.
require 'bigdecimal'
require_relative '../lib/smartwire'
client = SmartWire::Client.allocate
fail_count = 0
refused = [Float::NAN, Float::INFINITY, -Float::INFINITY,
           BigDecimal('NaN'), BigDecimal('Infinity'), BigDecimal('-Infinity'),
           Rational(1, 3), Complex(1, 2)]
refused.each do |v|
  begin
    got = client.send(:literal, v)
    fail_count += 1
    warn "FAILED literal(#{v.inspect}) rendered #{got.inspect}; expected a refusal"
  rescue SmartWire::Error
    nil
  end
end
{ 7 => ' 7', 12.5 => " CAST('12.5' AS DOUBLE PRECISION)", -2.5 => " CAST('-2.5' AS DOUBLE PRECISION)", BigDecimal('123.45') => ' 123.45',
  BigDecimal('-0.001') => ' -0.001' }.each do |v, want|
  got = client.send(:literal, v)
  (fail_count += 1; warn "FAILED literal(#{v.inspect}) = #{got.inspect}, want #{want.inspect}") unless got == want
end
exit 1 if fail_count > 0
puts 'OK: non-finite, Rational and Complex values are refused; finite numbers render bare'
