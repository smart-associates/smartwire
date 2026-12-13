#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the names rule (CATALOG-AND-LOAD.md section 5.1), the NULL literal
# and the render hardening of #944, and the nesting of /* */ comments in the
# SQL scanners of the driver.
# 1  Names: a plain name folds to the identifier_case of the server, a name in
#    double quotes keeps its case, each named function folds, the generic
#    query does not, an unknown identifier_case is an error.
# 2  The fold works on each character: ß stays ß.
# 3  keys of a table that does not exist is a not-found error.
# 4  export_ddl: a plain schema finds the schema, a quoted one keeps its case.
# 5  A NULL in a {f:literal} or {f:ident} placeholder is an error.
# 6  #944: untrusted catalog text stays data or is refused.
# 7  /* */ comments nest in every scanner.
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

def result(columns, rows)
  r = SmartWire::Result.new
  r.mark_row_set!
  columns.each { |name, oid| r.columns << SmartWire::Column.new(name, oid || 25) }
  rows.each { |row| r.rows << row }
  r
end

# A connection that answers a catalog query with no row, from the columns of
# its SELECT list, and the identifier_case query with server_case. sent holds
# the catalog statements; case_reads the identifier_case reads.
class Recorder
  attr_reader :sent, :case_reads

  def initialize(server_case: 'UPPERCASE', &blk)
    @server_case = server_case
    @blk = blk
    @sent = []
    @case_reads = 0
  end

  def query(sql) = query_params(sql, [])

  def query_params(sql, values)
    if sql == 'SELECT identifier_case'
      @case_reads += 1
      return result([['IDENTIFIER_CASE', 25]], [[@server_case]])
    end
    @sent << [sql, values]
    custom = @blk&.call(sql, values)
    return custom if custom

    cols = sql[/SELECT (.*?) FROM/m, 1].split(',').map { |c| [c.strip.split(/\s+AS\s+/i).last.split('.').last.upcase, 25] }
    result(cols, [])
  end
end

def catalog(conn, file: Cat::FILE)
  c = Cat.new(conn, file: file)
  c.instance_variable_set(:@version, [11, 2, 1, 10])
  c
end

def raises(klass = SmartWire::CatalogError, part = nil)
  yield
  nil
rescue StandardError => e
  e.is_a?(klass) && (part.nil? || e.message.include?(part)) ? e : nil
end

# ---- 1 names -------------------------------------------------------------------
rec = Recorder.new
cat = catalog(rec)
cat.tables('abc%', schema: 'admin')
check(rec.sent.last[1] == ['ADMIN', 'ABC%', '%', 200_000], "a plain name and pattern fold to upper case (#{rec.sent.last[1].inspect})")
check(rec.case_reads == 1, 'the identifier_case is read for a plain name')
cat.tables('x', schema: 'y')
check(rec.case_reads == 1, 'and only once for the connection')
catalog(rec).tables('x', schema: 'y')
check(rec.case_reads == 1, 'also for another Catalog on the same connection')

rec = Recorder.new
cat = catalog(rec)
cat.tables('"MixedCase"', schema: '"admin"')
check(rec.sent.last[1] == ['admin', 'MixedCase', '%', 200_000], "a quoted name keeps its case (#{rec.sent.last[1].inspect})")
check(rec.case_reads.zero?, 'a fully quoted call sends no identifier_case query')
cat.tables('"MixedCase"', schema: 'admin')
check(rec.sent.last[1] == ['ADMIN', 'MixedCase', '%', 200_000] && rec.case_reads == 1, 'a quoted and a plain name in one call')
cat.tables(%("O'Brien"), schema: '"a""b"')
check(rec.sent.last[1][0, 2] == ['a"b', "O'Brien"], "a doubled quote is one quote, a single quote is fine (#{rec.sent.last[1].inspect})")

# The server decides: a LOWERCASE server folds to lower case.
low = Recorder.new(server_case: 'LOWERCASE')
catalog(low).tables('ABC', schema: 'Admin')
check(low.sent.last[1][0, 2] == ['admin', 'abc'], "a LOWERCASE server folds to lower case (#{low.sent.last[1].inspect})")

