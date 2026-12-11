#!/usr/bin/env ruby
# Test for #950: the connect option char_varchar_encoding selects how the
# driver decodes CHAR, VARCHAR and VARFIXEDCHAR bytes of a table scan
# (latin9 default, latin1, utf8). NCHAR, NVARCHAR and JSON stay UTF-8.
# - An unknown value fails at connect, before any network I/O.
# - Under utf8, bytes that are not valid UTF-8 raise CharDecodeError that
#   names the column. The driver reads the rest of the answer first, so the
#   same connection runs the next statement (no close in mid-answer: NPS
#   7.2 restarts, #188). Never NULL, empty or U+FFFD in silence.
# - Every returned String carries the UTF-8 encoding tag.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

C = SmartWire::Client
SmartWire::Client.drain_seconds = 4

# LATIN9 bytes of '€uro Š ž œ Ÿ'. The same bytes read as LATIN1 give
# '¤uro ¦ ¸ ½ ¾'.
EURO_L9 = "\xA4uro \xA6 \xB8 \xBD \xBE".b
EURO = '€uro Š ž œ Ÿ'
EURO_L1 = '¤uro ¦ ¸ ½ ¾'
BAD_UTF8 = "ab\xE9cd".b # 0xE9 starts a 3-byte sequence; 'c' is not a continuation

