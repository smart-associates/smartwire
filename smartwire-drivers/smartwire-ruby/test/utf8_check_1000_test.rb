#!/usr/bin/env ruby
# Test for #1000: NCHAR, NVARCHAR, JSON (dbos path) and every value of a text
# row ('D', a query with no FROM) must be valid UTF-8. Invalid bytes raise
# CharDecodeError (SQLSTATE 22021) that names the column. The driver reads
# the answer to its end first, so the same connection runs the next
# statement (no close in mid-answer: NPS 7.2 restarts, #188).
# Coordinator rule: a decode error is a client-side read error. It does not
# mark the transaction failed; the next statement and COMMIT work. Rows that
# the caller never fetched (early break of each_row) do not raise.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

C = SmartWire::Client
SmartWire::Client.drain_seconds = 4

BAD = "ab\xE9cd".b # 0xE9 starts a 3-byte sequence; 'c' is not a continuation
GOOD = 'café ż €'

def utf8?(s) = s.is_a?(String) && s.encoding == Encoding::UTF_8 && s.valid_encoding?

# ---- 1. dbos decode of the UTF-8 types ---------------------------------------
def decode(type, size, bytes, names: nil)
  d = SmartWire::DbosDesc.allocate
  { nulls_allowed: 0, fixed_fields_size: 4, num_fields: 1, type: [type], size: [size],
    offset: [0], phys: [0], fixed: [false] }.each { |k, v| d.instance_variable_set("@#{k}", v) }
  rec = "\0\0\0\0".b + [bytes.bytesize + 2].pack('v') + bytes
  d.decode_tuple([rec.bytesize].pack('l>') + rec, 1, nil, names)[0]
end

# (#1063) JSON, JSONB and JSONPATH left this list: they decode as UTF-8, else
# LATIN9, and never raise (json_decode_1063_test.rb).
{ 'NCHAR' => C::SW_NCHAR, 'NVARCHAR' => C::SW_NVARCHAR, 'UNKNOWN' => C::SW_UNKNOWN }.each do |label, type|
  s = decode(type, GOOD.length, GOOD.b)
  check(s == GOOD && utf8?(s), "#{label}: valid UTF-8 reads unchanged, got #{s.inspect}")
  begin
    v = decode(type, 10, BAD, names: [SmartWire::Column.new('N', 2522)])
    check(false, "#{label}: invalid UTF-8 must raise, got #{v.inspect}")
  rescue SmartWire::CharDecodeError => e
    check(e.message.include?('column 1 (N)'), "#{label}: the error names the column: #{e.message}")
    check(e.message.include?('0xE9') && e.message.include?('offset 2'), "#{label}: the error gives the byte: #{e.message}")
    check(e.sqlstate == '22021', "#{label}: sqlstate 22021, got #{e.sqlstate.inspect}")
    check(!e.message.include?('char_varchar_encoding'),
          "#{label}: the option cannot fix an N-type value; the text must not name it: #{e.message}")
  end
end

# ---- 2. over the wire: dbos rows and text rows --------------------------------
def nvarchar_desc = msg('T', [1].pack('s>') + "N\0" + [2522, -1, -1].pack('l> s> l>') + "\0")
def text_desc = msg('T', [1].pack('s>') + "T\0" + [25, -1, -1].pack('l> s> l>') + "\0")

def dbos_desc
  head = [0, 1, 0, 0, 0, 0, 4, 0, 1].pack('l>9')
  field = [C::SW_NVARCHAR, 40, 0, 0, 0, 0, 0, 0, 0].pack('l>9')
  msg('X', head + field)
end

def tuple(bytes)
  rec = "\0\0\0\0".b + [bytes.bytesize + 2].pack('v') + bytes
  rec << "\0" if rec.bytesize.odd?
  msg('Y', [rec.bytesize].pack('l>') + rec)
end

def text_row(bytes) = msg('D', "\x80".b + [bytes.bytesize + 4].pack('l>') + bytes)

fake = FakeNps.new do |sql, c, _f|
  case sql
  when 'NBAD' then c.write(nvarchar_desc + dbos_desc + tuple('ok'.b) + tuple(BAD) +
                           (1..50).map { tuple('after'.b) }.join + done + ready)
  when 'NGOOD' then c.write(nvarchar_desc + dbos_desc + tuple(GOOD.b) + done + ready)
  when 'TBAD' then c.write(text_desc + text_row('ok'.b) + text_row(BAD) +
                           (1..50).map { text_row('after'.b) }.join + done + ready)
  # The bad row comes after many good rows: an early break never reads it.
  when 'LATE' then c.write(text_desc + (1..20).map { text_row('ok'.b) }.join + text_row(BAD) + done + ready)
  when 'BEGIN' then c.write(done('BEGIN') + ready)
  when 'COMMIT' then c.write(done('COMMIT') + ready)
  when 'ROLLBACK' then c.write(done('ROLLBACK') + ready)
  else c.write(row_desc + data_row(1) + done + ready)
  end
end

conn = connect(fake)
check(conn.query('NGOOD').rows == [[GOOD]], 'valid NVARCHAR over the wire reads unchanged')
%w[NBAD TBAD].each do |q|
  begin
    r = conn.query(q)
    check(false, "#{q}: must raise, got #{r&.rows.inspect}")
  rescue SmartWire::CharDecodeError => e
    check(e.message.match?(/column 1 \((N|T)\)/), "#{q}: the error names the column: #{e.message}")
  end
  begin
    check(conn.query('SELECT 1').rows == [['1']], "#{q}: SELECT 1 on the same connection after the error")
  rescue SmartWire::Error => e
    check(false, "#{q}: the connection is out of step after the decode error: #{e.class}: #{e.message}")
  end
  seen = []
  begin
    conn.each_row(q) { |row| seen << row[0] }
    check(false, "#{q}: each_row must raise")
  rescue SmartWire::CharDecodeError => e
    check(e.sqlstate == '22021', "#{q}: each_row sqlstate 22021")
  end
  check(seen == ['ok'], "#{q}: each_row gave only the rows before the bad row: #{seen.inspect}")
  check(conn.query('SELECT 1').rows == [['1']], "#{q}: SELECT 1 after the each_row error")
end

# ---- 3. coordinator rule: 22021 does not fail the transaction ----------------
conn.query('BEGIN')
begin
  conn.query('TBAD')
  check(false, 'TBAD in a transaction must raise')
rescue SmartWire::CharDecodeError
  nil
end
begin
  check(conn.query('SELECT 1').rows == [['1']], 'the next statement in the transaction runs after 22021')
  conn.query('COMMIT')
  check(fake.seen.last == 'COMMIT', "COMMIT goes out as COMMIT, not ROLLBACK: #{fake.seen.last.inspect}")
rescue SmartWire::Error => e
  check(false, "a 22021 must not fail the transaction: #{e.class}: #{e.message}")
end

# An early break before the bad row: the rest is drained and never decoded.
n = 0
begin
  conn.each_row('LATE') { |_row| n += 1; break if n == 3 }
  check(n == 3, "early break after 3 rows, got #{n}")
rescue SmartWire::Error => e
  check(false, "rows that the caller never fetched must not raise: #{e.class}: #{e.message}")
end
check(conn.query('SELECT 1').rows == [['1']], 'SELECT 1 after the early break')
s = conn.each_row('LATE')
s.first(2)
check(s.closed?, 'first(2) closed the stream')
check(conn.query('SELECT 1').rows == [['1']], 'SELECT 1 after a RowStream early end')
conn.close
fake.close
finish!
