#!/usr/bin/env ruby
# Test for #1063: docs/session-settings.md 9.11. NPS 11.2 has no fixed wire
# encoding for JSON, JSONB and JSONPATH: a value whose characters all exist
# in LATIN9 comes as LATIN9 bytes, every other value as UTF-8 bytes.
# - json_encoding 'auto' (default): decode as UTF-8; bytes that are not valid
#   UTF-8 decode as LATIN9. Never 22021.
# - 'utf8' forces UTF-8: invalid bytes raise CharDecodeError (22021) at the
#   end of the answer, and the connection and the transaction stay usable.
# - 'latin9' forces LATIN9.
# - The rule holds on the table path (dbos) and on the text-row path.
# - NCHAR, NVARCHAR and the other text-row values stay strict UTF-8.
# - An unknown option value raises before any network I/O.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

C = SmartWire::Client
L9 = '{"a":"é€ Š"}'.encode(Encoding::ISO_8859_15).b # LATIN9 bytes, not valid UTF-8
U8 = '{"a":"é ż €"}'.b                              # UTF-8 bytes
BOTH = "{\"a\":\"\xC3\xA9\"}".b                      # LATIN9 'Ã©' and UTF-8 'é': the server limit
def utf8?(s) = s.is_a?(String) && s.encoding == Encoding::UTF_8 && s.valid_encoding?