# An unknown identifier_case is an error, never a guess, and nothing else is sent.
odd = Recorder.new(server_case: 'MIXEDCASE')
e = raises(SmartWire::CatalogError, 'identifier_case') { catalog(odd).tables(schema: 'admin') }
check(e && odd.sent.empty?, "an unknown identifier_case raises and no catalog query goes out (#{e&.message})")
check(raises(SmartWire::CatalogError, 'identifier_case') { Cat.fold_name(Cat.document, nil, 'admin') }, 'fold_name with no case raises')
check(raises(SmartWire::CatalogError, 'MIXEDCASE') { Cat.fold_name(Cat.document, 'MIXEDCASE', 'admin') }, 'fold_name with an unknown case raises')
# The other end: a failed identifier_case read raises.
bad_case = Object.new
def bad_case.query(_sql) = raise(SmartWire::Error, 'ERROR:  permission denied')
check(raises(SmartWire::Error, 'permission denied') { catalog(bad_case).tables(schema: 'a') }, 'a failed identifier_case read raises the server error')
no_row = Class.new(Recorder) do
  def query_params(sql, values)
    return result([['IDENTIFIER_CASE', 25]], []) if sql == 'SELECT identifier_case'

    super
  end
end.new
check(raises(SmartWire::ObjectNotFoundError) { catalog(no_row).tables(schema: 'a') }, 'an identifier_case answer with no row raises')

# Not a name: a number, an object type, the arguments of a procedure.
rec = Recorder.new
cat = catalog(rec)
cat.tables(schema: 's', type: 'external table', min_objid: 5)
check(rec.sent.last[1] == ['S', '%', 'external table', 5], "an object type and a number stay (#{rec.sent.last[1].inspect})")
check(raises(SmartWire::CatalogError, 'must be text') { cat.tables(schema: 5) }, 'a name that is not text raises')
check(raises(SmartWire::CatalogError, 'must be text') { cat.tables(schema: ['a']) }, 'a list is not a name')

# The generic query does not fold: a name as NPS stores it.
rec = Recorder.new
cat = catalog(rec)
begin
  cat.query('columns', schema: 'admin', relation: 'mixed')
rescue SmartWire::ObjectNotFoundError
  nil # the fake has no row
end
check(rec.sent.last[1] == ['admin', 'mixed'] && rec.case_reads.zero?, 'the generic query does not fold and reads no identifier_case')

# Each named function folds each name and each pattern.
rec = Recorder.new
cat = catalog(rec)
named = {
  databases: -> { cat.databases('abc') },
  schemas: -> { cat.schemas('abc', database: 'abc') },
  tables: -> { cat.tables('abc', schema: 'abc', database: 'abc') },
  views: -> { cat.views('abc', schema: 'abc', database: 'abc') },
  columns: -> { cat.columns('abc', schema: 'abc', database: 'abc') },
  procedures: -> { cat.procedures('abc', schema: 'abc', database: 'abc') },
  synonyms: -> { cat.synonyms('abc', schema: 'abc', database: 'abc') },
  sequences: -> { cat.sequences('abc', schema: 'abc', database: 'abc') },
  table_sizes: -> { cat.table_sizes('abc', schema: 'abc', database: 'abc') },
  sessions: -> { cat.sessions(user_pattern: 'abc', database_pattern: 'abc') },
  query_history: -> { cat.query_history(user_pattern: 'abc', database_pattern: 'abc') },
  users: -> { cat.users('abc') },
  groups: -> { cat.groups('abc') },
  group_members: -> { cat.group_members(group_pattern: 'abc', user_pattern: 'abc') },
  functions: -> { cat.functions('abc', schema: 'abc', database: 'abc') },
  aggregates: -> { cat.aggregates('abc', schema: 'abc', database: 'abc') },
  objects: -> { cat.objects('abc', schema: 'abc', database: 'abc') },
  plain_views: -> { cat.plain_views('abc', schema: 'abc', database: 'abc') },
  external_table: -> { cat.external_table('abc', schema: 'abc', database: 'abc') },
  keys: -> { cat.keys('abc', schema: 'abc', database: 'abc') }
}
%w[table view procedure synonym sequence external_table].each do |kind|
  args = kind == 'procedure' ? { arguments: '(integer)' } : {}
  named[:"ddl_#{kind}"] = -> { cat.ddl_statements(kind, 'abc', schema: 'abc', database: 'abc', **args) }
