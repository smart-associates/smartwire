#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the bulk load of the Ruby driver (CATALOG-AND-LOAD.md section 7,
# batch B2): load_rows and load_csv against the loopback fake appliance of
# fake_load_b2.rb. The cases of the Python reference (bulk_load_test.py,
# load_review_1110_test.py) that apply to Ruby, and the rules of the B2
# brief. Each guard has a case that makes it fire and checks that the
# dangerous action did not happen (no file served, no statement sent).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'bigdecimal'
require 'tmpdir'
require 'stringio'
require 'json'
require_relative 'fake_load_b2'

S = 'ADMIN'
WRITES = /\A(BEGIN|CREATE|INSERT|DROP|COMMIT)/.freeze

def writes(fake) = fake.statements.grep(WRITES)

def raised(klass, part = nil)
  yield
  nil
rescue Exception => e # rubocop:disable Lint/RescueException
  e.is_a?(klass) && (part.nil? || e.message.include?(part)) ? e : (warn("  (got #{e.class}: #{e.message})") && nil)
end

def stderr_of
  old = $stderr
  $stderr = StringIO.new
  yield
  $stderr.string
ensure
  $stderr = old
end

# A private TMPDIR: the work directories of this test only (other programs
# on the host can load at the same time).
ENV['TMPDIR'] = Dir.mktmpdir('rb_b2_tmp_')
at_exit { FileUtils.rm_rf(ENV['TMPDIR']) }
def work_dirs = Dir.glob(File.join(Dir.tmpdir, 'smartwire-load-*'))

# ---- 1 a new table from every kind -------------------------------------------------
fake = FakeLoad.new
c = connect_load(fake)
t = Time.utc(2024, 5, 6, 7, 8, 9, 123_456)
rows = [
  [1, 1.5, BigDecimal('12.34'), true, Date.new(2024, 1, 2), t, 'abc', SmartWire::Blob.new("\x01\x02|\\".b), nil],
  [2**40, -0.25, BigDecimal('-1'), false, Date.new(1999, 12, 31), Time.utc(2000, 1, 1), 'é€', SmartWire::Blob.new('z'), nil],
  [-3, 1e20, BigDecimal('0.5'), nil, nil, nil, nil, nil, nil]
]
r = c.load_rows('icx_rb_b2_kinds', rows, columns: %w[i f d b dt ts tx by nul])
cols = fake.tables["#{S}.ICX_RB_B2_KINDS"][:cols]
check(cols == [%w[I BIGINT], ['F', 'DOUBLE PRECISION'], ['D', 'NUMERIC(4,2)'], %w[B BOOLEAN], %w[DT DATE], %w[TS TIMESTAMP],
               ['TX', 'NVARCHAR(3)'], ['BY', 'VARBINARY(4)'], ['NUL', 'NVARCHAR(1)']],
      "1: the new table takes the types of the type rules (#{cols.inspect})")
check(r.sent == 3 && r.inserted == 3 && r.rejected.zero? && r.created && r.table == %("#{S}"."ICX_RB_B2_KINDS"),
      "1: the result counts from the tag (#{r.inspect})")
got = fake.rows_of(S, 'ICX_RB_B2_KINDS')
check(got[0] == { 'I' => '1', 'F' => '1.5', 'D' => '12.34', 'B' => '1', 'DT' => '2024-01-02', 'TS' => '2024-05-06 07:08:09.123456',
                  'TX' => 'abc', 'BY' => "\x01\x02|\\".b.force_encoding('ISO-8859-15').encode('UTF-8'), 'NUL' => nil },
      "1: row 1 text forms (#{got[0].inspect})")
check(got[1]['I'] == (2**40).to_s && got[1]['TS'] == '2000-01-01 00:00:00' && got[1]['TX'] == 'é€' && got[1]['B'] == '0',
      "1: row 2 text forms (#{got[1].inspect})")