# ---- 1. the dbos decode --------------------------------------------------------
def decode(type, bytes, json)
  d = SmartWire::DbosDesc.allocate
  { nulls_allowed: 0, fixed_fields_size: 4, num_fields: 1, type: [type], size: [100],
    offset: [0], phys: [0], fixed: [false] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
  rec = "\0\0\0\0".b + [bytes.bytesize + 2].pack('v') + bytes
  d.decode_tuple([rec.bytesize].pack('l>') + rec, 1, nil, [SmartWire::Column.new('J', 2652)], json)[0]
end

{ 'JSON' => C::SW_JSON, 'JSONB' => C::SW_JSONB, 'JSONPATH' => C::SW_JSONPATH }.each do |label, type|
  s = decode(type, L9, :auto)
  check(s == '{"a":"é€ Š"}' && utf8?(s), "#{label} auto: LATIN9 bytes read as LATIN9, got #{s.inspect}")
  s = decode(type, U8, :auto)
  check(s == '{"a":"é ż €"}' && utf8?(s), "#{label} auto: UTF-8 bytes read as UTF-8, got #{s.inspect}")
  s = decode(type, BOTH, :auto)
  check(s == '{"a":"é"}', "#{label} auto: bytes valid in both read as UTF-8 (server limit), got #{s.inspect}")
  all = (0x80..0xFF).map(&:chr).join.b
  s = (decode(type, all, :auto) rescue $!)
  check(utf8?(s) && s.length == 128, "#{label} auto: no byte raises, got #{s.class}")
  s = decode(type, BOTH, :latin9)
  check(s == '{"a":"Ã©"}' && utf8?(s), "#{label} latin9: forces LATIN9, got #{s.inspect}")
  s = decode(type, U8, :utf8)
  check(s == '{"a":"é ż €"}', "#{label} utf8: valid UTF-8 reads, got #{s.inspect}")
  e = (decode(type, L9, :utf8) rescue $!)
  check(e.is_a?(SmartWire::CharDecodeError) && e.sqlstate == '22021' && e.message.include?('column 1 (J)') &&
        e.message.include?('json_encoding'), "#{label} utf8: invalid bytes raise 22021 and name the option, got #{e.inspect}")
  s = decode(type, L9, nil)
  check(s == '{"a":"é€ Š"}', "#{label}: no mode given means auto, got #{s.inspect}")
end
{ 'NCHAR' => C::SW_NCHAR, 'NVARCHAR' => C::SW_NVARCHAR }.each do |label, type|
  e = (decode(type, L9, :auto) rescue $!)
  check(e.is_a?(SmartWire::CharDecodeError) && !e.message.include?('json_encoding'),
        "#{label} stays strict UTF-8, got #{e.inspect}")
end

# ---- 2. the option -------------------------------------------------------------
{ 'auto' => 'auto', :AUTO => 'auto', 'utf8' => 'utf8', 'UTF-8' => 'utf8', 'latin9' => 'latin9',
  'Latin-9' => 'latin9', 'iso-8859-15' => 'latin9' }.each do |given, want|
  check(SmartWire.json_encoding(given).to_s == want, "json_encoding #{given.inspect} is #{want}")
end
['latin1', '', nil, 9, 'utf16'].each do |bad|
  e = (SmartWire.json_encoding(bad) rescue $!)
  check(e.is_a?(SmartWire::Error) && e.message.include?('json_encoding'), "json_encoding #{bad.inspect} is refused, got #{e.inspect}")
end

# ---- 3. over the wire ----------------------------------------------------------
def desc(oid) = msg('T', [1].pack('s>') + "J\0" + [oid, -1, -1].pack('l> s> l>') + "\0")
def dbos_desc(type)
  msg('X', [0, 1, 0, 0, 0, 0, 4, 0, 1].pack('l>9') + [type, 100, 0, 0, 0, 0, 0, 0, 0].pack('l>9'))
end

def tuple(bytes)
  rec = "\0\0\0\0".b + [bytes.bytesize + 2].pack('v') + bytes
  rec << "\0" if rec.bytesize.odd?
  msg('Y', [rec.bytesize].pack('l>') + rec)
end

def text_row(bytes) = msg('D', "\x80".b + [bytes.bytesize + 4].pack('l>') + bytes)
JSON_OIDS = { 2652 => C::SW_JSON, 2653 => C::SW_JSONB, 2654 => C::SW_JSONPATH }.freeze
seen = []
fake = FakeNps.new do |sql, c, _f|
  seen << sql
  case sql
  when /\ATEXT (\d+)\z/ then c.write(desc($1.to_i) + text_row(L9) + text_row(U8) + done + ready)
  when /\ATABLE (\d+)\z/ then c.write(desc($1.to_i) + dbos_desc(JSON_OIDS.fetch($1.to_i)) + tuple(L9) + tuple(U8) + done + ready)
  when 'BEGIN', 'COMMIT', 'ROLLBACK' then c.write(done(sql) + ready)
  else c.write(row_desc + data_row(1) + done + ready)
  end
end
want_auto = [['{"a":"é€ Š"}'], ['{"a":"é ż €"}']]
conn = connect(fake)
check(conn.json_encoding == 'auto', "the default is auto, got #{conn.json_encoding.inspect}")
JSON_OIDS.each_key do |oid|
  %w[TEXT TABLE].each do |path|
    r = (conn.query("#{path} #{oid}").rows rescue $!)
    check(r == want_auto, "auto, #{path} path, OID #{oid}: both encodings read, got #{r.inspect}")
  end
end
# A text-row value of another type stays strict UTF-8.
e = (conn.query('TEXT 25') rescue $!)
check(e.is_a?(SmartWire::CharDecodeError), "a text row of another type stays strict, got #{e.inspect}")
conn.close

conn = connect(fake, json_encoding: 'latin9')
r = conn.query('TABLE 2652').rows
check(r[0] == ['{"a":"é€ Š"}'] && r[1] != ['{"a":"é ż €"}'] && utf8?(r[1][0]), "latin9 forces LATIN9, got #{r.inspect}")
conn.close

conn = connect(fake, json_encoding: :utf8)
check(conn.json_encoding == 'utf8', 'Client#json_encoding gives the canonical name')
conn.begin_transaction
%w[TEXT TABLE].each do |path|
  e = (conn.query("#{path} 2652") rescue $!)
  check(e.is_a?(SmartWire::CharDecodeError) && e.sqlstate == '22021', "utf8, #{path} path: invalid bytes raise 22021, got #{e.inspect}")
end
# The decode-error rule: a client-side error does not fail the transaction.
check(conn.in_transaction? && !conn.transaction_failed?, 'utf8: the decode error does not mark the transaction failed')
check((conn.query('SELECT 1').rows rescue $!) == [['1']], 'utf8: the next statement runs')
r = (conn.commit rescue $!)
check(!r.is_a?(Exception), "utf8: COMMIT runs, got #{r.inspect}")
check(seen.last == 'COMMIT', "utf8: COMMIT went to the server, got #{seen.last.inspect}")
conn.close

# An unknown value raises before any network I/O.
before = seen.size
e = (connect(fake, json_encoding: 'latin1') rescue $!)
check(e.is_a?(SmartWire::Error) && e.message.include?('json_encoding') && e.message.include?('no connection was opened'),
      "an unknown json_encoding is refused, got #{e.inspect}")
check(seen.size == before, 'nothing was sent for the refused option')

fake.close
finish!