end
named.each do |name, call|
  n = rec.sent.size
  begin
    call.call
  rescue SmartWire::CatalogError
    nil # no such object: the fake has no row
  end
  sent = rec.sent[n..]
  all = sent.flat_map { |sql, values| values.grep(String) + [sql] }
  check(sent.any? && all.none? { |t| t.include?('abc') }, "#{name}: no lower-case name reaches the server (#{sent.first&.last.inspect})")
  check(sent.any? { |sql, values| values.include?('ABC') || sql.include?('"ABC"') }, "#{name}: the name arrives folded")
end
n = rec.sent.size
begin
  cat.ddl_statements(:procedure, 'abc', schema: 'abc', arguments: '(integer)')
rescue SmartWire::CatalogError
  nil
end
check(rec.sent[n..].any? { |_s, v| v.include?('(integer)') }, 'the arguments of a procedure are not folded')
check(rec.case_reads == 1, "all of it read the identifier_case once (#{rec.case_reads})")

# ---- 2 the fold works on each character ------------------------------------------
check(Cat.fold_name(Cat.document, 'UPPERCASE', 'icx_straße') == 'ICX_STRAßE', "ß stays ß, as NPS stores icx_straße (#{Cat.fold_name(Cat.document, 'UPPERCASE', 'icx_straße')})")
check(Cat.fold_name(Cat.document, 'UPPERCASE', 'é_ß') == 'É_ß', 'the other characters fold')
check(Cat.fold_name(Cat.document, 'LOWERCASE', 'İSTANBUL') == 'İstanbul', 'a character whose lower form has two characters stays')
check(Cat.fold_name(Cat.document, 'UPPERCASE', :abc) == 'ABC', 'a Symbol is a name')
rec = Recorder.new
begin
  catalog(rec).columns('icx_straße', schema: 'icx_x')
rescue SmartWire::ObjectNotFoundError
  nil # the fake has no row
end
check(rec.sent.last[1] == ['ICX_X', 'ICX_STRAßE'], "a table with ß reaches the server as ICX_STRAßE (#{rec.sent.last[1].inspect})")

# A quoted name must be complete.
['"abc', '"a"b"', '"', '"a""'].each do |bad|
  check(raises(SmartWire::CatalogError, 'not complete') { Cat.fold_name(Cat.document, nil, bad) }, "the quoted name #{bad} is refused")
end
check(Cat.fold_name(Cat.document, nil, '"a""b"') == 'a"b' && Cat.fold_name(Cat.document, nil, %("O'Brien")) == "O'Brien", 'a quoted name needs no identifier_case')
check(Cat.fold_name(Cat.document, 'UPPERCASE', 'a"b') == 'A"B', 'a plain name with a quote inside folds as it is (the load refuses it)')
check(raises(SmartWire::CatalogError, 'UTF-8') { Cat.fold_name(Cat.document, 'UPPERCASE', "a\xFFb") }, 'text that is not UTF-8 is refused')

# The fold is data: a changed row of the file changes the result with no code change.
Dir.mktmpdir('sw_names') do |dir|
  doc = JSON.parse(File.read(Cat::FILE))
  doc['identifier_folds']['rows'].find { |r| r['identifier_case'] == 'UPPERCASE' }['fold'] = 'lower'
  f = File.join(dir, 'c.json')
  File.write(f, JSON.generate(doc))
  rec = Recorder.new
  catalog(rec, file: f).tables(schema: 'ADMIN')
  check(rec.sent.last[1][0] == 'admin', 'a row of identifier_folds decides the fold')
  doc['identifier_folds']['rows'].find { |r| r['identifier_case'] == 'UPPERCASE' }['is_active'] = false
  File.write(f, JSON.generate(doc))
  # A new file path: the document cache is by path.
  g = File.join(dir, 'd.json')
  File.write(g, JSON.generate(doc))
  check(raises(SmartWire::CatalogError, 'identifier_folds') { catalog(Recorder.new, file: g).tables(schema: 'ADMIN') }, 'with no active row the call raises')
  doc.delete('identifier_folds')
  h = File.join(dir, 'e.json')
  File.write(h, JSON.generate(doc))
  check(raises(SmartWire::CatalogError, 'no identifier_folds section') { catalog(Recorder.new, file: h).tables(schema: 'ADMIN') }, 'a file with no identifier_folds section raises')