check(got[2]['F'] == '1.0e+20' && got[2]['B'].nil?, "1: row 3 float text and NULL (#{got[2].inspect})")
ins = fake.inserts.last
check(ins.include?('MAXERRORS 1 ') && ins.include?("REMOTESOURCE 'odbc'"), '1: MAXERRORS is max_errors + 1, REMOTESOURCE odbc')
logdir = ins[/LOGDIR '([^']*)'/, 1]
file = ins[/EXTERNAL '([^']*)'/, 1]
check(File.dirname(file) == logdir && File.basename(logdir).start_with?('smartwire-load-'), '1: the file is in the work directory, the LOGDIR')
check(!File.exist?(logdir), '1: the work directory is gone after the load')
check(fake.statements.grep(WRITES).map { |s| s.split.first } == %w[BEGIN CREATE INSERT COMMIT], "1: one own transaction (#{writes(fake).inspect})")
# The row with a big integer: NUMERIC(p,0) beyond BIGINT.
c.load_rows('icx_rb_b2_big', [[2**70], [1]], columns: ['n'])
check(fake.tables["#{S}.ICX_RB_B2_BIG"][:cols] == [['N', 'NUMERIC(22,0)']], '1: an integer beyond int64 gives NUMERIC(p,0)')
e = raised(SmartWire::LoadArgumentError, 'holds integer and text') { c.load_rows('icx_rb_b2_mix', [[1], ['a']], columns: ['m']) }
check(e && !fake.tables.key?("#{S}.ICX_RB_B2_MIX"), '1: load_rows refuses two kinds with no merge rule')
c.load_rows('icx_rb_b2_merge', [[1], [BigDecimal('2.5')], [3.25]], columns: ['m'])
check(fake.tables["#{S}.ICX_RB_B2_MERGE"][:cols] == [['M', 'DOUBLE PRECISION']], '1: integer, decimal and float merge to float')
c.close
fake.close
puts 'ok 1 new table from every kind'

# ---- 2 an existing table: LATIN9 and UTF-8, JSON, the table's types win ---------
fake = FakeLoad.new
fake.add_table(S, 'ICX_RB_B2_EX', [['ID', 'INTEGER'], ['V', 'CHARACTER VARYING(10)'], ['NV', 'NATIONAL CHARACTER VARYING(10)'],
                                   ['J', 'JSON'], ['R', 'REAL'], ['N', 'NUMERIC(30,2)']])
c = connect_load(fake)
r = c.load_rows('ICX_RB_B2_EX', [[1, 'é', 'é', '{"a":"é"}', 1.5, 1e20]], columns: [['id', 'BIGINT'], 'v', 'nv', 'j', 'r', 'n'])
data = fake.files.last
check(data == "1|\xE9|\xC3\xA9|{\"a\":\"\xC3\xA9\"}|1.5|100000000000000000000\n".b,
      "2: VARCHAR LATIN9, NVARCHAR and JSON UTF-8, positional float for NUMERIC (#{data.inspect})")
check(!r.created && fake.tables["#{S}.ICX_RB_B2_EX"][:cols][0] == %w[ID INTEGER], '2: the type of the table wins over columns:')
n = writes(fake).size
e = raised(SmartWire::LoadValueError, 'row 2, column V') { c.load_rows('icx_rb_b2_ex', [[2, 'a', 'b', nil, nil, nil], [3, 'x中y', 'z', nil, nil, nil]]) }
check(e && e.message.include?('position 2') && !e.message.include?('中') && !e.message.include?('x中y'),
      "2: a character that LATIN9 cannot hold names row, column and position, not the value (#{e&.message.inspect})")
check(writes(fake).size == n, '2: nothing is sent after a value refusal')
e = raised(SmartWire::LoadValueError, 'row 1, column R') { c.load_rows('icx_rb_b2_ex', [[1, nil, nil, nil, Float::INFINITY, nil]]) }
check(e && e.message.include?('0.0'), "2: infinity into REAL is refused on the client with the reason (#{e&.message.inspect})")
e = raised(SmartWire::LoadValueError, 'column N') { c.load_rows('icx_rb_b2_ex', [[1, nil, nil, nil, nil, Float::NAN]]) }
check(e, '2: NaN into NUMERIC is refused')
c.load_rows('icx_rb_b2_ex', [[1, nil, nil, nil, Float::NAN, nil]])
check(fake.files.last == "1|\\N|\\N|\\N|nan|\\N\n", "2: NaN into REAL goes to the server (#{fake.files.last.inspect})")
e = raised(SmartWire::LoadValueError, 'U+0000') { c.load_rows('icx_rb_b2_ex', [[1, "a\0b", nil, nil, nil, nil]]) }
check(e && !e.message.include?('a'.dup + "\0"), '2: a NUL character is refused')
e = raised(SmartWire::LoadValueError, 'nanoseconds') { c.load_rows('icx_rb_b2_t', [[Time.at(0, 1, :nsec)]], columns: ['t']) }
check(e, '2: a Time with nanoseconds is refused')
# (review of PR #1121) A DateTime with a fraction below a microsecond is
# refused like a Time with nanoseconds: never cut.
dt = DateTime.new(2024, 1, 2, 3, 4, Rational(5_000_000_001, 1_000_000_000))
e = raised(SmartWire::LoadValueError, 'nanoseconds') { c.load_rows('icx_rb_b2_t', [[dt]], columns: ['t']) }
check(e && e.message.include?('row 1'), "2: a DateTime with a sub-microsecond fraction is refused (#{e&.message})")
e = raised(SmartWire::LoadValueError) { c.load_rows('icx_rb_b2_dt', [[DateTime.new(2024, 1, 2, 3, 4, Rational(5_000_001, 1_000_000))]], columns: ['t']) }
check(e.nil? && fake.files.last == "2024-01-02 03:04:05.000001\n", "2: a DateTime with whole microseconds loads (#{fake.files.last.inspect})")
# (review of PR #1121) No part of a value in an exception: the year of a
# refused date is not named.
e = raised(SmartWire::LoadValueError, 'the year is outside 1..9999') { c.load_rows('icx_rb_b2_y', [[Date.new(12_345, 1, 1)]], columns: ['d']) }
check(e && !e.message.include?('12345'), "2: a year outside 1..9999 is refused, and the text holds no year (#{e&.message})")
e = raised(SmartWire::LoadValueError, 'row 1, column X') { c.load_rows('icx_rb_b2_t', [[Object.new]], columns: ['x']) }
check(e && !fake.tables.key?("#{S}.ICX_RB_B2_T"), '2: a value of another type names the row and the column')
n_ins = fake.inserts.size
r = c.load_rows('icx_rb_b2_ex', [])
check(r.sent.zero? && r.inserted.zero? && fake.inserts.size == n_ins, "2: a load of no row into an existing table sends no INSERT (#{r.inspect})")
c.close
fake.close
puts 'ok 2 existing table: encodings and value refusals'