# ---- 1. dbos decode: one varying field, as decode_types_486_test.rb ----------
def decode(type, size, bytes, enc, fixed: false, names: nil)
  d = SmartWire::DbosDesc.allocate
  { nulls_allowed: 0, fixed_fields_size: 4, num_fields: 1, type: [type], size: [size],
    offset: [fixed ? 4 : 0], phys: [0], fixed: [fixed] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
  rec = "\0\0\0\0".b + (fixed ? bytes : [bytes.bytesize + 2].pack('v') + bytes)
  d.decode_tuple([rec.bytesize].pack('l>') + rec, 1, enc, names)[0]
end

def utf8?(s) = s.is_a?(String) && s.encoding == Encoding::UTF_8 && s.valid_encoding?

latin9 = SmartWire.char_varchar_encoding('latin9')
latin1 = SmartWire.char_varchar_encoding('latin1')
utf8 = SmartWire.char_varchar_encoding('utf8')

[[C::SW_VARCHAR, false], [C::SW_CHAR, true]].each do |type, fixed|
  n = EURO_L9.bytesize
  s = decode(type, n, EURO_L9, latin9, fixed: fixed)
  check(s == EURO && utf8?(s), "latin9 type #{type}: got #{s.inspect}")
  s = decode(type, n, EURO_L9, latin1, fixed: fixed)
  check(s == EURO_L1 && utf8?(s), "latin1 type #{type}: got #{s.inspect}")
  s = decode(type, EURO.bytesize, EURO.b, utf8, fixed: fixed)
  check(s == EURO && utf8?(s), "utf8 type #{type}: got #{s.inspect}")
end
s = decode(C::SW_VARFIXEDCHAR, 15, EURO_L9, latin1)
check(s == EURO_L1.ljust(15) && utf8?(s), "latin1 varfixedchar pads to 15: got #{s.inspect}")

# The default (no encoding argument) is LATIN9: the old behaviour stays.
d = SmartWire::DbosDesc.allocate
{ nulls_allowed: 0, fixed_fields_size: 4, num_fields: 1, type: [C::SW_VARCHAR], size: [20],
  offset: [0], phys: [0], fixed: [false] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
rec = "\0\0\0\0".b + [EURO_L9.bytesize + 2].pack('v') + EURO_L9
check(d.decode_tuple([rec.bytesize].pack('l>') + rec, 1)[0] == EURO, 'decode_tuple default is latin9')

# Every one of the 256 bytes: latin9 differs from latin1 at exactly the eight
# LATIN9 positions; latin1 is the code point of the byte. Both are UTF-8.
diff = []
(0..255).each do |b|
  l9 = decode(C::SW_VARCHAR, 1, b.chr.b, latin9)
  l1 = decode(C::SW_VARCHAR, 1, b.chr.b, latin1)
  check(utf8?(l9) && utf8?(l1), "byte 0x#{format('%02X', b)} gives UTF-8 Strings")
  check(l1.ord == b, "latin1 byte 0x#{format('%02X', b)} is U+00#{format('%02X', b)}, got #{l1.inspect}")
  diff << b if l9 != l1
end
check(diff == [0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC, 0xBD, 0xBE],
      "latin9 differs from latin1 at the 8 LATIN9 bytes only, got #{diff.map { |b| format('%02X', b) }}")

# An empty value is an empty UTF-8 String, never nil, in each encoding.
[latin9, latin1, utf8].each do |e|
  s = decode(C::SW_VARCHAR, 5, ''.b, e)
  check(s == '' && utf8?(s), "empty varchar under #{e}: got #{s.inspect} #{s&.encoding}")
end

# NVARCHAR and NCHAR stay UTF-8 under latin1 and latin9.
[latin9, latin1].each do |e|
  s = decode(C::SW_NVARCHAR, 20, EURO.b, e)
  check(s == EURO && utf8?(s), "nvarchar stays UTF-8 under #{e}: got #{s.inspect}")
end

# Invalid UTF-8 under utf8 raises, and names the column.
begin
  v = decode(C::SW_VARCHAR, 10, BAD_UTF8, utf8, names: [SmartWire::Column.new('NAME', 1043)])
  check(false, "invalid UTF-8 under utf8 must raise, got #{v.inspect}")
rescue SmartWire::CharDecodeError => e
  check(e.is_a?(SmartWire::Error), 'CharDecodeError is a SmartWire::Error')
  check(e.message.include?('column 1 (NAME)'), "the error names the column: #{e.message}")
  check(e.message.include?('0xE9') && e.message.include?('offset 2'), "the error gives the byte: #{e.message}")
  check(e.sqlstate == '22021', "sqlstate 22021, got #{e.sqlstate.inspect}")
end
# The same bytes under latin9 and latin1 decode (every byte is valid there).
check(decode(C::SW_VARCHAR, 10, BAD_UTF8, latin9) == 'abécd', 'latin9 decodes the same bytes')

# ---- 2. the option value: spellings and unknown values -----------------------
{ 'latin9' => 'latin9', 'LATIN-9' => 'latin9', 'iso-8859-15' => 'latin9', 'Latin1' => 'latin1',
  'latin' => 'latin1', 'ISO-8859-1' => 'latin1', 'utf8' => 'utf8', 'UTF-8' => 'utf8', :utf8 => 'utf8' }.each do |v, want|
  got = SmartWire.char_varchar_encoding(v)
  check(got.name == want, "#{v.inspect} gives #{want}, got #{got.name.inspect}")
rescue SmartWire::Error => e
  check(false, "#{v.inspect} must be accepted: #{e.message}")
end

# An unknown value fails at connect and opens no TCP connection.
listener = TCPServer.new('127.0.0.1', 0)
[nil, '', 'utf16', 'latin2', 'cp1252', ' utf8', 1].each do |bad|
  C.connect(host: '127.0.0.1', port: listener.addr[1], database: 'D', user: 'u', password: 'p',
            char_varchar_encoding: bad, connect_timeout: 1)
  check(false, "char_varchar_encoding #{bad.inspect} must raise")
rescue SmartWire::Error => e
  check(e.message.include?('char_varchar_encoding') && e.message.include?('no connection was opened'),
        "#{bad.inspect}: clear error, got #{e.message}")
end
begin
  listener.accept_nonblock
  check(false, 'an unknown char_varchar_encoding opened a TCP connection')
rescue IO::WaitReadable
  nil # no connection: the check came before any network I/O
end
listener.close

# ---- 3. a live-like answer from a fake appliance -----------------------------
# T (one VARCHAR column V), X (dbos descriptor), Y tuples, C, Z.
def varchar_desc = msg('T', [1].pack('s>') + "V\0" + [1043, -1, -1].pack('l> s> l>') + "\0")

def dbos_desc
  head = [0, 1, 0, 0, 0, 0, 4, 0, 1].pack('l>9') # nulls allowed, fixed size 4, 1 field
  field = [C::SW_VARCHAR, 40, 0, 0, 0, 0, 0, 0, 0].pack('l>9') # varying index 0, phys 0
  msg('X', head + field)
end

def tuple(bytes)
  rec = "\0\0\0\0".b + [bytes.bytesize + 2].pack('v') + bytes
  rec << "\0" if rec.bytesize.odd?
  msg('Y', [rec.bytesize].pack('l>') + rec)
end

fake = FakeNps.new do |sql, c, _f|
  case sql
  when 'EURO' then c.write(varchar_desc + dbos_desc + tuple(EURO_L9) + done + ready)
  when 'UTF8' then c.write(varchar_desc + dbos_desc + tuple(EURO.b) + done + ready)
  # A bad row in the middle: rows before and after it, then the end.
  when 'BAD' then c.write(varchar_desc + dbos_desc + tuple('ok'.b) + tuple(BAD_UTF8) +
                          (1..50).map { tuple('after'.b) }.join + done + ready)
  else c.write(row_desc + data_row(1) + done + ready)
  end
end

{ 'latin9' => EURO, 'latin1' => EURO_L1 }.each do |enc, want|
  conn = connect(fake, char_varchar_encoding: enc)
  got = conn.query('EURO').rows[0][0]
  check(got == want && utf8?(got), "#{enc} over the wire: got #{got.inspect}")
  conn.close
end
conn = connect(fake) # default
check(conn.query('EURO').rows[0][0] == EURO, 'the default over the wire is latin9')
check(conn.char_varchar_encoding == 'latin9', "char_varchar_encoding reader: #{conn.char_varchar_encoding.inspect}")
conn.close

conn = connect(fake, char_varchar_encoding: 'utf-8')
check(conn.char_varchar_encoding == 'utf8', 'utf-8 reads back as utf8')
got = conn.query('UTF8').rows[0][0]
check(got == EURO && utf8?(got), "utf8 over the wire: got #{got.inspect}")

# query: the bad row raises after the whole answer is read; SELECT 1 then works.
begin
  r = conn.query('BAD')
  check(false, "BAD must raise, got rows #{r&.rows.inspect}")
rescue SmartWire::CharDecodeError => e
  check(e.message.include?('column 1 (V)'), "query error names the column: #{e.message}")
end
begin
  check(conn.query('SELECT 1').rows == [['1']], 'SELECT 1 on the same connection after the decode error')
rescue SmartWire::Error => e
  check(false, "the connection is out of step after the decode error: #{e.class}: #{e.message}")
end

# each_row: the rows before the bad row arrive; then the error; then SELECT 1.
seen = []
begin
  conn.each_row('BAD') { |row| seen << row[0] }
  check(false, 'each_row BAD must raise')
rescue SmartWire::CharDecodeError => e
  check(e.message.include?('column 1 (V)'), "each_row error names the column: #{e.message}")
end
check(seen == ['ok'], "each_row gave only the rows before the bad row: #{seen.inspect}")
begin
  check(conn.query('SELECT 1').rows == [['1']], 'SELECT 1 after the each_row decode error')
rescue SmartWire::Error => e
  check(false, "out of step after the each_row decode error: #{e.class}: #{e.message}")
end
conn.close
fake.close
finish!
