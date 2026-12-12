#!/usr/bin/env ruby
# Test for #983, part 2: typed values.
# - typed: false (the default) keeps every value a String: old callers see
#   no change.
# - typed: true gives Integer, BigDecimal (NUMERIC, no precision loss),
#   Float, true/false, Date (proleptic Gregorian, BC too), Time (UTC, with
#   the wall clock of the TIMESTAMP and every microsecond) and binary
#   Strings. TIME, TIMETZ, INTERVAL and text stay Strings.
# - A value that does not parse raises ValueDecodeError after the whole
#   answer is read: never a wrong value, and the connection stays usable.
# - Binding: Date (also BC), Time (also BC) and SmartWire::Blob (X'..').
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'bigdecimal'
require 'date'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4
cast = ->(text, oid) { SmartWire.cast_value(text, oid) }

# ---- 1. one value per type -------------------------------------------------
check(cast.call('42', 23) == 42 && cast.call('42', 23).is_a?(Integer), 'INT4 -> Integer')
check(cast.call('-128', 2500) == -128, 'BYTEINT -> Integer')
check(cast.call('-32768', 21) == -32_768, 'SMALLINT -> Integer')
check(cast.call('-9223372036854775808', 20) == -9_223_372_036_854_775_808, 'BIGINT min -> Integer')
big = '-12345678901234567890123456.789012345678'
v = cast.call(big, 1700)
check(v.is_a?(BigDecimal) && v.to_s('F') == big, "NUMERIC(38) keeps every digit: #{v.inspect}")
check(cast.call('0.10', 1700) == BigDecimal('0.1'), 'NUMERIC 0.10')
check(cast.call('1.5', 701) == 1.5 && cast.call('0.1', 700) == 0.1, 'DOUBLE and REAL -> Float')
check(cast.call('NaN', 701).nan?, 'DOUBLE NaN')
check(cast.call('-Infinity', 701) == -Float::INFINITY && cast.call('Infinity', 700) == Float::INFINITY, 'infinities')
check(cast.call('true', 16) == true && cast.call('false', 16) == false, 'BOOLEAN -> true/false')
d = cast.call('2024-02-29', 1082)
check(d.is_a?(Date) && d == Date.new(2024, 2, 29), "DATE -> Date: #{d.inspect}")
# Proleptic Gregorian, as NPS: 1500-03-01 is not the Julian 1500-03-01.
d = cast.call('1500-03-01', 1082)
check(d.jd == Date.new(1500, 3, 1, Date::GREGORIAN).jd && d.to_s == '1500-03-01', "DATE 1500 is Gregorian: #{d.jd}")
d = cast.call('0044-03-15 BC', 1082)
check(d.year == -43 && d.month == 3 && d.day == 15, "DATE 44 BC is year -43: #{d.inspect}")
t = cast.call('2024-06-30 23:59:58.000123', 1114)
check(t.is_a?(Time) && t.utc? && [t.year, t.month, t.day, t.hour, t.min, t.sec, t.usec] == [2024, 6, 30, 23, 59, 58, 123],
      "TIMESTAMP -> UTC Time with microseconds: #{t.inspect} #{t.usec}")
t = cast.call('0001-01-01 00:00:00 BC', 1114)
check(t.year.zero?, "TIMESTAMP 1 BC is year 0: #{t.inspect}")
check(cast.call('2024-06-30 10:00:00', 1114).usec.zero?, 'TIMESTAMP without a fraction')
# Live NPS 7.2 and 11.2 send a TIMESTAMP column as OID 1184.
t = cast.call('2024-06-30 23:59:58.5', 1184)
check(t.is_a?(Time) && t.usec == 500_000 && t.hour == 23, "TIMESTAMP as OID 1184 -> Time: #{t.inspect}")
check(cast.call('10:00:00.5', 1083) == '10:00:00.5', 'TIME stays a String')
check(cast.call('1 day 02:00:00', 1186) == '1 day 02:00:00', 'INTERVAL stays a String')
check(cast.call('abc', 1043) == 'abc', 'VARCHAR stays a String')
bin = "\x00\xFF'".b
check(cast.call(bin, 2568).equal?(bin), 'VARBINARY stays the binary String')
check(cast.call(nil, 23).nil?, 'NULL stays nil')
[['x1', 23], ['1.2.3', 1700], ['2024-13-01', 1082], ['tru', 16], ['2024-01-01 25:00:00', 1114]].each do |text, oid|
  cast.call(text, oid)
  check(false, "#{text.inspect} (OID #{oid}) must raise")
