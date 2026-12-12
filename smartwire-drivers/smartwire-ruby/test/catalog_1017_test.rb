#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for #1017: the catalog API and the DDL reconstruction.
# catalog_fixture_1017.json holds the catalog answers of a live NPS 11.2 for
# the test objects of catalog_1017_e2e.rb (recorded through the driver; the
# database and the user have neutral names), and the results that the
# driver gave. The reference reader packaging/catalog_queries.py gave the
# same SQL and the same DDL for these rows.
# 1  The shipped catalog file is a byte-equal copy of the shared file.
# 2  Replay: every reader and every DDL kind gives the recorded result.
# 3  A failed read raises; no row of a 'not_found' query raises; no row of an
#    'empty' query is an empty list.
# 4  Parameters: unknown, missing, empty identifier, a bad integer, nil.
# 5  Identifiers are quoted; values go as bound parameters, never as text.
# 6  The answer must have the columns of the catalog row.
# 7  Rows are data: a new row, a new key and an inactive row change the
#    behaviour with no code change.
# 8  DDL rules: a guard refuses, two object rows refuse, DEFAULT 0 stays,
#    VARARGS, typed values.
# 9  all_databases: the cross-database view, and the fall back per database.
# 10 A pool lease reads the catalog and refuses after the checkin.
# 11 A catalog file that cannot be read raises.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'json'
require 'tmpdir'
require_relative 'fake_nps_816'

Cat = SmartWire::Catalog
FIX = JSON.parse(File.read(File.expand_path('catalog_fixture_1017.json', __dir__)))
SCHEMA = FIX['schema']
DB = FIX['database']
PROC_ARGS = '(INTEGER, CHARACTER VARYING(20))'
QUOTED = 'I1017 Mixed-Case'

def result(columns, rows)
  r = SmartWire::Result.new
  r.mark_row_set!
  columns.each { |name, oid| r.columns << SmartWire::Column.new(name, oid || 25) }
  rows.each { |row| r.rows << row }
  r
end

# A connection that answers from a table of [sql, values] => answer. An
# unknown statement raises, as a server does: it never gives an empty answer.
class FakeConn
  attr_reader :sent

  def initialize(answers = {}, &blk)
    @answers = answers
    @blk = blk
    @sent = []
  end

  def query(sql) = query_params(sql, [])

  def query_params(sql, values)
    @sent << [sql, values]
    a = @blk ? @blk.call(sql, values) : @answers[[sql, values]]
    raise SmartWire::Error, "ERROR:  the fake has no answer for #{sql} #{values.inspect}" if a.nil?
    raise a if a.is_a?(Exception)

    a
  end
end

def sym(rows) = rows.map { |r| r.transform_keys(&:to_sym) }
def raises(klass = SmartWire::CatalogError, part = nil)
  yield
  nil
rescue StandardError => e
  e.is_a?(klass) && (part.nil? || e.message.include?(part)) ? e : nil
end

# ---- 1 -----------------------------------------------------------------------
master = File.expand_path('../../catalog-queries.json', __dir__)
check(File.binread(Cat::FILE) == File.binread(master), 'the shipped catalog file equals the shared file')

# ---- 2 -----------------------------------------------------------------------
replay = FIX['log'].to_h { |q| [[q['sql'], q['values']], result(q['columns'], q['rows'])] }
conn = FakeConn.new(replay)
cat = Cat.new(conn)
calls = FIX['calls']
check(cat.server_version == calls['server_version'], "server_version #{cat.server_version.inspect}")
{
  'databases' => -> { cat.databases(DB) }, 'schemas' => -> { cat.schemas(SCHEMA) },
  'tables' => -> { cat.tables('I1017%', schema: SCHEMA) }, 'views' => -> { cat.views('I1017%', schema: SCHEMA) },
  'columns' => -> { cat.columns('I1017_T', schema: SCHEMA) },
  'procedures' => -> { cat.procedures('I1017%', schema: SCHEMA) },
  'synonyms' => -> { cat.synonyms('I1017%', schema: SCHEMA) },
  'sequences' => -> { cat.sequences('I1017%', schema: SCHEMA) }
}.each do |name, call|
  got = (call.call rescue $!)
  check(got == sym(calls[name]) && !got.empty?, "#{name} gives the recorded rows (#{got.inspect[0, 80]})")
