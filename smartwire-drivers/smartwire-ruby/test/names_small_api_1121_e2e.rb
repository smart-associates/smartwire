#!/usr/bin/env ruby
# frozen_string_literal: true

# Live test of batch B1 (CATALOG-AND-LOAD.md sections 5.1 and 6, and #944):
#  - export_ddl('admin'-style) with a plain lower-case schema exports the
#    upper-case schema; the quoted form finds no schema;
#  - a plain lower-case table name with ß finds the upper-case table;
#  - a render-hardening refusal (a ';' in a column default);
#  - transaction commit and rollback; COMMIT inside the block is refused;
#  - status_message, call_procedure, on_connect, pool stats.
# Test objects ICX_RUBY_B1_* in the current schema, dropped at the end. Small
# statements only (NPS 7.2 restarts when a client closes in a running query).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby names_small_api_1121_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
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

OBJECTS = %w[ICX_RUBY_B1_T ICX_RUBY_B1_STRAßE ICX_RUBY_B1_MIXED].freeze

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  cat = c.catalog
  schema = c.query('SELECT current_schema').rows.first.first
  lower = schema.downcase
  drop = ->(name) { c.do(%(DROP TABLE #{schema}."#{name}")) rescue nil }
  begin
    c.do('DROP VIEW "ICX_RUBY_B1_V"') rescue nil
    OBJECTS.each { |o| drop.call(o) }
    c.do(%(CREATE TABLE "ICX_RUBY_B1_T" (ID INTEGER NOT NULL, NAME VARCHAR(20) DEFAULT 'a' NOT NULL, PRIMARY KEY (ID)) DISTRIBUTE ON (ID)))
    c.do(%(CREATE TABLE "ICX_RUBY_B1_STRAßE" (ID INTEGER) DISTRIBUTE ON RANDOM))
    c.do(%(CREATE TABLE "ICX_RUBY_B1_Mixed" (ID INTEGER) DISTRIBUTE ON RANDOM))
    c.do(%(CREATE VIEW "ICX_RUBY_B1_V" AS SELECT 1 AS A, 'x;y' AS B -- a trailing comment))
    puts "  version #{cat.server_version.join('.')}, identifier_case #{cat.identifier_case}"
    check(cat.identifier_case == 'UPPERCASE', 'the server says UPPERCASE')

    # Names.
    mine = ->(stmts) { stmts.select { |s| s.include?('ICX_RUBY_B1_') } }
    plain = mine.call(cat.export_ddl(lower))
    check(plain.any? { |s| s.start_with?('CREATE TABLE') && s.include?('"ICX_RUBY_B1_T"') }, "export_ddl('#{lower}') exports the schema #{schema} (#{plain.size} statements of the test objects)")
    e = raised(SmartWire::ObjectNotFoundError) { cat.export_ddl(%("#{lower}")) }
    check(e, "export_ddl('\"#{lower}\"') finds no schema (#{e&.message&.slice(0, 60)})")
    check(mine.call(cat.export_ddl(%("#{schema}"))).size == plain.size, 'the quoted upper-case schema gives the same export')
    ss = cat.columns('icx_ruby_b1_straße', schema: lower)
    check(ss.size == 1 && ss.first[:relation] == 'ICX_RUBY_B1_STRAßE', "a plain lower-case name with ß finds the upper-case table (#{ss.map { |r| r[:relation] }.inspect})")
    check(raised(SmartWire::ObjectNotFoundError) { cat.columns('icx_ruby_b1_mixed', schema: lower) }, 'a plain name does not find a mixed-case table')
    check(cat.columns('"ICX_RUBY_B1_Mixed"', schema: lower).size == 1, 'a quoted name finds the mixed-case table')
    check(cat.ddl(:table, 'icx_ruby_b1_t', schema: lower).include?('CREATE TABLE'), 'ddl folds the name')
    check(cat.tables('icx_ruby_b1_%', schema: lower).size == 3, 'a plain lower-case pattern finds the upper-case tables')
    check(cat.query('tables', schema_pattern: lower, table_pattern: 'icx_ruby_b1_%').empty?, 'the generic query does not fold')
    k = cat.keys('icx_ruby_b1_t', schema: lower)
    check(k[:primary_key].size == 1, 'keys folds and finds the primary key')
    check(raised(SmartWire::ObjectNotFoundError) { cat.keys('icx_ruby_b1_nope', schema: lower) }, 'keys of a table that does not exist raises ObjectNotFoundError')
    check(cat.tables(%("ICX_RUBY_B1_Mixed"), schema: lower).size == 1, 'a quoted pattern keeps its case')

    # Render hardening: a column default that holds a ';' outside a literal.
    # (Created through a view text: the default of a real column cannot hold one.)
    vddl = cat.ddl(:view, 'icx_ruby_b1_v', schema: lower)
    check(vddl.include?("'x;y'"), "a view text with a ; in a literal comes back as data (#{vddl.lines.last.strip})")
    check(raised(SmartWire::CatalogError) { cat.send(:check_fragment, 'coldefault', '0; DROP TABLE X', false) }, 'a ; in a fragment is refused')
    check(cat.send(:check_fragment, 'coldefault', "'a;b'", false) == "'a;b'", 'a ; in a literal stays data')
    nested = c.query("SELECT 1 /* a /* b */ c */ + 1").rows
    check(nested == [['2']], "NPS nests block comments, as the scanners count (#{nested.inspect})")

    # Transactions.
    c.do('DELETE FROM "ICX_RUBY_B1_T"')
    c.transaction { |t| t.do(%(INSERT INTO "ICX_RUBY_B1_T" (ID) VALUES (1))) }
    check(c.query('SELECT COUNT(*) FROM "ICX_RUBY_B1_T"').rows == [['1']], 'transaction commits')
    check(c.status_message == 'SELECT', "status_message after a SELECT (#{c.status_message.inspect})")
    raised(RuntimeError) { c.transaction { |t| t.do(%(INSERT INTO "ICX_RUBY_B1_T" (ID) VALUES (2))); raise 'boom' } }
    check(c.query('SELECT COUNT(*) FROM "ICX_RUBY_B1_T"').rows == [['1']], 'transaction rolls back on an exception')
    c.transaction do |t|
      t.do(%(INSERT INTO "ICX_RUBY_B1_T" (ID) VALUES (3)))
      check(t.status_message == 'INSERT 0 1', "status_message after an INSERT (#{t.status_message.inspect})")
      check(raised(SmartWire::Error) { t.commit }, 'commit inside the block is refused')
      check(raised(SmartWire::Error) { t.query('COMMIT') }, 'COMMIT text inside the block is refused')
    end
    check(c.query('SELECT COUNT(*) FROM "ICX_RUBY_B1_T"').rows == [['2']], 'the block committed at its end')
    raised(SmartWire::Error) { c.transaction { |t| t.do('SELECT 1/0') } }
    check(!c.in_transaction?, 'a failed statement in the block rolls back')
    e = raised(SmartWire::TransactionRolledBackError) { c.transaction { |t| (t.do('SELECT 1/0') rescue nil); :done } }
    check(e, 'a rescued failure makes the end of the block raise TransactionRolledBackError')

    # on_connect and pool stats.
    seen = nil
    c2 = SmartWire::Client.connect(host: host, database: db, user: user, password: password,
                                   on_connect: ->(x) { seen = x.query('SELECT 7').rows })
    check(seen == [['7']] && !c2.session_changed?, 'on_connect ran a statement after the login')
    c2.close
    check(raised(RuntimeError) { SmartWire::Client.connect(host: host, database: db, user: user, password: password, on_connect: ->(_x) { raise 'stop' }) }, 'a failing on_connect raises')
    pool = SmartWire::Pool.new(size: 1, host: host, database: db, user: user, password: password)
    pool.with { |l| l.query('SELECT 1') }
    st = pool.stats
    check(st[:open] == 1 && st[:idle] == 1 && st[:waits] == 0 && st[:timeouts] == 0 && st[:closed] == false, "pool stats (#{st})")
    pool.close
  ensure
    c.rollback if c.in_transaction?
    c.do('DROP VIEW "ICX_RUBY_B1_V"') rescue nil
    OBJECTS.each { |o| drop.call(o) }
    drop.call('ICX_RUBY_B1_Mixed')
    left = cat.tables('icx_ruby_b1_%', schema: lower)
    check(left.empty?, "no test object is left (#{left.map { |r| r[:tablename] }.inspect})")
    c.close
  end
end

puts $failures.zero? ? 'ALL OK' : "#{$failures} FAILED"
exit($failures.zero? ? 0 : 1)
