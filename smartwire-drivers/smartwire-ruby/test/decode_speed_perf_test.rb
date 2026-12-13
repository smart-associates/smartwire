# Decode speed pass (Ruby driver): value-equality tests for every type of the
# fast row path, a counter test for the socket read-ahead, and a timing
# benchmark that prints the figures and asserts nothing about speed.
# The expected text comes from independent oracles (Date, Integer, sprintf),
# not from the decode code under test.
require_relative '../lib/smartwire'
require 'date'
require 'socket'
require 'timeout'
require_relative 'fake_nps_816'
C = SmartWire::Client
fails = 0
check = ->(got, want, msg) { got == want ? nil : (fails += 1; warn "FAILED #{msg}: got #{got.inspect}, want #{want.inspect}") }

def one_col(type, size, bytes, fixed: true, nulls: false)
  d = SmartWire::DbosDesc.allocate
  { nulls_allowed: nulls ? 1 : 0, fixed_fields_size: 4, num_fields: 1, type: [type], size: [size],
    offset: [fixed ? 4 : 0], phys: [0], fixed: [fixed] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
  d
end

def decode(type, size, bytes, fixed: true, enc: nil, names: nil)
  d = one_col(type, size, bytes, fixed: fixed)
  rec = "\0\0\0\0".b + (fixed ? bytes : [bytes.bytesize + 2].pack('v') + bytes)
  d.decode_tuple([rec.bytesize].pack('l>') + rec, 1, enc, names)[0]
end

# 1. DATE and TIMESTAMP against Date: before 1970, before 1582, BC, far future.
epoch = Date.new(2000, 1, 1, Date::GREGORIAN)
oracle_date = lambda do |days|
  dt = epoch + days
  y = dt.year
  y <= 0 ? format('%04d-%02d-%02d BC', 1 - y, dt.month, dt.day) : format('%04d-%02d-%02d', y, dt.month, dt.day)
end
rng = Random.new(486)
days_list = [0, 1, -1, -10_957, -25_567, -719_528, -730_485, 2_932_896, 59, 60, 366, -365, -146_097] +
            Array.new(3000) { rng.rand(-1_500_000..2_900_000) }
days_list.each do |dd|
  check.(decode(C::SW_DATE, 4, [dd].pack('l<')), oracle_date.(dd), "date #{dd}")
  [0, 1, 999_999, 500_000, 43_200_000_000, 86_399_999_999, 123_000].each do |frac|
    us = dd * 86_400_000_000 + frac
    secs, f = frac.divmod(1_000_000)
    t = format('%02d:%02d:%02d', secs / 3600, secs % 3600 / 60, secs % 60)
    t += ".#{format('%06d', f).sub(/0+$/, '')}" unless f.zero?
    d = oracle_date.(dd)
    want = d.end_with?(' BC') ? "#{d.sub(' BC', '')} #{t} BC" : "#{d} #{t}"
    check.(decode(C::SW_TIMESTAMP, 8, [us].pack('q<')), want, "timestamp #{dd} #{frac}") if frac.zero? || dd.abs < 100_000 || dd % 7 == 0
  end
end
# timestamp before 1970 with microseconds, as the brief names it
us = (Date.new(1969, 12, 31, Date::GREGORIAN) - epoch).to_i * 86_400_000_000 + 23 * 3_600_000_000 + 59 * 60_000_000 + 59_999_999
check.(decode(C::SW_TIMESTAMP, 8, [us].pack('q<')), '1969-12-31 23:59:59.999999', 'timestamp 1969 micro')

# 2. NUMERIC: every precision class, negative, zero, scale 0, max precision.
{ [9, 2] => 1, [18, 4] => 2, [38, 10] => 4 }.each do |(prec, scale), words|
  vals = [0, 1, -1, 12_345, -12_345, 10**prec - 1, -(10**prec - 1), 10**(prec - 1)]
  vals.each do |v|
    bits = 32 * words
    u = v.negative? ? v + (1 << bits) : v
    bytes = Array.new(words) { |w| (u >> (32 * (words - 1 - w))) & 0xFFFFFFFF }.pack('V*')
    s = v.abs.to_s.rjust(scale + 1, '0')
    want = scale.zero? ? v.to_s : "#{'-' if v.negative?}#{s[0...-scale]}.#{s[-scale..]}"
    check.(decode(C::SW_NUMERIC, (prec << 8) | scale, bytes), want, "numeric(#{prec},#{scale}) #{v}")
  end
end
check.(decode(C::SW_NUMERIC, (9 << 8), [5].pack('V')), '5', 'numeric scale 0')

# 3. Integers, floats, bool.
[0, 1, -1, 127, -128].each { |v| check.(decode(C::SW_INT1, 1, [v].pack('c')), v.to_s, "int1 #{v}") }
[0, 32_767, -32_768].each { |v| check.(decode(C::SW_INT2, 2, [v].pack('s<')), v.to_s, "int2 #{v}") }
[0, 2_147_483_647, -2_147_483_648, 7].each { |v| check.(decode(C::SW_INT, 4, [v].pack('l<')), v.to_s, "int4 #{v}") }
[0, 9_223_372_036_854_775_807, -9_223_372_036_854_775_808].each { |v| check.(decode(C::SW_INT8, 8, [v].pack('q<')), v.to_s, "int8 #{v}") }
{ 1.5 => '1.5', -0.25 => '-0.25', 3.0 => '3', 1.0e100 => '1.0e+100', 0.1 => '0.1', -0.0 => '-0' }.each do |v, w|
  check.(decode(C::SW_DOUBLE, 8, [v].pack('E')), w, "double #{v}")
end
check.(decode(C::SW_BOOL, 1, "\x01"), 'true', 'bool t')
check.(decode(C::SW_BOOL, 1, "\x00"), 'false', 'bool f')
check.(decode(C::SW_TIME, 8, [45_296_000_001].pack('q<')), '12:34:56.000001', 'time')

# 4. Text: UTF-8, LATIN9 (including the euro sign at 0xA4), NCHAR padding, empty.
latin9 = SmartWire::CHAR_VARCHAR_ENCODINGS['latin9']
utf8 = SmartWire::CHAR_VARCHAR_ENCODINGS['utf8']
check.(decode(C::SW_VARCHAR, 40, "caf\xE9 \xA4".b, fixed: false, enc: latin9), "café €", 'varchar latin9')
check.(decode(C::SW_VARCHAR, 40, 'plain ascii'.b, fixed: false, enc: latin9), 'plain ascii', 'varchar ascii latin9')
check.(decode(C::SW_VARCHAR, 40, 'caf'.b + "\xC3\xA9".b, fixed: false, enc: utf8), "café", 'varchar utf8')
check.(decode(C::SW_VARCHAR, 40, ''.b, fixed: false, enc: latin9), '', 'varchar empty')
check.(decode(C::SW_CHAR, 5, "ab\xE9  ".b, enc: latin9), "abé  ", 'char latin9')
check.(decode(C::SW_NVARCHAR, 40, "n\xC3\xA9m \xE2\x82\xAC \xF0\x9F\x98\x80".b, fixed: false), "ném € \u{1F600}", 'nvarchar utf8')
check.(decode(C::SW_NCHAR, 6, 'ab'.b, fixed: false), 'ab    ', 'nchar pad')
check.(decode(C::SW_VARCHAR, 40, 'ab'.b, fixed: false, enc: latin9).encoding, Encoding::UTF_8, 'varchar result is UTF-8')
check.(decode(C::SW_NVARCHAR, 40, 'ab'.b, fixed: false).encoding, Encoding::UTF_8, 'nvarchar result is UTF-8')
begin
  decode(C::SW_NVARCHAR, 40, "a\xFFb".b, fixed: false)
  fails += 1; warn 'FAILED: invalid UTF-8 did not raise'
rescue SmartWire::CharDecodeError => e
  check.(e.sqlstate, '22021', 'invalid utf8 sqlstate')
end
begin
  decode(C::SW_VARCHAR, 40, "a\xFFb".b, fixed: false, enc: utf8)
  fails += 1; warn 'FAILED: invalid UTF-8 varchar did not raise'
rescue SmartWire::CharDecodeError => e
  check.(e.sqlstate, '22021', 'invalid utf8 varchar sqlstate')
end

# 4b. Several varying columns in any order: the walk of the record is cached
# per record and must give the same start for each column.
d = SmartWire::DbosDesc.allocate
{ nulls_allowed: 0, fixed_fields_size: 4, num_fields: 4,
  type: [C::SW_VARCHAR, C::SW_NVARCHAR, C::SW_VARCHAR, C::SW_NVARCHAR], size: [10, 10, 10, 10],
  offset: [2, 0, 3, 1], phys: [0, 1, 2, 3], fixed: [false] * 4 }.each { |k, v| d.instance_variable_set("@#{k}", v) }
vals = ['b' * 3, 'a', 'dddd', "c\u00e9"] # varying order 0..3 holds a, "cé", b, dddd
rec = "\0\0\0\0".b
['a', "c\u00e9", 'bbb', 'dddd'].each do |v|
  b = v.b
  rec << [b.bytesize + 2].pack('v') << b
  rec << "\0" if rec.bytesize.odd?
end
check.(d.decode_tuple([rec.bytesize].pack('l>') + rec, 4), ['bbb', 'a', 'dddd', "c\u00e9"], 'varying columns out of order')

# 4c. More distinct days than the day cache holds: every text stays right.
9000.times do |k|
  dd = -4_500 + k * 3
  check.(decode(C::SW_DATE, 4, [dd].pack('l<')), oracle_date.(dd), "date cache churn #{dd}")
end

# 5. NULL: the bitmap bit gives nil; the other columns are not shifted.
d = SmartWire::DbosDesc.allocate
{ nulls_allowed: 1, fixed_fields_size: 12, num_fields: 3, type: [C::SW_INT, C::SW_INT, C::SW_VARCHAR],
  size: [4, 4, 40], offset: [4, 8, 0], phys: [0, 1, 2], fixed: [true, true, false] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
rec = "\0\0\x02\0".b + [5].pack('l<') + [0].pack('l<') + [3].pack('v') + 'x'.b
rec << "\0"
row = d.decode_tuple([rec.bytesize].pack('l>') + rec, 3)
check.(row, ['5', nil, 'x'], 'null column')

# 6. Socket read-ahead: a row stream makes a few reads, not three per row.
t = [1].pack('s>') + "c0\0".b + [23, 4, -1, 0].pack('l> s> l> C')
xb = [0, 0, 0, 0, 0, 0, 4, 0, 1].pack('l>9') + [C::SW_INT, 4, 0, 4, 0, 0, 0, 1, 0].pack('l>9')
tuple = lambda { |i| rec = "\0\0\0\0".b + [i].pack('l<'); msg('Y', [rec.bytesize].pack('l>') + rec) }
n_rows = 3000
payload = msg('T', t) + msg('X', xb) + (1..n_rows).map { |i| tuple.(i) }.join + done + ready
reads = 0
counter = Module.new { define_method(:read_nonblock) { |*a, **k| reads += 1; super(*a, **k) } }
fake = FakeNps.new { |_sql, sock, _f| sock.write(payload) }
c = connect(fake)
TCPSocket.prepend(counter)
got = []
Timeout.timeout(60) { c.each_row('SELECT') { |r| got << r[0] } }
reads_for_stream = reads
check.(got, (1..n_rows).map(&:to_s), 'stream rows in order')
# The fake writes its reads too (it uses read, not read_nonblock). Three
# reads per row would give 9000 or more.
check.(reads_for_stream < n_rows / 10, true, "read-ahead: #{reads_for_stream} read_nonblock calls for #{n_rows} rows")
c.close
fake.close

# 7. Benchmark (prints only; nothing asserts on speed).
if ENV['BENCH']
  require 'benchmark'
  tup = lambda do |i|
    r = "\0\0\0\0".b + [i].pack('l<') + [i].pack('q<') + [i * 12_345].pack('q<') + [i * 1.5].pack('E') +
        [i % 9000 - 3000].pack('l<') + [i * 86_400_000_123].pack('q<') + [i & 1].pack('C')
    a = "name#{i}".b
    r << [a.bytesize + 2].pack('v') << a
    r << "\0" if r.bytesize.odd?
    [r.bytesize].pack('l>') + r
  end
  desc = SmartWire::DbosDesc.allocate
  { nulls_allowed: 1, fixed_fields_size: 40, num_fields: 8,
    type: [C::SW_INT, C::SW_INT8, C::SW_NUMERIC, C::SW_DOUBLE, C::SW_DATE, C::SW_TIMESTAMP, C::SW_BOOL, C::SW_VARCHAR],
    size: [4, 8, (18 << 8) | 4, 8, 4, 8, 1, 40], offset: [4, 8, 16, 24, 32, 36, 44, 0], phys: (0..7).to_a,
    fixed: [true] * 7 + [false] }.each { |k, v| desc.instance_variable_set("@#{k}", v) }
  tuples = Array.new(1000) { |i| tup.(i + 1) }
  w = Benchmark.realtime { 100_000.times { |i| desc.decode_tuple(tuples[i % 1000], 8, nil, nil) } }
  puts format('benchmark: decode_tuple %.2f us/row (8 fields)', w * 10)
end

exit 1 if fails > 0
puts 'OK: decode speed pass (values, read-ahead)'