end
%w[keys_t keys_p].zip(%w[I1017_T I1017_P]).each do |name, rel|
  got = (cat.keys(rel, schema: SCHEMA) rescue $!)
  want = calls[name].to_h { |k, v| [k.to_sym, sym(v)] }
  check(got == want, "keys(#{rel}) gives the recorded rows (#{got.inspect[0, 80]})")
end
{
  'ddl_p' => -> { cat.ddl_statements(:table, 'I1017_P', schema: SCHEMA) },
  'ddl_t' => -> { cat.ddl_statements('table', 'I1017_T', schema: SCHEMA) },
  'ddl_q' => -> { cat.ddl_statements(:table, QUOTED, schema: SCHEMA) },
  'ddl_v' => -> { cat.ddl_statements(:view, 'I1017_V', schema: SCHEMA) },
  'ddl_proc' => -> { cat.ddl_statements(:procedure, 'I1017_PROC', schema: SCHEMA, arguments: PROC_ARGS) },
  'ddl_s' => -> { cat.ddl_statements(:synonym, 'I1017_S', schema: SCHEMA) },
  'ddl_seq' => -> { cat.ddl_statements(:sequence, 'I1017_SEQ', schema: SCHEMA, database: DB) }
}.each do |name, call|
  got = (call.call rescue $!)
  check(got == calls[name], "#{name} gives the recorded DDL (#{got.inspect[0, 100]})")
end
t = cat.ddl(:table, 'I1017_T', schema: SCHEMA)
check(t == calls['ddl_t'].join("\n"), 'ddl is the statements joined with a newline')
check(t.include?(%("AMT" NUMERIC(12,3) DEFAULT 0,)), 'DEFAULT 0 stays in the DDL (if_set, not if)')
check(t.include?('DISTRIBUTE ON ("CUST", "ID")') && t.include?('ORGANIZE ON ("AMT")') &&
      t.include?(%q(IS 'the owner''s test table';)), 'the table DDL has DISTRIBUTE ON, ORGANIZE ON and the quoted comment')
check(calls['ddl_q'].first.include?('DISTRIBUTE ON RANDOM'), 'no distribution row gives DISTRIBUTE ON RANDOM')
check(cat.query_keys.include?('tables') && cat.ddl_kinds.sort == %w[external_table procedure sequence synonym table view], 'query_keys and ddl_kinds read the file')

# ---- 3 -----------------------------------------------------------------------
boom = FakeConn.new { |_s, _v| SmartWire::Error.new('ERROR:  Permission denied on "_V_TABLE"') }
bcat = Cat.new(boom)
bcat.instance_variable_set(:@version, [11, 2])
e = raises(SmartWire::Error, 'Permission denied') { bcat.tables }
check(e, 'a failed read raises the server error, never an empty list')
e = raises(SmartWire::Error) { Cat.new(boom).tables }
check(e, 'a failed version read raises')
none = FakeConn.new do |sql, _v|
  cols = sql[/SELECT (.*?) FROM/m, 1].split(',').map { |c| [c.strip.split(/\s+AS\s+/i).last.split('.').last.upcase, 25] }
  result(cols, [])
end
ncat = Cat.new(none)
ncat.instance_variable_set(:@version, [7, 2, 1])
check(raises(SmartWire::CatalogError, 'no such object') { ncat.columns('NOPE', schema: 'S') }, "no row of 'columns' raises: no such object")
check(raises(SmartWire::CatalogError, 'no such object') { ncat.keys('NOPE', schema: 'S') }, 'keys of a table that does not exist raises')
check(raises(SmartWire::CatalogError, 'no table') { ncat.ddl(:table, 'NOPE', schema: 'S') }, 'the DDL of a table that does not exist raises')
check(ncat.tables == [] && ncat.query('primary_key', schema: 'S', relation: 'T') == [], "no row of an 'empty' query is an empty list")

