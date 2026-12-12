#!/usr/bin/env ruby
# Live #1017: the catalog API and the DDL reconstruction on real appliances.
# On each appliance:
# 1. Create the test objects I1017_* (two tables with keys, a table with a
#    quoted name, a view, a procedure, a synonym, a sequence).
# 2. Read them through every reader of client.catalog.
# 3. Reconstruct the DDL of each object, drop the objects, run the DDL, and
#    compare the catalog rows before and after (the object ids differ).
# 4. A name that does not exist raises CatalogError, never an empty answer.
# 5. A pool lease reads the catalog, and refuses after the checkin.
# All objects are dropped at the end. Small statements only.
# SMARTWIRE_CATALOG_DUMP=<file>: write the built SQL, the rows and the DDL as
# JSON (one file per appliance: <file>.<n>), for a compare with the
# reference reader packaging/catalog_queries.py.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby catalog_1017_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'json'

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

QUOTED = 'I1017 Mixed-Case'
CREATE = [
  'CREATE TABLE I1017_P (ID INTEGER NOT NULL, CODE VARCHAR(10) NOT NULL, ' \
  'CONSTRAINT I1017_P_PK PRIMARY KEY (ID), CONSTRAINT I1017_P_UK UNIQUE (CODE)) DISTRIBUTE ON (ID)',
  "CREATE TABLE I1017_T (ID INTEGER NOT NULL, CUST VARCHAR(20) DEFAULT 'x', AMT NUMERIC(12,3) DEFAULT 0, " \
  'N NVARCHAR(30), TS TIMESTAMP DEFAULT NOW(), PID INTEGER, CONSTRAINT I1017_T_PK PRIMARY KEY (ID), ' \
  'CONSTRAINT I1017_T_FK FOREIGN KEY (PID) REFERENCES I1017_P (ID)) DISTRIBUTE ON (CUST, ID) ORGANIZE ON (AMT)',
  "COMMENT ON TABLE I1017_T IS 'the owner''s test table'",
  "COMMENT ON COLUMN I1017_T.CUST IS 'customer'",
  %(CREATE TABLE "#{QUOTED}" ("a b" INTEGER, "C" VARCHAR(5)) DISTRIBUTE ON RANDOM),
  'CREATE VIEW I1017_V AS SELECT ID, CUST FROM I1017_T WHERE AMT > 0',
  "COMMENT ON VIEW I1017_V IS 'a view'",
  "CREATE PROCEDURE I1017_PROC(INTEGER, VARCHAR(20)) RETURNS INTEGER LANGUAGE NZPLSQL AS BEGIN_PROC\n" \
  "BEGIN\n  RETURN $1;\nEND;\nEND_PROC",
  'CREATE SYNONYM I1017_S FOR I1017_T',
  'CREATE SEQUENCE I1017_SEQ AS INTEGER START WITH 5 INCREMENT BY 2 MINVALUE 1 MAXVALUE 1000 NO CYCLE'
].freeze
DROP = ['DROP SYNONYM I1017_S', 'DROP SEQUENCE I1017_SEQ', 'DROP PROCEDURE I1017_PROC(INTEGER, VARCHAR(20))',
        'DROP VIEW I1017_V', 'DROP TABLE I1017_T', 'DROP TABLE I1017_P', %(DROP TABLE "#{QUOTED}")].freeze
PROC_ARGS = '(INTEGER, CHARACTER VARYING(20))'
# The columns that a new object gets new. PROCEDURESIGNATURE keeps the name
# as the CREATE wrote it: the reconstructed DDL quotes the name, so NPS then
# stores "P"(INTEGER) and not P(INTEGER) (see the catalog file notes).
VOLATILE = %i[objid proceduresignature].freeze

def drop_all(c) = DROP.each { |sql| c.do(sql) rescue nil }
def strip(rows) = rows.map { |r| r.reject { |k, _| VOLATILE.include?(k) } }

