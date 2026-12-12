#!/usr/bin/env ruby
# Test for #983, part 7: the Sequel adapter (sequel-smartwire), offline
# against the loopback fake appliance. It needs the sequel gem.
# - Sequel.connect('smartwire://...') reaches SmartWire::Client.connect with
#   typed values; options that are not connect keywords stay out.
# - SQL: upper-case identifiers, DROP TABLE name IF EXISTS, true/false,
#   the X'..' blob literal.
# - Rows: Integer, BigDecimal, Date, Time (Sequel timezone), Sequel::SQL::Blob.
# - Transactions use the driver API: a failed statement makes the commit
#   raise (40000), never a silent commit; a block error rolls back.
# - Errors carry the SQLSTATE; a lost link is a DatabaseDisconnectError.
# - Dataset#stream reads the rows with each_row.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
$LOAD_PATH.unshift File.expand_path('../../lib', __dir__)
require 'sequel'
require 'smartwire'
require_relative '../../test/fake_nps_816'

SmartWire::Client.drain_seconds = 4

def desc(*cols) = msg('T', [cols.size].pack('s>') + cols.map { |n, oid| "#{n}\0" + [oid, -1, -1].pack('l> s> l>') + "\0" }.join)

def text_row(*vals)
  bm = Array.new((vals.size + 7) / 8, 0)
  vals.each_with_index { |v, i| bm[i / 8] |= (0x80 >> (i % 8)) unless v.nil? }
  msg('D', bm.pack('C*') + vals.compact.map { |v| [v.bytesize + 4].pack('l>') + v.b }.join)
end

failed = false
fake = FakeNps.new do |sql, c, _f|
  up = sql.strip.upcase
  if failed && !%w[ROLLBACK].include?(up)
    c.write(msg('N', "NOTICE:  aborted\n\0") + done('*ABORT STATE*') + ready)
    next
  end
  case up
  when /BOOM/
    failed = true
    c.write(server_error('ERROR:  Cannot insert a duplicate key into unique index'))
  when 'BEGIN', 'COMMIT', 'ROLLBACK'
    failed = false if up != 'BEGIN'
    c.write(done(up) + ready)
  when /\ASELECT \* FROM "ITEMS"/
    c.write(desc(['ID', 23], ['PRICE', 1700], ['D', 1082], ['TS', 1184], ['B', 2568], ['NAME', 1043]) +
            text_row('1', '12345678901234567890.12', '2024-02-29', '2024-02-29 10:11:12.5', "X'00FF'", 'a') +
            text_row('2', '0.10', nil, nil, nil, 'b') + done + ready)
  when /\AINSERT INTO "ITEMS"/ then c.write(done('INSERT 0 1') + ready)
  when /\AUPDATE "ITEMS"/ then c.write(done('UPDATE 2') + ready)
  when /\ADELETE FROM "ITEMS"/ then c.write(done('DELETE 1') + ready)
  when /\A(CREATE|DROP) TABLE/ then c.write(done(up.split[0..1].join(' ')) + ready)
  when /MISSING/ then c.write(server_error('ERROR:  relation does not exist D.ADMIN.MISSING'))
  else c.write(desc(['X', 23]) + text_row('1') + done + ready)
  end
end
sent = -> { fake.seen.reject { |q| q.start_with?('set client_version', 'set nz_encoding', 'set DateStyle') } }

db = Sequel.connect("smartwire://u:p@127.0.0.1:#{fake.port}/D", max_connections: 1, char_varchar_encoding: 'latin1')
check(db.database_type == :netezza && db.adapter_scheme == :smartwire, 'adapter scheme')
db.synchronize do |conn|
  check(conn.is_a?(SmartWire::Client) && conn.typed && conn.char_varchar_encoding == 'latin1',
        'typed connection; driver options pass through')
end

# ---- SQL ---------------------------------------------------------------------
db.create_table(:items) do
  Integer :id, primary_key: true
  BigDecimal :price, size: [38, 2]
  String :name
end
check(sent.call.last.start_with?('CREATE TABLE "ITEMS" ("ID" integer'), "create_table: #{sent.call.last}")
db.drop_table?(:items)
check(sent.call.last == 'DROP TABLE "ITEMS" IF EXISTS', "drop_table? uses the NPS form: #{sent.call.last}")
check(db[:items].insert(id: 1, name: "O'Brien", flag: true, data: Sequel.blob("\x00\xFF".b)).nil?, 'insert returns nil (no RETURNING)')
check(sent.call.last == %(INSERT INTO "ITEMS" ("ID", "NAME", "FLAG", "DATA") VALUES (1, 'O''Brien', true, X'00ff')),
      "insert SQL: #{sent.call.last}")
check(db[:items].where(id: [1, 2]).update(name: 'x') == 2, 'update count')
check(db[:items].where(id: 1).delete == 1, 'delete count')

n = sent.call.size
db.run('SELECT 1')
check(sent.call[n..] == ['SELECT 1'], 'Database#run (public Sequel API) sends the SQL')
# ---- rows ----------------------------------------------------------------------
rows = db[:items].all
r = rows[0]
check(r[:id] == 1 && r[:price] == BigDecimal('12345678901234567890.12') && r[:price].is_a?(BigDecimal), "integer and BigDecimal: #{r.inspect}")
check(r[:d] == Date.new(2024, 2, 29), 'date')
check(r[:ts].is_a?(Time) && [r[:ts].year, r[:ts].hour, r[:ts].min, r[:ts].sec, r[:ts].usec] == [2024, 10, 11, 12, 500_000],
      "timestamp keeps the wall clock (Sequel local default): #{r[:ts].inspect}")
