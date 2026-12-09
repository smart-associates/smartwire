# Regression test (#486): dbos decode of NCHAR padding, BC dates and
# timestamps, REAL (float4) and INTERVAL text. The expected text is the
# text that NPS 11.2 gives for the same values (live, 2026-12-08).
require_relative '../lib/smartwire'
require 'date'
C = SmartWire::Client
fails = 0
check = ->(got, want, msg) { got == want ? puts("  ok   #{msg}") : (fails += 1; warn "FAILED #{msg}: got #{got.inspect}, want #{want.inspect}") }

# One-field descriptor. Fixed fields start at offset 4 (no null bitmap);
# a varying field is the first one after fixed_fields_size.
def decode(type, size, bytes, fixed: true)
  d = SmartWire::DbosDesc.allocate
  { nulls_allowed: 0, fixed_fields_size: 4, num_fields: 1, type: [type], size: [size],
    offset: [fixed ? 4 : 0], phys: [0], fixed: [fixed] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
  rec = "\0\0\0\0".b + (fixed ? bytes : [bytes.bytesize + 2].pack('v') + bytes)
  d.decode_tuple([rec.bytesize].pack('l>') + rec, 1)[0]
end

# 1. NCHAR(n) pads to n characters (the dbos size is the character count).
check.(decode(C::SW_NCHAR, 5, 'ab'.b, fixed: false), 'ab   ', 'nchar(5) ab')
check.(decode(C::SW_NCHAR, 20, 'ab'.b, fixed: false), 'ab' + ' ' * 18, 'nchar(20) ab')
check.(decode(C::SW_NCHAR, 5, '€x'.b, fixed: false), '€x   ', 'nchar(5) multibyte')

# 2. BC dates and timestamps. Days since 2000-01-01.
day = ->(y, m, d) { (Date.new(y, m, d, Date::GREGORIAN) - Date.new(2000, 1, 1)).to_i }
check.(decode(C::SW_DATE, 4, [day.(-43, 3, 15)].pack('l<')), '0044-03-15 BC', 'date 0044-03-15 BC')
check.(decode(C::SW_DATE, 4, [day.(0, 1, 1)].pack('l<')), '0001-01-01 BC', 'date 0001-01-01 BC')
check.(decode(C::SW_DATE, 4, [day.(1, 1, 1)].pack('l<')), '0001-01-01', 'date 0001-01-01 AD')
us = (day.(-43, 3, 15) * 86_400 + 12 * 3600) * 1_000_000
check.(decode(C::SW_TIMESTAMP, 8, [us].pack('q<')), '0044-03-15 12:00:00 BC', 'timestamp BC')
check.(decode(C::SW_TIMESTAMP, 8, [us + 500_000].pack('q<')), '0044-03-15 12:00:00.5 BC', 'timestamp BC fraction')

# 3. REAL keeps single precision: the shortest text that reads back the same float4.
{ 0.1 => '0.1', -1.5e-10 => '-1.5e-10', 3.4e38 => '3.4e+38', 16_777_217.0 => '16777216', 1.0 => '1', -2.5 => '-2.5' }.each do |v, want|
  check.(decode(C::SW_FLOAT, 4, [v].pack('e')), want, "real #{v}")
end
check.(decode(C::SW_DOUBLE, 8, [0.1].pack('E')), '0.1', 'double 0.1 unchanged')

# 4. INTERVAL in the server's text: int64 microseconds + int32 months.
iv = ->(u, m) { decode(C::SW_INTERVAL, 12, [u, m].pack('q<l<')) }
h = 3_600_000_000
d = 24 * h
{
  [-h, 0] => '-01:00:00',
  [-45 * h, 0] => '-1 day -21:00:00',
  [-(2 * d + 3 * h), 0] => '-2 days -03:00:00',
  [23 * h, 0] => '23:00:00',
  [0, -12] => '-1 year',
  [0, 1] => '1 mon',
  [0, 0] => '00:00:00',
  [d, -1] => '-1 mon +1 day',
  [d, 13] => '1 year 1 mon 1 day',
  [-(d + 1_000_000), -13] => '-1 year -1 mon -1 day -00:00:01',
  [d + h, 0] => '1 day 01:00:00',
  [1, 0] => '00:00:00.000001',
  [-500_000, 0] => '-00:00:00.5',
  [h, -1] => '-1 mon +01:00:00',
  [3 * d + 4 * h + 5 * 60_000_000 + 6_500_000, 14] => '1 year 2 mons 3 days 04:05:06.5'
}.each { |(u, m), want| check.(iv.(u, m), want, "interval #{u}us #{m}mons") }

exit 1 if fails > 0
puts 'OK: #486 NCHAR, BC, REAL and INTERVAL decode'