# ---- 4 -----------------------------------------------------------------------
check(raises(SmartWire::CatalogError, 'has no parameter nope') { ncat.query('tables', nope: 1) }, 'an unknown parameter raises')
check(raises(SmartWire::CatalogError, 'needs the parameter "schema"') { ncat.query('columns', relation: 'T') }, 'a missing required parameter raises')
check(raises(SmartWire::CatalogError, 'is empty') { ncat.tables(database: '') }, 'an empty database name raises')
check(raises(SmartWire::CatalogError, 'must be an integer') { ncat.tables(min_objid: '1; DROP') }, 'a bad integer raises')
check(raises(SmartWire::CatalogError, 'must be a String') { ncat.tables(schema: 5) }, 'a value that is not a String raises')
check(raises(SmartWire::CatalogError, 'no active row') { ncat.query('no_such_key') }, 'an unknown key raises')
check(raises(SmartWire::CatalogError, 'no active row') { ncat.ddl(:index, 'X', schema: 'S') }, 'an unknown DDL kind raises')
n0 = none.sent.size
ncat.tables(nil, schema: nil)
check(none.sent.last[1] == ['%', '%', '%', 200_000], "nil takes the default of the row (#{none.sent.last[1].inspect})")
ncat.tables(min_objid: '0')
check(none.sent.last[1].last.zero?, 'an integer given as text is an Integer bind')
check(none.sent.size == n0 + 2, 'the refused calls sent nothing')

# ---- 5 -----------------------------------------------------------------------
ncat.tables("x' OR '1'='1", schema: 'S', database: 'a"b')
sql, values = none.sent.last
check(sql.include?('FROM "a""b".._v_table WHERE') && !sql.include?("OR '1'"), "the database is a quoted identifier (#{sql[0, 120]})")
check(values[1] == "x' OR '1'='1", 'a value goes as a bound parameter, never into the text')
ncat.query('organize_columns', schema: 'S', relation: 'T', database: '{IDENT:schema}')
sql, = none.sent.last
check(sql.include?('"{IDENT:schema}".._v_table_organize_column o JOIN "{IDENT:schema}".._v_table t'),
      "a database named like a placeholder stays inside its quotes (#{sql[0, 160]})")
check(raises(SmartWire::CatalogError, 'NUL') { ncat.tables(database: "a\0b") }, 'a NUL byte in an identifier raises')
check(Cat.quote_literal("it's") == "'it''s'" && raises(SmartWire::CatalogError, 'NUL') { Cat.quote_literal("a\0") }, 'quote_literal doubles the quote and refuses NUL')
check(Cat.like_exact('I943_T%\\') == 'I943\\_T\\%\\\\', "like_exact escapes '_', '%' and the backslash")

# ---- 6 -----------------------------------------------------------------------
wrong = FakeConn.new { |_s, _v| result([['DATABASE', 25], ['OWNER', 25]], [%w[A B]]) }
wcat = Cat.new(wrong)
wcat.instance_variable_set(:@version, [11, 2])
check(raises(SmartWire::CatalogError, 'gave the columns') { wcat.databases }, 'an answer with other columns raises')
tagonly = FakeConn.new { |_s, _v| SmartWire::Result.new }
tcat = Cat.new(tagonly)
tcat.instance_variable_set(:@version, [11, 2])
check(raises(SmartWire::CatalogError, 'no row set') { tcat.databases }, 'an answer with no row set raises')

# ---- 7 -----------------------------------------------------------------------
Dir.mktmpdir('sw1017') do |dir|
  data = JSON.parse(File.read(Cat::FILE))
  base = data['queries'].find { |q| q['key'] == 'tables' }
  data['queries'] << base.merge('rule_order' => 5, 'min_nps' => '11.2', 'sql' => base['sql'].sub('ORDER BY', 'AND 1=1 ORDER BY'))
  data['queries'] << { 'key' => 'external_tables', 'rule_order' => 10, 'is_active' => true, 'status' => 'enabled',
                       'min_nps' => '7.2', 'max_nps' => nil, 'view' => '_v_external', 'xdb_view' => nil, 'empty_means' => 'empty',
                       'sql' => 'SELECT tablename FROM {FROM} WHERE tablename LIKE :table_pattern',
                       'params' => [{ 'name' => 'table_pattern', 'kind' => 'like', 'required' => false, 'default' => '%' }],
                       'columns' => ['tablename'] }
  data['queries'] << base.merge('key' => 'old_only', 'max_nps' => '7.2')
  data['queries'] << base.merge('key' => 'switched_off', 'is_active' => false)
  file = File.join(dir, 'catalog-queries.json')
  File.write(file, JSON.generate(data))
  c112 = Cat.new(none, file: file)
  c112.instance_variable_set(:@version, [11, 2, 1, 10])
  c72 = Cat.new(none, file: file)
  c72.instance_variable_set(:@version, [7, 2, 1, 11])
  c112.tables
  check(none.sent.last[0].include?('AND 1=1'), 'an inserted row with a lower rule_order wins on NPS 11.2')
  c72.tables
  check(!none.sent.last[0].include?('AND 1=1'), 'the inserted row is outside its version range on NPS 7.2')
  check(c72.query('external_tables') == [] && none.sent.last == ['SELECT tablename FROM _v_external WHERE tablename LIKE ?', ['%']],
        "a new key runs with no code change (#{none.sent.last.inspect})")
  check(c72.query('old_only') == [] && raises(SmartWire::CatalogError, 'no active row') { c112.query('old_only') },
        "max_nps '7.2' holds 7.2.1.11 and not 11.2")
  check(raises(SmartWire::CatalogError, 'no active row') { c72.query('switched_off') }, 'an inactive row is not used')