# ---- 3 max_errors: one bad row fails, max_errors 1 counts it ---------------------
fake = FakeLoad.new
c = connect_load(fake)
err = nil
out = stderr_of { err = raised(SmartWire::BadRowsError) { c.load_rows('icx_rb_b2_mx', [[1, 'ok'], [2, 'BAD'], [3, 'ok']], columns: %w[id v]) } }
check(err && err.message.include?('row 2 (column V') && err.bad_rows.size == 1 && err.sent == 3,
      "3: max_errors 0: one bad row fails the load and names it (#{err&.message.inspect})")
check(!err.message.include?('bad value') && !err.message.include?('"BAD"'), '3: the message holds no server reason and no value')
check(err.bad_rows.first[:reason].include?('bad value') && err.message.include?('rolled back'), '3: the reason is in bad_rows')
check(!fake.tables.key?("#{S}.ICX_RB_B2_MX"), '3: the table that the load created does not stay')
check(!out.include?('BAD'), "3: no value on stderr (#{out.inspect})")
check(c.query('select 7').rows == [['7']] && !c.in_transaction?, '3: the connection stays usable')
out = stderr_of { r = c.load_rows('icx_rb_b2_mx', [[1, 'ok'], [2, 'BAD'], [3, 'ok']], columns: %w[id v], max_errors: 1) }
check(r.inserted == 2 && r.rejected == 1 && r.bad_rows.first[:row] == 2, "3: max_errors 1 counts the bad row (#{r.inspect})")
check(out.include?('WARNING') && out.include?('row 2') && !out.include?('bad value') && !out.include?('BAD'),
      "3: the WARNING names the row only (#{out.inspect})")
# A server that ignores MAXERRORS: one row less and no log.
fake.insert_hook = lambda do |sql, sock, f|
  f.read_file(sock, sql[/EXTERNAL '([^']*)'/, 1])
  sock.write(done('INSERT 0 1') + ready)
  true
end
e = raised(SmartWire::BadRowsError, 'no bad row is logged') { c.load_rows('icx_rb_b2_mx', [[4, 'a'], [5, 'b']]) }
check(e, '3: a server that drops a row in silence is caught')
fake.insert_hook = lambda do |sql, sock, f|
  f.read_file(sock, sql[/EXTERNAL '([^']*)'/, 1])
  sock.write(done('INSERT 0 3') + ready)
  true
end
check(raised(SmartWire::Error, 'but 2 were sent') { c.load_rows('icx_rb_b2_mx', [[4, 'a'], [5, 'b']]) }, '3: inserted > sent is an error')
fake.insert_hook = lambda do |sql, sock, f|
  f.read_file(sock, sql[/EXTERNAL '([^']*)'/, 1])
  sock.write(done('SELECT') + ready)
  true
end
check(raised(SmartWire::Error, "not 'INSERT 0 <rows>'") { c.load_rows('icx_rb_b2_mx', [[4, 'a']]) }, '3: a tag that is not INSERT is an error')
c.close
fake.close
puts 'ok 3 max_errors'