end

# ---- 3 keys of a table that does not exist --------------------------------------
rec = Recorder.new
cat = catalog(rec)
e = raises(SmartWire::ObjectNotFoundError, 'no such object') { cat.keys('nope', schema: 'admin') }
check(e, 'keys of a table that does not exist raises ObjectNotFoundError')
check(rec.sent.size == 1 && rec.sent.last[0].include?('_v_table WHERE') && rec.sent.last[1][0, 2] == %w[ADMIN NOPE],
      "only the table query ran, with the folded names (#{rec.sent.map { |s, v| [s[0, 40], v] }.inspect})")
# A table with no key is an empty answer for each kind, not an error.
rec = Recorder.new do |sql, _v|
  result(%w[DATABASE SCHEMA TABLENAME OBJTYPE OWNER DESCRIPTION OBJID].map { |c| [c, 25] }, [['D', 'ADMIN', 'T', 'TABLE', 'O', nil, '300000']]) if sql.include?('_v_table WHERE')
end
got = catalog(rec).keys('t', schema: 'admin')
check(got.keys == %i[primary_key unique_keys foreign_keys referencing_keys] && got.values.all?(&:empty?), 'a table with no key gives four empty lists')
check(rec.sent.size == 5 && rec.sent.drop(1).all? { |_s, v| v[0, 2] == %w[ADMIN T] }, 'each key query got the folded names, once folded')
# A quoted name is not folded twice.
rec = Recorder.new { |sql, _v| result(%w[DATABASE SCHEMA TABLENAME OBJTYPE OWNER DESCRIPTION OBJID].map { |c| [c, 25] }, [['D', 'S', 'T', 'TABLE', 'O', nil, '1']]) if sql.include?('_v_table WHERE') }
catalog(rec).keys('"t"', schema: '"admin"')
check(rec.sent.all? { |_s, v| v[0, 2] == %w[admin t] }, "a quoted name goes to the table query and to the key queries as it is (#{rec.sent.map(&:last).inspect})")

# ---- 4 export_ddl ----------------------------------------------------------------
schema_row = ->(name) { result(%w[DATABASE SCHEMA OWNER SCHEMAID].map { |c| [c, 25] }, [['D', name, 'O', '1']]) }
export_conn = lambda do
  Recorder.new do |sql, v|
    if sql.include?('_v_schema WHERE')
      v[0].delete('\\') == 'ADMIN' ? schema_row.call('ADMIN') : result(%w[DATABASE SCHEMA OWNER SCHEMAID].map { |c| [c, 25] }, [])
    end
  end
end
rec = export_conn.call
check(catalog(rec).export_ddl('admin', objects: %w[sequence]) == [], 'export_ddl(admin) finds the schema ADMIN')
check(rec.sent.first[1].first == 'ADMIN', "the schema check got ADMIN (#{rec.sent.first[1].inspect})")
check(rec.sent.drop(1).all? { |_s, v| v.first == 'ADMIN' }, 'the list queries got ADMIN')
rec = export_conn.call
e = raises(SmartWire::ObjectNotFoundError, 'no schema') { catalog(rec).export_ddl('"admin"') }
check(e && rec.case_reads.zero?, "export_ddl('\"admin\"') finds no schema on an UPPERCASE system, and reads no identifier_case")
rec = export_conn.call
check(catalog(rec).export_ddl('"ADMIN"', objects: %w[sequence]) == [], 'a quoted upper-case schema is found')
rec = Recorder.new { |sql, v| schema_row.call(v[0].delete('\\')) if sql.include?('_v_schema WHERE') }
catalog(rec).export_ddl('my_s', objects: %w[sequence])
check(rec.sent.first[1].first == 'MY\\_S', "the folded schema is escaped for LIKE (#{rec.sent.first[1].first})")
rec = Recorder.new { |sql, v| schema_row.call(v[0].delete('\\')) if sql.include?('_v_schema WHERE') }
catalog(rec).export_ddl('adm', database: 'db1', objects: %w[sequence])
check(rec.sent.first[0].include?('"DB1".._v_schema'), "the database folds too (#{rec.sent.first[0][0, 100]})")

