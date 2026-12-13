#!/usr/bin/env ruby
# frozen_string_literal: true

# Live test of the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5):
# table_sizes, sessions, running_queries, query_history, users, groups,
# group_members, functions, aggregates, objects, plain_views, external_table,
# the DDL of an external table, and export_ddl of a test schema.
# Test objects ICX_RUBY_* in the current schema (the test user cannot create
# a schema). All are dropped at the end. The export check keeps only the
# statements of these objects, because other objects can share the schema. Small statements only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby catalog_ext_e2e.rb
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

def creates(s) = [
  "CREATE SEQUENCE #{s}.ICX_RUBY_SEQ AS INTEGER START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE",
  "CREATE TABLE #{s}.ICX_RUBY_T (ID INTEGER NOT NULL, NAME VARCHAR(20), D DATE) DISTRIBUTE ON (ID)",
  "CREATE EXTERNAL TABLE #{s}.ICX_RUBY_X (ID INTEGER, NAME VARCHAR(20), D DATE) USING " \
  "(DATAOBJECT('/tmp/icx_ruby_x.csv') DELIMITER ';' NULLVALUE 'NA' SKIPROWS 1 MAXERRORS 5 " \
  "REQUIREQUOTES TRUE QUOTEDVALUE DOUBLE ESCAPECHAR '\\' ENCODING 'internal' DATESTYLE 'DMY' " \
  "BOOLSTYLE 'TRUE_FALSE' Y2BASE 2000 FILLRECORD TRUE)",
  "CREATE VIEW #{s}.ICX_RUBY_V AS SELECT ID, NAME FROM #{s}.ICX_RUBY_T WHERE ID > 0",
  "CREATE SYNONYM #{s}.ICX_RUBY_SYN FOR #{s}.ICX_RUBY_T"
]

def drops(s) = ["DROP SYNONYM #{s}.ICX_RUBY_SYN", "DROP VIEW #{s}.ICX_RUBY_V", "DROP TABLE #{s}.ICX_RUBY_X",
        "DROP TABLE #{s}.ICX_RUBY_T", "DROP SEQUENCE #{s}.ICX_RUBY_SEQ"].freeze

def drop_all(c, s) = drops(s).each { |sql| c.do(sql) rescue nil }

def raised(klass)
  yield
  nil
rescue klass => e
  e
end

# Other test runs share the schema and drop their objects at any time. An
# export that stops on a vanished object of another run is correct, so retry
# it; an error about one of our own objects is a real failure.
def export(cat, schema, **opts)
  tries = 0
  begin
    cat.export_ddl(schema, **opts)
  rescue SmartWire::ObjectNotFoundError => e
    raise if e.message.include?('ICX_RUBY_') || (tries += 1) > 4

    retry
  end
end

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  cat = c.catalog
  database, schema = c.query('SELECT current_catalog, current_schema').rows.first
  begin
    drop_all(c, schema)
    creates(schema).each { |sql| c.do(sql) }
    puts "  version #{cat.server_version.join('.')}"

    ts = cat.table_sizes('ICX_RUBY%', schema: schema)
    check(ts.map { |r| r[:tablename] }.sort == %w[ICX_RUBY_T ICX_RUBY_X], "table_sizes lists the table and the external table (#{ts.map { |r| r[:tablename] }.inspect})")
    check(cat.sessions.is_a?(Array) && cat.sessions.any? { |r| r[:username].to_s.casecmp?(user) }, 'sessions shows the own session')
    check(cat.running_queries.is_a?(Array), 'running_queries gives an Array')
    check(cat.query_history.is_a?(Array), 'query_history gives an Array')
    check(cat.users(user).map { |r| r[:username].downcase } == [user.downcase], 'users gives the own user')
    check(cat.groups.is_a?(Array), 'groups gives an Array')
    check(cat.group_members.is_a?(Array), 'group_members gives an Array')
    check(cat.functions.is_a?(Array) && cat.aggregates.is_a?(Array), 'functions and aggregates give an Array')
    check(cat.functions('%', include_system: true).size > cat.functions('%').size, 'include_system lists the built-in functions')
    ob = cat.objects('ICX_RUBY%', schema: schema)
    check((%w[ICX_RUBY_SEQ ICX_RUBY_T ICX_RUBY_V ICX_RUBY_X] - ob.map { |r| r[:objname] }).empty?, "objects finds the test objects (#{ob.map { |r| r[:objname] }.inspect})")
    check(cat.plain_views('ICX_RUBY%', schema: schema).map { |r| r[:viewname] } == ['ICX_RUBY_V'], 'plain_views lists the view')
    ex = cat.external_table('ICX_RUBY_X', schema: schema)
    check(ex.size == 1 && ex[0][:dataobject] == '/tmp/icx_ruby_x.csv', 'external_table gives the DATAOBJECT')
    check(raised(SmartWire::ObjectNotFoundError) { cat.external_table('ICX_RUBY_NONE', schema: schema) }, 'external_table of a missing table raises ObjectNotFoundError')

    ddl = cat.ddl(:external_table, 'ICX_RUBY_X', schema: schema)
    puts ddl.lines.map { |l| "    | #{l}" }
    check(ddl.include?("DATAOBJECT ('/tmp/icx_ruby_x.csv')") || ddl.include?("DATAOBJECT('/tmp/icx_ruby_x.csv')"), 'the external DDL holds DATAOBJECT')

    mine = ->(list) { list.select { |t| t.include?('ICX_RUBY_') } }
    stmts = mine.call(export(cat, schema, database: database))
    kinds = stmts.map { |t| t[/\ACREATE (SEQUENCE|EXTERNAL TABLE|TABLE|OR REPLACE VIEW|VIEW|SYNONYM)/, 1] }
    check(kinds.map { |k| k.sub('OR REPLACE ', '') } == ['SEQUENCE', 'TABLE', 'EXTERNAL TABLE', 'VIEW', 'SYNONYM'], "export_ddl gives the kinds in the order of the file (#{kinds.inspect})")
    filtered = mine.call(export(cat, schema, database: database, objects: %w[TABLE view]))
    check(filtered.size == 2 && filtered[0].start_with?('CREATE TABLE') && filtered[1].include?('VIEW'), 'export_ddl with an objects filter')
    check(raised(SmartWire::ObjectNotFoundError) { cat.export_ddl(schema.downcase) }, 'export_ddl of a schema in the wrong case raises ObjectNotFoundError')
    check(raised(SmartWire::CatalogError) { cat.export_ddl(schema, objects: []) }, 'export_ddl with an empty filter raises')

    # Round trip: drop the objects, run the exported DDL, export again.
    drop_all(c, schema)
    check(mine.call(export(cat, schema, database: database)).empty?, 'the dropped objects are gone from the export')
    stmts.each { |t| c.do(t) }
    check(mine.call(export(cat, schema, database: database)) == stmts, 'the exported DDL runs, and the export gives the same DDL again')
  ensure
    drop_all(c, schema)
    c.close
  end
end
puts $failures.zero? ? 'ALL OK' : "#{$failures} FAILED"
exit($failures.zero? ? 0 : 1)