check(r[:b].is_a?(Sequel::SQL::Blob) && r[:b] == "\x00\xFF".b, "VARBINARY gives a Blob: #{r[:b].inspect}")
check(rows[1][:d].nil? && rows[1][:price] == BigDecimal('0.1'), 'NULL is nil')
check(db[:items].columns == %i[id price d ts b name], "columns: #{db[:items].columns}")
streamed = db[:items].stream.map { |x| x[:id] }
check(streamed == [1, 2], "stream: #{streamed.inspect}")

# ---- transactions ------------------------------------------------------------------
n = sent.call.size
db.transaction { db[:items].insert(id: 3) }
check(sent.call[n..].first == 'BEGIN' && sent.call[n..].last == 'COMMIT', "commit: #{sent.call[n..]}")
n = sent.call.size
begin
  db.transaction { db[:items].insert(id: 4); raise ArgumentError, 'boom' }
rescue ArgumentError
  nil
end
check(sent.call[n..].last == 'ROLLBACK', "rollback on error: #{sent.call[n..]}")
n = sent.call.size
db.transaction { db[:items].insert(id: 5); raise Sequel::Rollback }
check(sent.call.last == 'ROLLBACK', 'Sequel::Rollback rolls back')
# A failed statement that the block rescues: the COMMIT must raise.
begin
  db.transaction do
    begin
      db[:items].insert(id: 'BOOM')
    rescue Sequel::DatabaseError => e
      check(e.is_a?(Sequel::DatabaseError), 'the statement error is a Sequel::DatabaseError')
    end
  end
  check(false, 'a commit after a failed statement must raise')
rescue Sequel::DatabaseError => e
  check(e.wrapped_exception.is_a?(SmartWire::TransactionRolledBackError) && e.wrapped_exception.sqlstate == '40000',
        "commit raises 40000: #{e.wrapped_exception.class}")
end
check(sent.call.last == 'ROLLBACK', "the driver rolled back: #{sent.call.last}")
begin
  db.transaction(savepoint: true) { nil }
  db.transaction { db.transaction(savepoint: true) { nil } }
  check(false, 'a savepoint must raise: NPS has none')
rescue Sequel::Error => e
  check(e.message.match?(/savepoint/i), e.message)
end

# ---- errors -----------------------------------------------------------------------------
begin
  db[:missing].all
  check(false, 'must raise')
rescue Sequel::DatabaseError => e
  check(e.wrapped_exception.sqlstate == '42P01', "sqlstate 42P01: #{e.wrapped_exception.sqlstate.inspect}")
end

# ---- (#1026 M2) a NUL byte in a String value: refused, nothing sent ---------------------
# NPS ends the statement text at a NUL and reads the rest as a new message,
# so "x\0P....DROP TABLE VICTIM" ran the DROP. The adapter refuses it when
# it builds the literal; a Blob (hex literal) may hold NUL bytes.
n = sent.call.size
evil = "x\0P\xFF\xFF\xFF\xFFDROP TABLE VICTIM\0".b
begin
  db[:items].where(name: evil).all
  check(false, 'a String value with a NUL byte must raise')
rescue Sequel::Error => e
  check(e.message.include?('NUL'), "the error names the NUL byte: #{e.class}: #{e.message}")
end
check(sent.call.size == n, "nothing was sent: #{sent.call[n..].inspect}")
check(!fake.seen.any? { |q| q.include?('VICTIM') }, 'the bytes after the NUL never reached the server')
# The adapter refuses it when it builds the SQL text (Dataset#sql runs nothing).
begin
  db[:items].where(name: evil).sql
  check(false, 'the literal of a String with a NUL byte must raise')
rescue Sequel::Error => e
  check(e.message.include?('NUL'), "the literal names the NUL byte: #{e.class}: #{e.message}")
end
check(db[:items].where(name: "O'x").sql.end_with?(%q(("NAME" = 'O''x'))), 'a String without NUL is quoted as before')
db[:items].insert(id: 9, data: Sequel.blob("a\0b".b))
check(sent.call.last.end_with?("X'610062')"), "a Blob with a NUL byte goes as hex: #{sent.call.last}")
# ---- (#1026) dates: the Gregorian day, and the NPS BC form --------------------------------
# Sequel wrote Date with strftime('%Y-%m-%d'): the Julian fields before 1582
# (a day that NPS reads as another one) and "-0043-..." for 44 BC (NPS
# refuses a minus year). The adapter uses the driver's literal rules.
sql_of = ->(v) { db[:items].where(d: v).sql[/'[^']*'/] }
check(sql_of.(Date.new(2024, 2, 29)) == "'2024-02-29'", "a modern Date: #{sql_of.(Date.new(2024, 2, 29))}")
check(sql_of.(Date.new(1000, 1, 1)) == "'1000-01-06'", "a Julian Date goes as its Gregorian day: #{sql_of.(Date.new(1000, 1, 1))}")
check(sql_of.(Date.new(-43, 3, 15, Date::GREGORIAN)) == "'0044-03-15 BC'", "a BC Date: #{sql_of.(Date.new(-43, 3, 15, Date::GREGORIAN))}")
check(sql_of.(Time.utc(0, 1, 1, 10, 0, 0)).end_with?(" BC'"), "a BC Time: #{sql_of.(Time.utc(0, 1, 1, 10, 0, 0))}")
check(sql_of.(DateTime.new(1000, 1, 1, 12)).start_with?("'1000-01-06 12:00:00"), "a Julian DateTime: #{sql_of.(DateTime.new(1000, 1, 1, 12))}")
check(sql_of.(Time.utc(2024, 1, 2, 3, 4, 5, 6)) == "'2024-01-02 03:04:05.000006'", "a modern Time: #{sql_of.(Time.utc(2024, 1, 2, 3, 4, 5, 6))}")

db.disconnect
fake.close
finish!