end

# ---- 8 -----------------------------------------------------------------------
def with_rows(change)
  answers = FIX['log'].to_h do |q|
    rows = q['rows'].map(&:dup)
    names = q['columns'].map { |c| c[0].downcase }
    rows = change.call(q['sql'], names, rows) || rows
    [[q['sql'], q['values']], result(q['columns'], rows)]
  end
  c = Cat.new(FakeConn.new(answers))
  c.instance_variable_set(:@version, FIX['calls']['server_version'])
  c
end
ext = with_rows(lambda { |sql, names, rows|
  rows.each { |r| r[names.index('objtype')] = 'EXTERNAL TABLE' } if sql.include?('_v_table WHERE schema = ?') && names.include?('objtype')
  nil
})
check(raises(SmartWire::CatalogError, 'only a permanent table') { ext.ddl(:table, 'I1017_T', schema: SCHEMA) }, 'the guard of the table rule refuses an EXTERNAL TABLE')
twice = with_rows(->(sql, names, rows) { rows + rows if sql.include?('_v_table WHERE schema = ?') && names.include?('objtype') })
check(raises(SmartWire::CatalogError, '2 object rows') { twice.ddl(:table, 'I1017_T', schema: SCHEMA) }, 'two object rows refuse')
badseq = with_rows(lambda { |_sql, names, rows|
  rows.each { |r| r[names.index('data_type')] = nil } if names.include?('data_type')
  nil
})
check(raises(SmartWire::CatalogError, 'DATATYPE OID') { badseq.ddl(:sequence, 'I1017_SEQ', schema: SCHEMA, database: DB) }, 'the guard of the sequence rule refuses an unknown type')
varargs = with_rows(lambda { |_sql, names, rows|
  if names.include?('proceduresource')
    rows.each do |r|
      r[names.index('varargs')] = 't'
      r[names.index('executedasowner')] = 'f'
    end
  end
  nil
})
d = (varargs.ddl(:procedure, 'I1017_PROC', schema: SCHEMA, arguments: PROC_ARGS) rescue $!.inspect)
check(d.include?('"I1017_PROC"(VARARGS)') && d.include?('EXECUTE AS CALLER'), "VARARGS and EXECUTE AS CALLER follow the BOOLEAN columns (#{d[0, 90].inspect})")
# A typed client gives true/false and numbers: the DDL is the same text.
typed = with_rows(lambda { |_sql, names, rows|
  rows.each do |r|
    names.each_with_index do |nm, i|
      r[i] = (r[i] == 'true' || r[i] == 't') if %w[attnotnull varargs executedasowner is_cycled is_called].include?(nm) && !r[i].nil?
      r[i] = Integer(r[i]) if %w[attnum conseq distseqno orgseqno objid increment_by min_value max_value start_with last_value].include?(nm) && r[i]
    end
  end
  nil
})
check(typed.ddl_statements(:table, 'I1017_T', schema: SCHEMA) == calls['ddl_t'], 'typed values give the same table DDL')
check(typed.ddl_statements(:sequence, 'I1017_SEQ', schema: SCHEMA, database: DB) == calls['ddl_seq'], 'typed values give the same sequence DDL')
check(raises(SmartWire::CatalogError, 'has no parameter') { cat.ddl(:table, 'I1017_T', schema: SCHEMA, nope: 1) }, 'an unknown DDL parameter raises')