# ---- 4 ERROR CODE: a server error keeps its SQLSTATE -----------------------------
fake = FakeLoad.new
fake.add_table(S, 'ICX_RB_B2_EC', [%w[ID INTEGER], ['V', 'NVARCHAR(5)']])
fake.insert_hook = lambda do |sql, sock, f|
  f.read_file(sock, sql[/EXTERNAL '([^']*)'/, 1])
  dir = sql[/LOGDIR '([^']*)'/, 1]
  log = "Found bad records\n\n  1: 2(9) [2, NVARCHAR(5)] bad value, \"x\"[|]\n"
  sock.write(f.log_frame(dir, 'L', log) + msg('E', "ERROR:  Query was cancelled.\n\0") + ready)
  true
end
c = connect_load(fake)
e = raised(SmartWire::Error) { c.load_rows('icx_rb_b2_ec', [[1, 'a'], [2, 'b']], max_errors: 5) }
check(e && !e.is_a?(SmartWire::BadRowsError) && e.sqlstate == '57014' && e.bad_rows&.size == 1,
      "4: one bad row, max_errors 5, a server error 57014: the caller sees 57014 with the bad rows (#{e.inspect} #{e&.sqlstate})")
e = raised(SmartWire::BadRowsError) { c.load_rows('icx_rb_b2_ec', [[1, 'a'], [2, 'b']], max_errors: 0) }
check(e, '4: with max_errors 0 the same answer is the bad-rows error')
c.close
fake.close
puts 'ok 4 ERROR CODE rule'

# ---- 5 transactions ------------------------------------------------------------------
fake = FakeLoad.new
c = connect_load(fake, autocommit: false)
c.load_rows('icx_rb_b2_tx', [[1]], columns: ['a'])
check(c.in_transaction? && !fake.statements.include?('COMMIT'), '5: with autocommit false the load never commits')
c.rollback
check(!fake.tables.key?("#{S}.ICX_RB_B2_TX"), '5: the caller rollback removes the table and the rows')
# The server does not read the file: the created table is dropped in the caller's transaction.
fake.insert_hook = ->(_sql, sock, _f) { sock.write(done('INSERT 0 1') + ready) || true }
e = raised(SmartWire::Error, 'did not read the client file') { c.load_rows('icx_rb_b2_tx2', [[1]], columns: ['a']) }
check(e && e.message.include?('call rollback'), "5: the message names rollback (#{e&.message.inspect})")
check(fake.statements.last == %(DROP TABLE "#{S}"."ICX_RB_B2_TX2") && !fake.tables.key?("#{S}.ICX_RB_B2_TX2"),
      '5: the helper drops the table that it created in the caller transaction')
c.rollback
fake.insert_hook = nil
c.autocommit = true
# Inside Client#transaction: the load runs in the block's transaction.
c.transaction { |tx| tx.load_rows('icx_rb_b2_tx3', [[1]], columns: ['a']) }
check(fake.statements.last(3).map { |s| s.split.first } == %w[CREATE INSERT COMMIT] && fake.tables.key?("#{S}.ICX_RB_B2_TX3"),
      '5: in a transaction block the load joins it, and the block commits')
c.close
fake.close
puts 'ok 5 transactions'

# ---- 6 names ------------------------------------------------------------------------
fake = FakeLoad.new
c = connect_load(fake)
c.load_rows(' icx_rb_b2_straße ', [{ 'id' => 1, ' Name ' => 'a' }])
check(fake.tables["#{S}.ICX_RB_B2_STRAßE"][:cols].map(&:first) == %w[ID NAME], '6: plain names fold (ß stays) and lose their blanks')
c.load_rows('"icx_Rb_B2_q"', [[1]], columns: ['"MixedCol"'], schema: '"OTHER"')
check(fake.tables.key?('OTHER.icx_Rb_B2_q') && fake.tables['OTHER.icx_Rb_B2_q'][:cols] == [%w[MixedCol BIGINT]], '6: quoted names keep their case')
c.load_rows('"a.b"', [[1]], columns: ['"x""y"'])
check(fake.tables.key?("#{S}.a.b") && fake.tables["#{S}.a.b"][:cols][0][0] == 'x"y', '6: a quoted name may hold a dot and a doubled quote')
n = fake.statements.size
[['sales.orders', 'a plain name must not hold a dot'], ['""', 'must not be empty'], ['a"b', 'must not hold a double quote'],
 ['abc"', 'must not hold a double quote'], ['"abc', 'quoted name must start and end'], ['"a"b"', 'quoted name must start and end']].each do |name, part|
  check(raised(SmartWire::LoadArgumentError, part) { c.load_rows(name, [[1]], columns: ['a']) }, "6: the table #{name.inspect} is refused")
  check(raised(SmartWire::LoadArgumentError, part) { c.load_rows('t', [[1]], columns: [name]) }, "6: the column #{name.inspect} is refused")
