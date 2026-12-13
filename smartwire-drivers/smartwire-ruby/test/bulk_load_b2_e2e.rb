#!/usr/bin/env ruby
# frozen_string_literal: true

# Live test of batch B2: the bulk load (CATALOG-AND-LOAD.md section 7.4).
# For each appliance:
#  1. 3 rows of every kind into a new table, read back;
#  2. an existing table with VARCHAR and NVARCHAR columns: NULL, the empty
#     string, backslash, delimiter, CR, LF and the NULL-marker text load
#     back exactly;
#  3. a CSV file with a header into a new table;
#  4. one bad row fails with max_errors=0 (nothing loaded, connection still
#     usable) and is counted with max_errors=1;
#  5. the rollback case: a load in the caller's transaction that rolls back
#     leaves nothing, and a failed load in its own transaction leaves no
#     table that it created;
#  6. a plain lower-case table name with a sharp s loads into the
#     upper-case table;
#  7. a load through a pool lease.
# Test objects ICX_RUBY_B2_* in the current schema, dropped at the end, and
# the test checks that none are left. Tiny loads only (NPS 7.2 restarts when
# a client closes in a running query).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby bulk_load_b2_e2e.rb
# SMARTWIRE_TEST_LOCAL_DATA_DIR=<folder> (optional) runs every load with
# local_data_dir set to that folder.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'bigdecimal'
require 'date'
require 'tmpdir'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
ldd = ENV['SMARTWIRE_TEST_LOCAL_DATA_DIR']
extra = ldd ? { local_data_dir: ldd } : {}
if hosts.empty? || user.nil? || password.nil? || db.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB'
  exit 2
end

$failures = 0
def check(cond, msg)
  if cond
    puts "  ok   #{msg}"
  else
    $failures += 1
    puts "  FAIL #{msg}"
  end
end

def raised(klass)
  yield
  nil
rescue klass => e
  e
end

OBJECTS = %w[ICX_RUBY_B2_KINDS ICX_RUBY_B2_TEXT ICX_RUBY_B2_CSV ICX_RUBY_B2_BAD ICX_RUBY_B2_TX
             ICX_RUBY_B2_OWN ICX_RUBY_B2_STRAßE ICX_RUBY_B2_POOL].freeze

def left_over(c)
  c.query("SELECT tablename FROM _v_table WHERE tablename LIKE 'ICX\\_RUBY\\_B2\\_%' ESCAPE '\\'").rows.flatten
end

def connection_works(c)
  c.query('SELECT 1').rows == [['1']]
rescue SmartWire::Error
  false