# ---- 9 -----------------------------------------------------------------------
tcols = [%w[DATABASE SCHEMA TABLENAME OBJTYPE OWNER DESCRIPTION OBJID].map { |c| [c, 25] }].first
trow = ->(db) { [db, 'S', 'T', 'TABLE', 'O', nil, '300000'] }
dbcols = %w[DATABASE OWNER OBJID DEFSCHEMA ENCODING].map { |c| [c, 25] }
xdb = FakeConn.new do |sql, _v|
  if sql.include?('FROM _v_table_xdb') then result(tcols, [trow.call('A'), trow.call('B')])
  end
end
xcat = Cat.new(xdb)
xcat.instance_variable_set(:@version, [11, 2])
check(xcat.tables(all_databases: true).map { |r| r[:database] } == %w[A B], 'all_databases reads the cross-database view')
mode = :denied
fb = FakeConn.new do |sql, _v|
  if sql.include?('_v_table_xdb')
    SmartWire::Error.new(mode == :other ? 'ERROR:  out of memory' : 'ERROR:  Permission denied on "_V_TABLE_XDB".')
  elsif sql.include?('FROM _v_database') then result(dbcols, [%w[A O 1 S 0], %w[B O 2 S 0]])
  elsif sql.include?('"A".._v_table') then result(tcols, [trow.call('A')])
  elsif sql.include?('"B".._v_table') then mode == :b_fails ? SmartWire::Error.new('ERROR:  no access to B') : result(tcols, [trow.call('B')])
  end
end
fcat = Cat.new(fb)
fcat.instance_variable_set(:@version, [11, 2])
check(fcat.tables(all_databases: true).map { |r| r[:database] } == %w[A B], 'a refused cross-database view falls back to the view of each database')
mode = :b_fails
check(raises(SmartWire::CatalogError, 'the database "B" cannot be read') { fcat.tables(all_databases: true) }, 'a database that cannot be read raises: never a partial list')
mode = :other
check(raises(SmartWire::Error, 'out of memory') { fcat.tables(all_databases: true) }, 'another error of the cross-database view goes on')
check(raises(SmartWire::CatalogError, 'not both') { fcat.tables(all_databases: true, database: 'A') }, 'database and all_databases together raise')
check(raises(SmartWire::CatalogError, 'no cross-database view') { fcat.query('procedures', all_databases: true) }, 'a row with no cross-database view raises')

# ---- 10 ----------------------------------------------------------------------
fake = FakeNps.new do |sql, c, _f|
  if sql.include?('version()') then c.write(msg('T', [1].pack('s>') + "VERSION\0" + [25, -1, -1].pack('l> s> l>') + "\0") +
                                            data_row('Release 11.2.1.10 [Build 300]') + done + ready)
  else c.write(row_desc + data_row(42) + done + ready)
  end
end
pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')
kept = nil
pool.with do |lease|
  kept = lease.catalog
  check(kept.server_version == [11, 2, 1, 10], 'a pool lease reads the catalog')
  check(lease.catalog.equal?(kept), 'a lease gives one Catalog')
end
check(raises(SmartWire::Error, 'checked in') { kept.databases }, 'the Catalog of a lease refuses after the checkin')
pool.close
c = connect(fake)
check(c.catalog.is_a?(Cat) && c.catalog.equal?(c.catalog) && c.catalog.server_version == [11, 2, 1, 10], 'Client#catalog reads through the connection')
c.close
fake.close

# ---- 11 ----------------------------------------------------------------------
Dir.mktmpdir('sw1017') do |dir|
  bad = File.join(dir, 'bad.json')
  File.write(bad, '{"queries": []')
  check(raises(SmartWire::CatalogError, 'cannot be read') { Cat.new(none, file: bad) }, 'a catalog file that is not JSON raises')
  File.write(bad, '{"queries": [], "ddl": {"objects": []}, "parameter_contract": {}}')
  check(raises(SmartWire::CatalogError, 'has no queries') { Cat.new(none, file: bad) }, 'a catalog file with no queries raises')
  check(raises(SmartWire::CatalogError, 'cannot be read') { Cat.new(none, file: File.join(dir, 'none.json')) }, 'a missing catalog file raises')
end

finish!