# The catalog rows that describe the test objects.
def snapshot(cat, schema, database)
  like = 'I1017%'
  {
    tables: strip(cat.tables(like, schema: schema)),
    views: strip(cat.views(like, schema: schema)),
    procedures: strip(cat.procedures(like, schema: schema)),
    synonyms: strip(cat.synonyms(like, schema: schema)),
    sequences: strip(cat.sequences(like, schema: schema)),
    columns_t: cat.columns('I1017_T', schema: schema),
    columns_p: cat.columns('I1017_P', schema: schema),
    columns_q: cat.columns(QUOTED, schema: schema),
    columns_v: cat.columns('I1017_V', schema: schema),
    keys_t: cat.keys('I1017_T', schema: schema),
    keys_p: cat.keys('I1017_P', schema: schema),
    dist_t: cat.query('distribution_columns', schema: schema, relation: 'I1017_T'),
    org_t: cat.query('organize_columns', schema: schema, relation: 'I1017_T'),
    view: cat.query('view', schema: schema, view: 'I1017_V'),
    proc: strip(cat.query('procedure_definition', schema: schema, procedure: 'I1017_PROC', arguments: PROC_ARGS)),
    seq: cat.query('sequence_attributes', database: database, schema: schema, sequence: 'I1017_SEQ')
            .map { |r| r.reject { |k, _| %i[last_value is_called cache_value].include?(k) } }
  }