end

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password, **extra)
  puts "  local_data_dir set" if ldd
  version = c.query('SELECT version()').rows.first.first[/Release (\d+\.\d+)/, 1]
  schema = c.query('SELECT current_schema').rows.first.first
  drop = ->(name) { c.do(%(DROP TABLE #{schema}."#{name}" IF EXISTS)) rescue nil }
  begin
    OBJECTS.each { |o| drop.call(o) }
    puts "  NPS #{version}, identifier_case #{c.catalog.identifier_case}"

    # 1. Every kind, 3 rows, new table.
    t = Time.utc(2024, 1, 2, 3, 4, 5, 123_456)
    rows = [
      [true, 1, BigDecimal('1.25'), 1.5, Date.new(2024, 1, 2), t, SmartWire::Blob.new("\x01\x02".b), 'one'],
      [false, -9_000_000_000, BigDecimal('-0.01'), -2.25e-3, Date.new(1, 1, 1, Date::GREGORIAN), Time.utc(1999, 12, 31, 23, 59, 59), SmartWire::Blob.new('|\\'.b), 'Grüße'],
      [nil, nil, nil, nil, nil, nil, nil, nil]
    ]
    res = c.load_rows('icx_ruby_b2_kinds', rows, columns: %w[b i d f dt ts bin s])
    check(res.inserted == 3 && res.sent == 3 && res.rejected.zero? && res.created, "kinds: 3 rows into a new table (#{res})")
    types = c.query("SELECT attname, format_type FROM _v_relation_column WHERE name = 'ICX_RUBY_B2_KINDS' ORDER BY attnum").rows
    puts "  types #{types.map { |a, f| "#{a} #{f}" }.join(', ')}"
    back = c.query('SELECT b, i, d, f, dt, ts, bin, s FROM icx_ruby_b2_kinds ORDER BY i NULLS LAST').rows
    back.each { |r| r[6] = r[6]&.b&.unpack1('H*')&.upcase }
    check(back[0][0..1] == %w[false -9000000000] && back[0][2] == '-0.01' && back[0][4] == '0001-01-01' &&
          back[0][5] == '1999-12-31 23:59:59' && back[0][6] == '7C5C' && back[0][7] == 'Grüße',
          "kinds: row 2 reads back (#{back[0].inspect})")
    check(back[1][0..1] == %w[true 1] && back[1][2] == '1.25' && back[1][3].to_f == 1.5 && back[1][4] == '2024-01-02' &&
          back[1][5] == '2024-01-02 03:04:05.123456' && back[1][6] == '0102' && back[1][7] == 'one',
          "kinds: row 1 reads back (#{back[1].inspect})")
    check(back[2].all?(&:nil?), 'kinds: the NULL row reads back as NULL')
    check(back[0][3].to_f == -2.25e-3, "kinds: the float reads back equal (#{back[0][3]})")

    # 2. Existing table with VARCHAR and NVARCHAR: the hard texts.
    c.do('CREATE TABLE icx_ruby_b2_text (k INTEGER, v VARCHAR(40), nv NVARCHAR(40)) DISTRIBUTE ON RANDOM')
    hard = [nil, '', 'back\\slash', 'a|b', "cr\rx", "lf\nx", '\\N', 'Grüße €']
    trows = hard.each_with_index.map { |s, i| [i, s, s.nil? ? nil : "#{s} Ωμέγα 日本"] }
    res = c.load_rows('icx_ruby_b2_text', trows, columns: %w[k v nv], create: 'never')
    check(res.inserted == hard.size && !res.created, "text: #{hard.size} rows into the existing table (#{res})")
    got = c.query('SELECT k, v, nv FROM icx_ruby_b2_text ORDER BY k').rows
    check(got == trows.map { |k, v, nv| [k.to_s, v, nv] }, 'text: NULL, empty, backslash, delimiter, CR, LF, \\N and LATIN9 load back exactly')
    got.each_with_index do |(_k, v, nv), i|
      next if v == trows[i][1] && nv == trows[i][2]

      puts "    row #{i}: got #{v.inspect} / #{nv.inspect}"
    end

    # 3. CSV with a header, into a new table.
    Dir.mktmpdir('icx_ruby_b2_csv') do |dir|
      path = File.join(dir, 'orders.csv')
      File.binwrite(path, "id,name,amount\r\n1,first,9.50\r\n2,\"b,c\",\r\n3,\"\",0.25\r\n")
      res = c.load_csv('icx_ruby_b2_csv', path)
      check(res.inserted == 3 && res.created, "csv: 3 records with a header (#{res})")
      got = c.query('SELECT id, name, amount FROM icx_ruby_b2_csv ORDER BY id').rows
      check(got == [%w[1 first 9.50], ['2', 'b,c', nil], ['3', '', '0.25']], "csv: values, NULL and the empty string (#{got.inspect})")
    end

    # 4. A bad row: max_errors 0 fails and loads nothing; max_errors 1 counts it.
    c.do('CREATE TABLE icx_ruby_b2_bad (id INTEGER, v VARCHAR(5)) DISTRIBUTE ON RANDOM')
    bad = [[1, 'ok'], [2, 'too long for five'], [3, 'ok3']]
    e = raised(SmartWire::BadRowsError) { c.load_rows('icx_ruby_b2_bad', bad, columns: %w[id v], create: 'never') }
    check(e && e.bad_rows.size == 1 && e.bad_rows.first[:row] == 2 && e.bad_rows.first[:column] == 'V',
          "bad: max_errors 0 raises BadRowsError for row 2 (#{e&.message})")
    check(e && !e.message.include?('too long'), 'bad: the error text holds no row value')
    check(connection_works(c), 'bad: the connection works after the parser abort')
    check(c.query('SELECT count(*) FROM icx_ruby_b2_bad').rows == [['0']], 'bad: nothing is loaded')
    res = c.load_rows('icx_ruby_b2_bad', bad, columns: %w[id v], create: 'never', max_errors: 1)
    check(res.inserted == 2 && res.rejected == 1 && res.bad_rows.size == 1 && res.bad_rows.first[:row] == 2,
          "bad: max_errors 1 inserts 2 and counts 1 (#{res})")
    check(c.query('SELECT count(*) FROM icx_ruby_b2_bad').rows == [['2']], 'bad: 2 rows are in the table')

    # 5. Rollback: in the caller's transaction, and the own transaction.
    c.do('CREATE TABLE icx_ruby_b2_tx (id INTEGER) DISTRIBUTE ON RANDOM')
    e = raised(RuntimeError) do
      c.transaction do |tx|
        r = tx.load_rows('icx_ruby_b2_tx', [[1], [2]], columns: %w[id], create: 'never')
        check(r.inserted == 2, 'tx: the load inside the transaction inserts 2')
        check(tx.in_transaction?, 'tx: the load did not commit the caller transaction')
        raise 'roll back'
      end
    end
    check(e && c.query('SELECT count(*) FROM icx_ruby_b2_tx').rows == [['0']], 'tx: the rollback removes the loaded rows')
    e = raised(SmartWire::BadRowsError) { c.load_rows('icx_ruby_b2_own', [['x'], ['abcdef' * 50]], columns: [%w[v VARCHAR(5)]]) }
    check(e, 'own: a new table with a bad row fails')
    check(!left_over(c).include?('ICX_RUBY_B2_OWN'), 'own: the table that the failed load created does not stay')

    # 6. A plain lower-case name with a sharp s loads into the upper-case table.
    c.do(%(CREATE TABLE "ICX_RUBY_B2_STRAßE" (ID INTEGER) DISTRIBUTE ON RANDOM))
    res = c.load_rows('icx_ruby_b2_straße', [[7]], columns: %w[id], create: 'never')
    check(res.inserted == 1 && c.query(%(SELECT id FROM "ICX_RUBY_B2_STRAßE")).rows == [['7']],
          "sharp s: icx_ruby_b2_straße loads ICX_RUBY_B2_STRAßE (#{res.table})")

    # 7. A pool lease.
    pool = SmartWire::Pool.new(size: 1, host: host, database: db, user: user, password: password, **extra)
    begin
      pool.with do |lease|
        r = lease.load_rows('icx_ruby_b2_pool', [[1, 'a']], columns: %w[id v])
        check(r.inserted == 1 && r.created, "pool: a lease loads (#{r})")
      end
    ensure
      pool.close
    end
    check(connection_works(c), 'the connection works at the end')
  rescue StandardError => e
    $failures += 1
    puts "  FAIL #{e.class}: #{e.message.lines.first&.chomp}"
    puts e.backtrace.first(5).map { |l| "    #{l}" }
  ensure
    OBJECTS.each { |o| drop.call(o) }
    left = left_over(c)
    check(left.empty?, "no ICX_RUBY_B2 object is left (#{left.inspect})")
    c.close
  end
end

puts $failures.zero? ? 'ALL OK' : "#{$failures} FAILED"
exit($failures.zero? ? 0 : 1)