end
check(raised(SmartWire::LoadArgumentError, 'dot') { c.load_rows('t', [[1]], columns: ['a'], schema: 's.x') }, '6: a dotted schema is refused')
check(raised(SmartWire::LoadArgumentError, 'dot') { c.load_rows('t', [{ 'a.b' => 1 }]) }, '6: a dotted mapping key is refused')
check(raised(SmartWire::LoadArgumentError, 'given twice') { c.load_rows('t', [[1, 2]], columns: %w[a a]) }, '6: a column twice is refused')
check(raised(SmartWire::LoadArgumentError, 'the same name') { c.load_rows('t', [[1, 2]], columns: %w[a A]) }, '6: a and A are one column')
check(raised(SmartWire::LoadArgumentError, 'the same name') { c.load_rows('t', [{ 'a' => 1, 'A' => 2 }]) }, '6: mapping keys a and A are one column')
check(fake.statements.size == n, '6: a refused name sends nothing (no read either)')
fake.server_case = 'NOSUCHCASE'
c2 = connect_load(fake)
n = writes(fake).size
check(raised(SmartWire::CatalogError, 'NOSUCHCASE') { c2.load_rows('t', [[1]], columns: ['a']) }, '6: an unknown identifier_case is the catalog error')
check(writes(fake).size == n, '6: ... before any BEGIN, CREATE or INSERT')
c2.close
fake.server_case = 'LOWERCASE'
c3 = connect_load(fake)
c3.load_rows('ICX_RB_B2_LOW', [[1]], columns: ['ID'])
check(fake.tables.key?("#{S}.icx_rb_b2_low") && fake.tables["#{S}.icx_rb_b2_low"][:cols][0][0] == 'id', '6: a LOWERCASE server folds to lower case')
c3.close
c.close
fake.close
puts 'ok 6 names'

# ---- 7 arguments and shapes: refused before any statement ------------------------
fake = FakeLoad.new
fake.add_table(S, 'ICX_RB_B2_V', [%w[A INTEGER]], type: 'VIEW')
fake.add_table(S, 'ICX_RB_B2_TMP', [%w[A INTEGER]], type: 'TEMP TABLE')
c = connect_load(fake)
[[-> { c.load_rows('t', [[1]], columns: ['a'], create: 'always') }, 'create must be'],
 [-> { c.load_rows('t', [[1]], columns: ['a'], max_errors: -1) }, 'max_errors'],
 [-> { c.load_rows('t', [[1]], columns: ['a'], max_errors: 1.5) }, 'max_errors'],
 [-> { c.load_rows('t', 'abc') }, 'rows must be'],
 [-> { c.load_rows('t', [[1, 2]], columns: ['a']) }, 'row 1 has 2 values'],
 [-> { c.load_rows('t', [{ 'a' => 1 }, { 'b' => 1 }]) }, 'row 2 has the keys'],
 [-> { c.load_rows('t', [{ 'a' => 1 }, [1]]) }, 'row 2 is not a Hash'],
 [-> { c.load_rows('t', [[1]], columns: [['a', 'INT); DROP TABLE x; --']]) }, 'is not a column type'],
 [-> { c.load_rows('t', [[1]], columns: []) }, 'must not be empty'],
 [-> { c.load_rows('t', [[1]]) }, 'pass columns'],
 [-> { c.load_rows('t', [], columns: ['a']) }, 'has no value to take its type from'],
 [-> { c.load_rows('icx_rb_b2_v', [[1]]) }, 'is a VIEW, not a table']].each do |call, part|
  check(raised(SmartWire::LoadArgumentError, part, &call), "7: refused: #{part}")
end
check(raised(SmartWire::ObjectNotFoundError, 'create is never') { c.load_rows('t', [[1]], columns: ['a'], create: 'never') }, '7: create never')
check(writes(fake).empty?, "7: no statement that writes was sent (#{writes(fake).inspect})")
r = c.load_rows('icx_rb_b2_tmp', [[5]])
check(r.inserted == 1, '7: a TEMP TABLE takes the load')
r = c.load_rows('icx_rb_b2_empty', [], columns: [%w[a INTEGER]])
check(r.created && r.sent.zero? && fake.tables["#{S}.ICX_RB_B2_EMPTY"][:cols] == [%w[A INTEGER]], '7: an empty load with types creates the table')
c.close
fake.close
puts 'ok 7 arguments and shapes'

# ---- 8 escapes: every special text loads back exactly ----------------------------
fake = FakeLoad.new
c = connect_load(fake)
specials = [nil, '', '\\', '|', "\r", "\n", '\\N', "a\r\nb|c\\d", 'N']
c.load_rows('icx_rb_b2_esc', specials.map.with_index { |v, i| [i, v] }, columns: [%w[k INTEGER], ['v', 'NVARCHAR(20)']])
back = fake.rows_of(S, 'ICX_RB_B2_ESC').sort_by { |h| h['K'].to_i }.map { |h| h['V'] }
check(back == specials, "8: NULL, empty, backslash, delimiter, CR, LF and the NULL-marker text load back (#{back.inspect})")
c.close
fake.close
puts 'ok 8 escapes'