end

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  cat = c.catalog
  database, schema = c.query('SELECT current_catalog, current_schema').rows.first
  begin
    drop_all(c)
    CREATE.each { |sql| c.do(sql) }

    check(cat.server_version.is_a?(Array) && cat.server_version.first >= 7, "server_version #{cat.server_version.join('.')}")
    check(cat.databases.any? { |r| r[:database] == database }, 'databases lists the current database')
    check(cat.databases(database).size == 1, 'databases(pattern) gives one database')
    check(cat.schemas.any? { |r| r[:schema] == schema }, 'schemas lists the current schema')
    names = cat.tables('I1017%', schema: schema).map { |r| r[:tablename] }
    check(names == ['I1017 Mixed-Case', 'I1017_P', 'I1017_T'], "tables lists the three tables (#{names.inspect})")
    exact = cat.tables(SmartWire::Catalog.like_exact('I1017_T'), schema: schema).map { |r| r[:tablename] }
    check(exact == ['I1017_T'], "like_exact matches the name as such (#{exact.inspect})")
    check(cat.views('I1017%', schema: schema).map { |r| r[:viewname] } == ['I1017_V'], 'views lists the view')
    cols = cat.columns('I1017_T', schema: schema)
    check(cols.map { |r| r[:attname] } == %w[ID CUST AMT N TS PID], "columns in order (#{cols.map { |r| r[:attname] }.inspect})")
    check(cols[1][:format_type] == 'CHARACTER VARYING(20)' && cols[1][:description] == 'customer', 'columns gives type and comment')
    procs = cat.procedures('I1017%', schema: schema)
    check(procs.size == 1 && procs[0][:arguments] == PROC_ARGS, "procedures gives the overload (#{procs.map { |r| r[:arguments] }.inspect})")
    syn = cat.synonyms('I1017%', schema: schema)
    check(syn.size == 1 && syn[0][:refobjname] == 'I1017_T', 'synonyms gives the target')
    check(cat.sequences('I1017%', schema: schema).map { |r| r[:seqname] } == ['I1017_SEQ'], 'sequences lists the sequence')
    k = cat.keys('I1017_T', schema: schema)
    check(k[:primary_key].map { |r| r[:attname] } == ['ID'], 'keys: the primary key')
    check(k[:foreign_keys].map { |r| [r[:attname], r[:pkrelation], r[:pkattname]] } == [%w[PID I1017_P ID]], 'keys: the foreign key')
    kp = cat.keys('I1017_P', schema: schema)
    check(kp[:unique_keys].map { |r| r[:attname] } == ['CODE'], 'keys: the unique key')
    check(kp[:referencing_keys].map { |r| r[:relation] } == ['I1017_T'], 'keys: the key that refers to the table')
    check(cat.tables('I1017_T', schema: schema, database: database).size == 1, 'a database name reads <database>..view')

    # A name that does not exist is an error, never an empty answer.
    [-> { cat.columns('I1017_NOPE', schema: schema) }, -> { cat.keys('I1017_NOPE', schema: schema) },
     -> { cat.ddl(:table, 'I1017_NOPE', schema: schema) }, -> { cat.ddl(:view, 'I1017_T', schema: schema) },
     -> { cat.ddl(:sequence, 'I1017_NOPE', schema: schema, database: database) }].each_with_index do |call, i|
      e = (call.call rescue $!)
      check(e.is_a?(SmartWire::Error), "missing object #{i + 1} raises (#{e.class}: #{e.message.to_s[0, 70]})")
    end
    check(c.query('SELECT 1').rows == [['1']], 'the connection works after the errors')

    # Reconstruct, drop, run the DDL, compare.
    before = snapshot(cat, schema, database)
    ddl = {
      'I1017_P' => cat.ddl_statements(:table, 'I1017_P', schema: schema),
      'I1017_T' => cat.ddl_statements(:table, 'I1017_T', schema: schema),
      QUOTED => cat.ddl_statements(:table, QUOTED, schema: schema),
      'I1017_V' => cat.ddl_statements(:view, 'I1017_V', schema: schema),
      'I1017_PROC' => cat.ddl_statements(:procedure, 'I1017_PROC', schema: schema, arguments: PROC_ARGS),
      'I1017_S' => cat.ddl_statements(:synonym, 'I1017_S', schema: schema),
      'I1017_SEQ' => cat.ddl_statements(:sequence, 'I1017_SEQ', schema: schema, database: database)
    }
    check(ddl['I1017_T'].first.include?('DISTRIBUTE ON ("CUST", "ID")') && ddl['I1017_T'].first.include?('ORGANIZE ON ("AMT")'),
          'the table DDL has DISTRIBUTE ON and ORGANIZE ON')
    check(ddl[QUOTED].first.include?('DISTRIBUTE ON RANDOM') && ddl[QUOTED].first.include?('"a b"'), 'the quoted table keeps its names')
    check(cat.ddl(:table, 'I1017_T', schema: schema) == ddl['I1017_T'].join("\n"), 'ddl is the statements joined')
    if (dump = ENV['SMARTWIRE_CATALOG_DUMP'])
      built = cat.query_keys.to_h do |key|
        row = cat.send(:query_row, key)
        given = { 'database' => database, 'schema' => schema, 'relation' => 'I1017_T', 'view' => 'I1017_V',
                  'procedure' => 'I1017_PROC', 'arguments' => PROC_ARGS, 'synonym' => 'I1017_S',
                  'sequence' => 'I1017_SEQ' }.select { |name, _| row['params'].any? { |p| p['name'] == name } }
        [key, { params: given, built: cat.send(:build, row, given) }]
      end
      File.write("#{dump}.#{n + 1}", JSON.pretty_generate(version: cat.server_version.join('.'), schema: schema,
                                                           database: database, built: built, before: before, ddl: ddl))
    end
    drop_all(c)
    check(cat.tables('I1017%', schema: schema).empty?, 'the objects are dropped (an empty list is a valid answer here)')
    order = ['I1017_P', 'I1017_T', QUOTED, 'I1017_V', 'I1017_PROC', 'I1017_S', 'I1017_SEQ']
    ran = order.all? do |name|
      ddl[name].all? do |stmt|
        c.do(stmt)
        true
      rescue SmartWire::Error => e
        puts "  FAIL the DDL of #{name} does not run: #{e.message.strip[0, 120]}\n#{stmt}"
        false
      end
    end
    check(ran, 'every reconstructed statement runs')
    after = snapshot(cat, schema, database)
    before.each_key do |part|
      check(before[part] == after[part], "the catalog rows are the same after the round trip: #{part}" +
            (before[part] == after[part] ? '' : "\n    before #{before[part].inspect}\n    after  #{after[part].inspect}"))
    end

    # A pool lease reads the catalog, and refuses after the checkin.
    pool = SmartWire::Pool.new(size: 1, host: host, database: db, user: user, password: password)
    kept = nil
    pool.with do |lease|
      kept = lease.catalog
      check(kept.tables('I1017_T', schema: schema).size == 1, 'a pool lease reads the catalog')
    end
    e = (kept.tables('I1017_T', schema: schema) rescue $!)
    check(e.is_a?(SmartWire::Error) && e.message.include?('checked in'), "the catalog of a lease refuses after the checkin (#{e.class})")
    pool.close
  ensure
    drop_all(c)
    left = (c.catalog.tables('I1017%', schema: schema).size rescue -1)
    check(left.zero?, "the test objects are dropped at the end (#{left} left)")
    c.close
  end
end

puts($failures.zero? ? 'ALL OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