# ---- the ddl functions on the recorded answers -----------------------------------
def replay(&change)
  answers = FIX['log'].to_h do |q|
    rows = q['rows'].map(&:dup)
    names = q['columns'].map { |c| c[0].downcase }
    rows = change.call(q['sql'], names, rows) || rows if change
    [[q['sql'], q['values']], result(q['columns'], rows)]
  end
  conn = Class.new(Recorder) do
    define_method(:query_params) do |sql, values|
      return super(sql, values) if sql == 'SELECT identifier_case'

      @sent << [sql, values]
      answers[[sql, values]] || raise(SmartWire::Error, "ERROR:  the replay has no answer for #{sql[0, 60]} #{values.inspect}")
    end
  end.new
  catalog(conn).tap { |c| c.instance_variable_set(:@version, FIX['calls']['server_version']) }
end
calls = FIX['calls']
check(replay.ddl_statements(:table, 'i1017_t', schema: 'admin') == calls['ddl_t'], 'ddl_statements folds the object name and the schema')
check(replay.ddl_statements(:sequence, 'i1017_seq', schema: 'admin', database: 'db1') == calls['ddl_seq'], 'ddl_statements folds the database')
check(replay.ddl_statements(:procedure, 'i1017_proc', schema: 'admin', arguments: PROC_ARGS) == calls['ddl_proc'], 'the arguments of a procedure stay')
check(replay.columns('i1017_t', schema: 'admin') == replay.columns('I1017_T', schema: 'ADMIN'), 'columns folds the relation and the schema')

# ---- 5 a NULL is an error ---------------------------------------------------------
# In every recorded answer that has the field, one row (the first with a value) gets
# another value (nil for a NULL), as when another user owns the object.
def tweak(field, value)
  replay do |_sql, names, rows|
    next unless names.include?(field)

    i = names.index(field)
    row = rows.find { |r| !r[i].nil? } || (rows.size == 1 ? rows.first : nil)
    next unless row

    row[i] = value
    nil
  end
end

e = raises(SmartWire::CatalogError, 'is NULL and cannot be an identifier') { tweak('tablename', nil).ddl_statements(:table, 'I1017_T', schema: SCHEMA) }
check(e, "a NULL in a {f:ident} placeholder raises (#{e&.message})")
check(e&.message&.include?("DDL field 'tablename'"), 'and the message names the field')
Dir.mktmpdir('sw_null') do |dir|
  doc = JSON.parse(File.read(Cat::FILE))
  view = doc['ddl']['objects'].find { |o| o['object'] == 'view' }
  view['clauses']['comment'].delete('if_set') # a rule that does not leave the clause out for a NULL
  f = File.join(dir, 'c.json')
  File.write(f, JSON.generate(doc))
  c = replay
  c = Cat.new(c.instance_variable_get(:@conn), file: f).tap { |x| x.instance_variable_set(:@version, FIX['calls']['server_version']) }
  # The recorded view has a description: take it away with a NULL.
  conn = replay { |_s, names, rows| (rows.each { |r| r[names.index('description')] = nil } if names.include?('description') && names.include?('definition')) && nil }
  c = Cat.new(conn.instance_variable_get(:@conn), file: f).tap { |x| x.instance_variable_set(:@version, FIX['calls']['server_version']) }
  e = raises(SmartWire::CatalogError, 'is NULL and cannot be a literal') { c.ddl_statements(:view, 'I1017_V', schema: SCHEMA) }
  check(e, "a NULL in a {f:literal} placeholder raises, never an empty literal (#{e&.message})")
  check(e&.message&.include?("DDL field 'description'"), 'and the message names the field')
end
check(replay.ddl_statements(:view, 'I1017_V', schema: SCHEMA).size == calls['ddl_v'].size, 'a rule with if_set still leaves the clause out')

# ---- 6 #944: untrusted catalog text ----------------------------------------------
E = SmartWire::CatalogError
T = { schema: SCHEMA, relation: 'I1017_T' }.freeze