# ---- 9 CSV ---------------------------------------------------------------------------
Dir.mktmpdir('rb_b2_csv_') do |dir|
  fake = FakeLoad.new
  c = connect_load(fake)
  csv = File.join(dir, 'a.csv')
  File.binwrite(csv, "\xEF\xBB\xBFid,name,amt,day,note\r\n1,a,1.50,2024-01-02,\"x,y\"\r\n\r\n2,,2.25,2024-13-45,\"\"\n" \
                     "3,\"multi\nline\",3,2024-02-03,\"say \"\"hi\"\"\"\n4,d,7,,last")
  r = c.load_csv('icx_rb_b2_csv', csv)
  cols = fake.tables["#{S}.ICX_RB_B2_CSV"][:cols]
  check(cols == [%w[ID BIGINT], ['NAME', 'NVARCHAR(10)'], ['AMT', 'NUMERIC(3,2)'], ['DAY', 'NVARCHAR(10)'], ['NOTE', 'NVARCHAR(8)']],
        "9: BOM stripped, header names, types from EVERY row (2024-13-45 is text) (#{cols.inspect})")
  got = fake.rows_of(S, 'ICX_RB_B2_CSV')
  check(r.inserted == 4 && got[1]['NAME'].nil? && got[1]['NOTE'] == '' && got[2]['NAME'] == "multi\nline" &&
        got[2]['NOTE'] == 'say "hi"' && got[0]['NOTE'] == 'x,y' && got[3]['DAY'].nil?,
        "9: quoted fields, unquoted empty = NULL, quoted empty = '' (#{got.inspect})")
  # A bad row names its CSV line, also after an empty line and a quoted line break.
  bad = File.join(dir, 'bad.csv')
  File.write(bad, "a,b\n1,x\n\n2,\"two\nlines\"\n3,BAD\n4,y\n")
  e = raised(SmartWire::BadRowsError) { c.load_csv('icx_rb_b2_csv2', bad) }
  check(e && e.bad_rows.first[:row] == 3 && e.bad_rows.first[:line] == 6 && e.message.include?('row 3 line 6'),
        "9: the bad row names its CSV line (#{e&.message.inspect})")
  # columns: replaces the header; header: false.
  noh = File.join(dir, 'noh.csv')
  File.write(noh, "1;x\n2;y\n")
  c.load_csv('icx_rb_b2_csv3', noh, header: false, delimiter: ';', columns: [%w[k INTEGER], 'v'])
  check(fake.tables["#{S}.ICX_RB_B2_CSV3"][:cols] == [%w[K INTEGER], ['V', 'NVARCHAR(1)']], '9: header false with columns:')
  [["a,a\n1,2\n", 'given twice'], ["a,A\n1,2\n", 'the same name'], ["a,\n1,2\n", 'empty name'], ["a,b\n1\n", 'line 2 has 1 fields'],
   ["a\n\"x\"y\n", 'follows a closing quote'], ["a\n\"open\n", 'no closing quote'], ['', 'no header line'],
   ["s.t\n1\n", 'dot']].each_with_index do |(text, part), i|
    f = File.join(dir, "e#{i}.csv")
    File.write(f, text)
    n = writes(fake).size
    e = raised(SmartWire::LoadArgumentError, part) { c.load_csv("icx_rb_b2_e#{i}", f) }
    check(e && writes(fake).size == n, "9: CSV refused before any write: #{part}")
  end
  e = raised(SmartWire::LoadArgumentError, 'follows a closing quote') { c.load_csv('icx_rb_b2_e', File.join(dir, 'e4.csv')) }
  check(e && !e.message.include?('"y"') && !e.message.include?("'y'"), '9: the CSV error names no character of the data')
  check(raised(SmartWire::LoadArgumentError, 'not UTF-8') do
    File.binwrite(File.join(dir, 'l1.csv'), "a\n\xE9\n")
    c.load_csv('icx_rb_b2_l1', File.join(dir, 'l1.csv'))
  end, '9: a file that is not UTF-8 is refused')
  check(raised(SmartWire::LoadArgumentError, 'delimiter must be one character') { c.load_csv('t', csv, delimiter: "\n") }, '9: delimiter LF is refused')
  check(raised(SmartWire::LoadArgumentError, 'must differ') { c.load_csv('t', csv, quote: ',') }, '9: quote = delimiter is refused')
  c.close
  fake.close
end
puts 'ok 9 CSV'