rescue SmartWire::ValueDecodeError => e
  check(e.message.include?(text) && e.sqlstate == '22P02', "bad #{text.inspect}: #{e.message}")
end

# ---- 2. binding typed values -----------------------------------------------
c0 = SmartWire::Client.allocate
lit = ->(v) { c0.send(:literal, v) }
check(lit.call(Date.new(2024, 2, 29)) == "'2024-02-29'", "Date literal: #{lit.call(Date.new(2024, 2, 29))}")
# (#1026 S4) Ruby's Date and DateTime use the Julian calendar before 1582
# (Date::ITALY); NPS uses the proleptic Gregorian calendar. The literal
# names the same DAY in Gregorian fields: Julian 44 BC March 15 is
# Gregorian March 13. The old literal sent the Julian fields: a day off.
check(lit.call(Date.new(-43, 3, 15)) == "'0044-03-13 BC'", "BC Date literal: #{lit.call(Date.new(-43, 3, 15))}")
check(lit.call(Date.new(-43, 3, 15, Date::GREGORIAN)) == "'0044-03-15 BC'", 'a Gregorian Date keeps its fields')
check(lit.call(Date.new(1000, 1, 1)) == "'1000-01-06'", "Julian 1000-01-01 is Gregorian 1000-01-06: #{lit.call(Date.new(1000, 1, 1))}")
check(lit.call(Date.new(1582, 10, 15)) == "'1582-10-15'" && lit.call(Date.new(1582, 10, 4)) == "'1582-10-14'",
      'the days at the calendar reform')
[Date.new(1000, 1, 1), Date.new(-43, 3, 15), Date.new(1, 1, 1), Date.new(0, 12, 31), Date.new(2024, 2, 29)].each do |d|
  back = cast.call(lit.call(d)[1..-2], 1082)
  check(back == d && back.jd == d.jd, "Date round trip #{d} (jd #{d.jd}): #{back.inspect}")
end
[DateTime.new(1000, 1, 1, 12, 30, 15), DateTime.new(-43, 3, 15, 1, 2, 3)].each do |dt|
  back = cast.call(lit.call(dt)[1..-2], 1114)
  g = dt.gregorian # DateTime#to_time copies the Julian fields: build the instant from the Gregorian ones
  want = Time.utc(g.year, g.month, g.day, g.hour, g.min, g.sec)
  check(back == want && g.jd == dt.jd, "DateTime round trip #{dt}: #{back.inspect} want #{want.inspect}")