def table(default) = tweak('coldefault', default).ddl_statements(:table, 'I1017_T', schema: SCHEMA)
def view(text) = tweak('definition', text).ddl_statements(:view, 'I1017_V', schema: SCHEMA)
def proc_with(field, text) = tweak(field, text).ddl_statements(:procedure, 'I1017_PROC', schema: SCHEMA, arguments: PROC_ARGS)

# Data stays data: ', \ and ; inside a literal, a quoted name or a comment that ends.
quoted = %q('it''s \ ; x'::"NVARCHAR")
check(table(quoted)[0].include?(" DEFAULT #{quoted}"), 'a literal with a quote, a backslash and a semicolon stays data')
check(table('"a;b"(1)')[0].include?('DEFAULT "a;b"(1)'), 'a ; in a quoted name stays data')
check(table('1 /* ; */ + 2')[0].include?('DEFAULT 1 /* ; */ + 2'), 'a ; in a comment stays data')
check(table("1 -- ;\n + 2")[0].include?("DEFAULT 1 -- ;\n + 2"), 'a ; in a -- comment that ends stays data')
check(table('1 /* a /* ; */ ; */ + 2')[0].include?('DEFAULT 1 /* a /* ; */ ; */ + 2'), 'a ; in a nested comment stays data')
text = "SELECT ID FROM ADMIN.I1017_T WHERE (CUST <> 'a''b\\ ;c');"
got = view(text)
check(got[0].end_with?("AS\n#{text}") && got.size == calls['ddl_v'].size, "a view definition that ends with one ; keeps it (#{got[0][-30..].inspect})")
check(view(text[0...-1])[0].end_with?("c');"), 'with no ; the terminator is added')
body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n"
check(proc_with('proceduresource', body)[0].include?("BEGIN_PROC#{body}END_PROC;"), 'a procedure body with ; and a comment stays data')

# A ';' outside a literal would start a second statement.
[["0; DROP TABLE X", "';'"], ['0;', "';'"], ['0 /* a /* b */ */ ; DROP TABLE X', "';'"]].each do |text, part|
  check(raises(E, part) { table(text) }, "the default #{text.inspect} is refused")
end
['SELECT 1; DROP TABLE X;', 'SELECT 1;;'].each { |t| check(raises(E, "';'") { view(t) }, "the view text #{t.inspect} is refused") }
# A literal, a quoted name or a comment that does not end would take the rest of the DDL.
check(raises(E, 'not complete') { table("'abc") }, 'an open literal is refused')
check(raises(E, 'not complete') { table('"abc') }, 'an open quoted name is refused')
check(raises(E, 'not complete') { table('0 /* x') }, 'an open comment is refused')
check(raises(E, 'not complete') { table('0 /* a /* b */') }, 'a nested comment that is not closed is refused (the depth counts)')
check(raises(E, 'comment') { table('0 -- x') }, 'a -- comment at the end is refused')
check(raises(E, 'comment') { view('SELECT 1 -- x') }, 'a -- comment at the end of a view text is refused')
check(raises(E, 'not complete') { view("SELECT 'a") }, 'an open literal in a view is refused')
check(raises(E, 'NUL') { table("0\0") }, 'a NUL is refused')
check(raises(E, 'UTF-8') { table("0\xFF") }, 'text that is not UTF-8 is refused')
# The closing word ends a procedure body early, in any case and place.
["\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n"].each do |bad|
  check(raises(E, 'END_PROC') { proc_with('proceduresource', bad) }, "the body #{bad[0, 20].inspect} with END_PROC is refused")
end
check(raises(E, 'NUL') { proc_with('proceduresource', "\nBEGIN\0END;") }, 'a NUL in a body is refused')
# Only a fragment that ends its statement may end with ';'.
check(raises(E, "';'") { proc_with('returns', 'INTEGER;') }, 'RETURNS with a final ; is refused')
check(raises(E, "';'") { proc_with('returns', 'INTEGER; DROP TABLE X') }, 'RETURNS with a second statement is refused')
check(raises(E) { tweak('format_type', 'INTEGER); DROP TABLE X; --').ddl_statements(:table, 'I1017_T', schema: SCHEMA) }, 'a type text with a second statement is refused')