# ---- 10 the rules are data ------------------------------------------------------
fake = FakeLoad.new
c = connect_load(fake)
doc = JSON.parse(File.read(SmartWire::Load::FILE))
doc['type_rules'] << { 'rule_order' => 85, 'is_active' => true, 'min_nps' => '7.2', 'max_nps' => nil, 'kind' => 'text',
                       'template' => 'VARCHAR({max_chars})', 'limits' => [{ 'stat' => 'max_chars', 'max' => 5 }] }
orig = SmartWire::Load::DOCS[SmartWire::Load::FILE]
SmartWire::Load::DOCS[SmartWire::Load::FILE] = SmartWire::Load.check_document(doc, 'test')
begin
  c.load_rows('icx_rb_b2_rule', [['abc']], columns: ['t'])
ensure
  SmartWire::Load::DOCS[SmartWire::Load::FILE] = orig
end
check(fake.tables["#{S}.ICX_RB_B2_RULE"][:cols] == [['T', 'VARCHAR(3)']], '10: an inserted type rule row changes the CREATE TABLE')
# TYPE-RULE MESSAGE: "no type rule fits" names the limits, never a value of
# the column (min_value and max_value are field values).
big = 10**39 + 4_242 # 40 digits
e = raised(SmartWire::LoadRulesError, 'no type rule') { c.load_rows('icx_rb_b2_big', [[big]], columns: ['n']) }
check(e && !e.message.include?(big.to_s[0, 12]) && !e.message.include?('4242') && !e.message.include?('min_value') &&
      !e.message.include?('max_value') && e.message.include?('precision=40'),
      "10: a 40-digit integer: the error names precision, not the value (#{e&.message})")
# RULE KEYS: a value that the reader does not know is an error, never a default.
[['csv_rules', 'encoding', 'latin1', 'encoding'], ['csv_rules', 'quoted_empty', 'zero', 'quoted_empty'],
 ['csv_rules', 'record_ends', ["\n"], 'record_ends'], ['csv_rules', 'new_key', 1, 'new_key'],
 ['escape_rules', 'other', 'x', 'other']].each do |sec, key, value, part|
  d = JSON.parse(File.read(SmartWire::Load::FILE))
  d[sec][key] = value
  check(raised(SmartWire::LoadRulesError, part) { SmartWire::Load.check_document(d, 'test') }, "10: #{sec}.#{key} #{value.inspect} is refused")
end
d = JSON.parse(File.read(SmartWire::Load::FILE))
d['column_encodings'][0]['encoding'] = 'ebcdic'
check(raised(SmartWire::LoadRulesError, 'ebcdic') { SmartWire::Load.check_document(d, 'test') }, '10: an unknown column encoding is refused')
d = JSON.parse(File.read(SmartWire::Load::FILE))
d['text_rules'][0]['kind'] = 'bytes'
check(raised(SmartWire::LoadRulesError, 'bytes') { SmartWire::Load.check_document(d, 'test') }, '10: a text rule of an unknown kind is refused')
# RULE KEYS, contract 7.5 rule 11 (review of PR #1121): the five checks of
# the reference reader. Each bad copy raises LoadRulesError when it is read.
rk = lambda do |label, part, &edit|
  d = JSON.parse(File.read(SmartWire::Load::FILE))
  edit.call(d)
  check(raised(SmartWire::LoadRulesError, part) { SmartWire::Load.check_document(d, 'test') }, "10: rule 11: #{label} is refused")
end
rk.call("a type_rules limit with the stat 'min_valu'", 'min_valu') do |d|
  d['type_rules'].find { |r| r['template'] == 'BIGINT' }['limits'][0]['stat'] = 'min_valu'
end
rk.call('a type_rules limit with the key lo', 'lo') do |d|
  d['type_rules'].find { |r| r['template'] == 'BIGINT' }['limits'][0]['lo'] = 1
end
rk.call("the template 'NUMERIC({precison},0)'", 'precison') do |d|
  d['type_rules'].find { |r| r['template'] == 'NUMERIC({precision},0)' }['template'] = 'NUMERIC({precison},0)'
end
rk.call("the using_options value '{log_dir}'", 'log_dir') do |d|
  d['using_options'].find { |r| r['option'] == 'LOGDIR' }['value'] = '{log_dir}'
end
rk.call("value_refusals.ignore_case 'yes'", 'ignore_case') do |d|
  d['value_refusals'][0]['ignore_case'] = 'yes'
end
rk.call("escape_rules.escape '\\\\' (2 characters)", 'escape') do |d|
  d['escape_rules']['escape'] = '\\\\'