end
check(lit.call(Time.utc(0, 1, 1, 0, 0, 0)) == "'0001-01-01 00:00:00.000000 BC'", "BC Time literal: #{lit.call(Time.utc(0, 1, 1))}")
check(lit.call(Time.utc(2024, 1, 2, 3, 4, 5, 6)) == "'2024-01-02 03:04:05.000006'", 'Time literal unchanged')
check(lit.call(SmartWire::Blob.new("\x00\xFF'".b)) == "X'00ff27'", "Blob literal: #{lit.call(SmartWire::Blob.new("\x00\xFF'".b))}")
check(lit.call(SmartWire::Blob.new('')) == "X''", 'empty Blob')
check(lit.call(BigDecimal('-12345678901234567890.123456789')) == ' -12345678901234567890.123456789', 'BigDecimal literal')

# ---- 3. over the wire --------------------------------------------------------
def desc(*cols) = msg('T', [cols.size].pack('s>') + cols.map { |n, oid| "#{n}\0" + [oid, -1, -1].pack('l> s> l>') + "\0" }.join)

def text_row(*vals)
  bm = Array.new((vals.size + 7) / 8, 0)
  vals.each_with_index { |v, i| bm[i / 8] = (bm[i / 8] || 0) | (0x80 >> (i % 8)) unless v.nil? }
  msg('D', bm.pack('C*') + vals.compact.map { |v| [v.bytesize + 4].pack('l>') + v.b }.join)
end

COLS = [['I', 23], ['N', 1700], ['B', 16], ['D', 1082], ['T', 1184], ['F', 701], ['V', 1043], ['X', 2568], ['Z', 23]].freeze
fake = FakeNps.new do |sql, c, _f|
  case sql
  when 'ROW' then c.write(desc(*COLS) + text_row('7', '1.50', 't', '2024-01-02', '2024-01-02 03:04:05.5', '2.5', 'v', "X'00FF'", nil) + done + ready)
  when 'BADROW' then c.write(desc(['I', 23]) + text_row('1') + text_row('zz') + text_row('3') + done + ready)
  else c.write(row_desc + data_row(1) + done + ready)
  end
end
c = connect(fake)
row = c.query('ROW').rows[0]
check(row == ['7', '1.50', 'true', '2024-01-02', '2024-01-02 03:04:05.5', '2.5', 'v', "\x00\xFF".b, nil],
      "typed: false keeps Strings (backward compatible): #{row.inspect}")
check(c.typed == false, 'typed is false by default')
c.close

c = connect(fake, typed: true)
row = c.query('ROW').rows[0]
want = [7, BigDecimal('1.5'), true, Date.new(2024, 1, 2), Time.utc(2024, 1, 2, 3, 4, Rational(55, 10)), 2.5, 'v', "\x00\xFF".b, nil]
check(row == want, "typed: true: #{row.inspect}")
check(row[1].is_a?(BigDecimal) && row[4].usec == 500_000, 'BigDecimal and microseconds')
got = []
c.each_row('ROW') { |r| got << r }
check(got == [want], "each_row gives typed rows: #{got.inspect}")
begin
  c.query('BADROW')
  check(false, 'a bad INT4 text must raise')
rescue SmartWire::ValueDecodeError => e
  check(e.message.include?('column 1 (I)'), "names the column: #{e.message}")
end
check(c.query('SELECT 1').rows == [[1]], 'the connection is in step after the decode error')
c.typed = false
check(c.query('SELECT 1').rows == [['1']], 'typed = false switches back to Strings')
begin
  connect(fake, typed: 'yes')
  check(false, 'typed must be true or false')
rescue SmartWire::Error => e
  check(e.message.include?('typed'), e.message)
end
c.close
fake.close

# ---- (#1026) after a value that does not parse, no later row reaches the caller ------------
# Both read paths (text rows 'D' and dbos tuples 'Y') skip every row after
# the first ValueDecodeError and raise it at 'Z'. Without the skip, each_row
# gave the block the rows AFTER the bad one, so the caller saw rows 1 and 3
# and could not know that row 2 was missing until the end.
def vc_dbos
  head = [0, 1, 0, 0, 0, 0, 4, 0, 1].pack('l>9')
  msg('X', head + [SmartWire::Client::SW_VARCHAR, 40, 0, 0, 0, 0, 0, 0, 0].pack('l>9'))
end

def vc_tuple(text)
  rec = "\0\0\0\0".b + [text.bytesize + 2].pack('v') + text.b
  rec << "\0" if rec.bytesize.odd?
  msg('Y', [rec.bytesize].pack('l>') + rec)
end
seq = FakeNps.new do |sql, sock, _f|
  case sql
  when 'DSEQ' then sock.write(desc(['I', 23]) + text_row('1') + text_row('x') + text_row('3') + done + ready)
  when 'YSEQ' then sock.write(desc(['I', 23]) + vc_dbos + vc_tuple('1') + vc_tuple('x') + vc_tuple('3') + done + ready)
  else sock.write(row_desc + data_row(1) + done + ready)
  end
end
cs = connect(seq, typed: true)
%w[DSEQ YSEQ].each do |q|
  got = []
  begin
    cs.each_row(q) { |r| got << r }
    check(false, "#{q}: a bad INT4 text must raise")
  rescue SmartWire::ValueDecodeError => e
    check(e.message.include?('column 1 (I)'), "#{q}: #{e.message}")
  end
  check(got == [[1]], "#{q}: no row after the bad one reaches the block: #{got.inspect}")
  begin
    cs.query(q)
    check(false, "#{q}: query must raise too")
  rescue SmartWire::ValueDecodeError => e
    check(e.results.empty?, "#{q}: no partial result: #{e.results.inspect}")
  end
  check(cs.query('SELECT 1').rows == [[1]], "#{q}: the connection is in step")
end
cs.close
seq.close
finish!