# A rule that adds text after a definition with a final ';' would make a second statement.
Dir.mktmpdir('sw_944') do |dir|
  doc = JSON.parse(File.read(Cat::FILE))
  rule = doc['ddl']['objects'].find { |o| o['object'] == 'view' }
  rule['clauses']['tail'] = { 'template' => ' WITH NO DATA' }
  rule['clause_order'].insert(1, 'tail')
  f = File.join(dir, 'tail.json')
  File.write(f, JSON.generate(doc))
  src = replay
  c = Cat.new(src.instance_variable_get(:@conn), file: f).tap { |x| x.instance_variable_set(:@version, FIX['calls']['server_version']) }
  check(raises(E, 'after the end') { c.ddl_statements(:view, 'I1017_V', schema: SCHEMA) }, 'a clause after a statement that ended is refused')

  doc = JSON.parse(File.read(Cat::FILE))
  rule = doc['ddl']['objects'].find { |o| o['object'] == 'table' }
  rule['clauses']['close']['template'] = "\n)\n{description}"
  f = File.join(dir, 'close.json')
  File.write(f, JSON.generate(doc))
  conn = replay { |_s, names, rows| (rows.each { |r| r[names.index('description')] = 'x;' } if names.include?('description') && names.include?('tablename') && !names.include?('definition')) && nil }
  c = Cat.new(conn.instance_variable_get(:@conn), file: f).tap { |x| x.instance_variable_set(:@version, FIX['calls']['server_version']) }
  check(raises(E, "';'") { c.ddl_statements(:table, 'I1017_T', schema: SCHEMA) }, 'a ; at the end of a fragment that does not end its statement is refused')
end

# ---- 7 /* */ comments nest in every scanner ---------------------------------------
nested = '/* a /* b */ c */'
check(SmartWire.statement_heads("SELECT 1 #{nested}; SELECT 2") == %w[SELECT SELECT], 'statement_heads: a nested comment is one comment')
check(SmartWire.statement_heads("SELECT 1 /* a /* b */ ; c */ ; SELECT 2") == %w[SELECT SELECT], 'statement_heads: a ; inside a nested comment splits nothing')
check(SmartWire.statement_heads('SELECT /* a /* b */').nil?, 'statement_heads: a nested comment that is not closed is unsure')
check(!SmartWire.into_temp?("SELECT 1 INTO /* a /* b */ x */ y"), 'into_temp?: the word after a nested comment is not TEMP')
check(SmartWire.into_temp?("SELECT 1 INTO /* a /* b */ c */ TEMP t"), 'into_temp?: the comment between INTO and TEMP is skipped')
check(!SmartWire.into_temp?('SELECT 1 /* a /* b */ INTO TEMP t */ FROM x'), 'into_temp?: INTO TEMP inside a nested comment is no code')
check(!SmartWire.changes_session?("SELECT 1 /* a /* b */ SET x */ FROM t"), 'changes_session?: a SET inside a nested comment is no change')
check(SmartWire.sets_datestyle?("/* a /* b */ c */ SET DATESTYLE TO ISO") && !SmartWire.sets_datestyle?('SELECT 1 /* a /* b */ SET DATESTYLE */'),
      'sets_datestyle? counts the depth')
client = SmartWire::Client.allocate
check(client.send(:first_keyword?, '/* a /* b */ COMMIT */ ROLLBACK', 'ROLLBACK') && !client.send(:first_keyword?, '/* a /* b */ COMMIT */ ROLLBACK', 'COMMIT'),
      'first_keyword? skips a nested comment')
check(SmartWire.placeholder_positions('SELECT /* a /* ? */ ? */ ?') == [25], 'placeholder_positions: a ? in a nested comment is no placeholder')
check(raises(SmartWire::Error, 'unterminated /* comment') { SmartWire.placeholder_positions('SELECT /* a /* b */ ?') }, 'placeholder_positions: a nested comment that is not closed raises')
check(SmartWire.code_positions('a /* b /* c */ ; */ ;') == [0, 20], 'code_positions: the code characters outside nested comments')
check(SmartWire.code_positions("'x;' \"y;\" ;") == [0, 5, 10], 'code_positions: a literal counts once')
check(SmartWire.block_comment_end('/* a /* b */ c */ x', 0) == 17 && SmartWire.block_comment_end('/* a /* b */', 0).nil?, 'block_comment_end counts the depth')

finish!