end
# The same five values in a row that is switched off are accepted.
d = JSON.parse(File.read(SmartWire::Load::FILE))
d['type_rules'] << { 'rule_order' => 98, 'is_active' => false, 'kind' => 'integer', 'template' => 'NUMERIC({precison},0)',
                     'limits' => [{ 'stat' => 'min_valu', 'lo' => 1 }] }
d['using_options'] << { 'rule_order' => 98, 'is_active' => false, 'option' => 'X', 'value' => '{log_dir}' }
d['value_refusals'] << { 'rule_order' => 98, 'is_active' => false, 'format_type_pattern' => '^X', 'text_pattern' => 'x', 'ignore_case' => 'yes' }
ok = begin
  SmartWire::Load.check_document(d, 'test')
rescue SmartWire::LoadRulesError => e
  warn "  (got #{e.message})"
  nil
end
check(ok, '10: rule 11: inactive rows with these values are accepted')
# RULE KEYS AND is_active: the strict check applies to active rows. A row
# that is switched off may name a value that the driver does not implement
# yet (team rule: keep unused rows, switched off).
[['text_rules', { 'rule_order' => 99, 'is_active' => false, 'kind' => 'bytes', 'pattern' => '^x$' }, 'bytes'],
 ['type_rules', { 'rule_order' => 99, 'is_active' => false, 'kind' => 'interval', 'template' => 'INTERVAL', 'limits' => [] }, 'interval'],
 ['kind_merge', { 'rule_order' => 99, 'is_active' => false, 'kinds' => %w[integer uuid], 'result' => 'uuid' }, 'uuid'],
 ['column_encodings', { 'rule_order' => 99, 'is_active' => false, 'format_type_pattern' => '^X', 'encoding' => 'ebcdic' }, 'ebcdic'],
 ['float_text_rules', { 'rule_order' => 99, 'is_active' => false, 'format_type_pattern' => '^X', 'form' => 'hex' }, 'hex']].each do |sec, row, part|
  d = JSON.parse(File.read(SmartWire::Load::FILE))
  d[sec] << row
  ok = begin
    SmartWire::Load.check_document(d, 'test')
  rescue SmartWire::LoadRulesError => e
    warn "  (got #{e.message})"
    nil
  end
  check(ok, "10: an inactive #{sec} row with #{part.inspect} is accepted")
  d = JSON.parse(File.read(SmartWire::Load::FILE))
  d[sec] << row.merge('is_active' => true)
  check(raised(SmartWire::LoadRulesError, part) { SmartWire::Load.check_document(d, 'test') }, "10: the same #{sec} row, active, is refused")
end
# csv_rules.strip_bom is honoured for both values: false keeps the BOM in
# the first header name.
Dir.mktmpdir('rb_b2_bom_') do |dir|
  bom = File.join(dir, 'bom.csv')
  File.binwrite(bom, "\xEF\xBB\xBF\"a\"\n1\n")
  d = JSON.parse(File.read(SmartWire::Load::FILE))
  d['csv_rules']['strip_bom'] = false
  SmartWire::Load::DOCS[SmartWire::Load::FILE] = SmartWire::Load.check_document(d, 'test')
  begin
    e = raised(SmartWire::LoadArgumentError) { c.load_csv('icx_rb_b2_bom', bom) }
  ensure
    SmartWire::Load::DOCS[SmartWire::Load::FILE] = orig
  end
  check(e && e.message.include?('"'), "10: strip_bom false: the BOM stays, so the first header field is BOM + \"a\", a plain name with a quote (#{e&.message})")
  r = c.load_csv('icx_rb_b2_bom', bom)
  check(r.inserted == 1 && fake.tables["#{S}.ICX_RB_B2_BOM"][:cols] == [%w[A BIGINT]],
        "10: strip_bom true: the BOM goes, and the CSV-quoted header a loads A (#{r.inserted} #{fake.tables["#{S}.ICX_RB_B2_BOM"][:cols].inspect})")
end
check(File.binread(SmartWire::Load::FILE) == File.binread(File.expand_path('../../bulk-load.json', __dir__)),
      '10: lib/smartwire/bulk-load.json is a byte-equal copy of smartwire-drivers/bulk-load.json')
c.close
fake.close
puts 'ok 10 the rules are data'

# ---- 11 the sparse line map ------------------------------------------------------
m = SmartWire::Load::LineMap.new
(1..1000).each { |k| m.add(k, k + 1) }
(1001..2000).each { |k| m.add(k, k + 3) }
check(m.size == 2 && m.line(1) == 2 && m.line(1000) == 1001 && m.line(1001) == 1004 && m.line(2000) == 2003,
      "11: the line map keeps one entry per change, not per record (#{m.size})")
puts 'ok 11 sparse line map'

check(work_dirs.empty?, "no work directory is left (#{work_dirs.inspect})")
finish!
