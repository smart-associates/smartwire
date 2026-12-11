#!/usr/bin/env ruby
# Test for #983, part 6: session settings from the shared catalog (#102,
# docs/session-settings.md), as the Python, .NET and JDBC drivers.
# - The shipped copy lib/smartwire/session-settings.json equals the source
#   smartwire-drivers/session-settings.json (copy gate).
# - Names, aliases, unknown and inactive rows, names given twice.
# - Every type: good values, bad values and limits; the number literal.
# - Quoting: a value never leaves its literal.
# - Precedence: machine < user < environment < connect; a target section
#   wins over [default]; two target sections are an error.
# - File trust (POSIX): owner uid, group- and world-writable, links.
# - The site catalog: it switches a row off and adds a row (no code
#   change); its load rules; its trust check; a missing or bad file.
# - connect: SETs in rule_order; no setting, no extra statement; a failed
#   SET fails the connect and closes the socket; a bad value fails before
#   any socket.
# - query_timeout: cancel, 57014, the connection stays usable; each_row
#   timeout: replaces it, 0 = no limit; a timeout during COMMIT names the
#   outcome; no cancel key fails before the send.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'tmpdir'
require 'fileutils'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4
S = SmartWire::Session
SE = SmartWire::Session::SettingError
# The test files belong to the uid that runs the test (not root on CI).
S.machine_file_owner_uid = Process.euid

def raises(word)
  yield
  check(false, "must raise (#{word})")
  nil
rescue SE => e
  check(e.message.include?(word), "#{word.inspect} not in: #{e.message}")
  e
end

DIR = Dir.mktmpdir('i983_session')
at_exit { FileUtils.rm_rf(DIR) }
BASE_ENV = { 'SMARTWIRE_SESSION_MACHINE_FILE' => '', 'SMARTWIRE_SESSION_USER_FILE' => '' }.freeze
def env(extra = {}) = BASE_ENV.merge(extra)

def write(name, text, mode: 0o644)
  path = File.join(DIR, name)
  File.write(path, text)
  File.chmod(mode, path)
  path
end

# ---- 1. the copy gate ----------------------------------------------------------------
src = File.expand_path('../../session-settings.json', __dir__)
check(File.binread(src) == File.binread(S::CATALOG_FILE),
      'lib/smartwire/session-settings.json differs from smartwire-drivers/session-settings.json: copy it again')

# ---- 2. names --------------------------------------------------------------------------
check(S.normalise(' Time-Zone.x y ') == 'time_zone_x_y', 'normalise')
idx = S.load_catalog(env)
check(idx['timezone'].equal?(idx['time_zone']) && idx['statement_timeout']['name'] == 'query_timeout', 'aliases')
raises("unknown session setting 'nope' (from t)") { S.lookup(idx, 'nope', 't') }
raises("session setting 'datestyle' is not enabled") { S.lookup(idx, 'datestyle', 't') }
raises("is given twice in connect(session: ...) (as 'TimeZone' and 'time_zone')") do
  S.resolve('h', 5480, 'D', { 'TimeZone' => 'UTC', 'time_zone' => 'UTC' }, env)
end

# ---- 3. values ----------------------------------------------------------------------------
lit = ->(name, v) { S.to_literal(idx[name], v, 't') }
check(lit.call('show_deleted_records', 'On') == [true, 'TRUE'] && lit.call('serializable', false) == [false, 'FALSE'], 'bool')
raises('is not true/false') { lit.call('serializable', 'maybe') }
raises('a int value is needed') { lit.call('inlist_threshold', true) }
check(lit.call('inlist_threshold', ' 2 ') == [2, '2'] && lit.call('inlist_threshold', 2_147_483_647)[1] == '2147483647', 'int limits')
raises('less than the minimum 2') { lit.call('inlist_threshold', 1) }
raises('more than the maximum') { lit.call('inlist_threshold', 2_147_483_648) }
raises('is not a decimal integer') { lit.call('inlist_threshold', '1.5') }
raises('does not fit in a 64-bit integer') { lit.call('max_query_restarts', '9' * 20) }
raises('too long for a number') { lit.call('max_query_restarts', '1' * 65) }
check(lit.call('factrel_size_threshold', '1500') == [1500.0, '1500'], 'number integral')
check(lit.call('factrel_size_threshold', '1e15')[1] == '1e15', "1e15: #{lit.call('factrel_size_threshold', '1e15')}")
check(lit.call('factrel_size_threshold', '1.5e20')[1] == '1.5e20', '1.5e20')
check(lit.call('factrel_size_threshold', '1234.5')[1] == '1.2345e3', "1234.5: #{lit.call('factrel_size_threshold', '1234.5')[1]}")
check(S.number_literal(1e-7) == '1e-7' && S.number_literal(2.5e-10) == '2.5e-10' && S.number_literal(-1.5e20) == '-1.5e20',
      "small numbers: #{S.number_literal(1e-7)} #{S.number_literal(2.5e-10)}")
raises('is not a decimal number') { lit.call('factrel_size_threshold', '0x10') }
raises('is not a finite number') { lit.call('factrel_size_threshold', '1e999') }
raises('less than the minimum 1000') { lit.call('factrel_size_threshold', '999') }
check(lit.call('priority', 'low') == %w[LOW LOW], 'enum')
raises('is not one of LOW, NORMAL, HIGH, CRITICAL') { lit.call('priority', 'urgent') }
check(lit.call('client_application_name', 'ETL 1') == ['ETL 1', "'ETL 1'"], 'string')
raises('only printable ASCII') { lit.call('client_application_name', 'zażółć') }
raises('more than the maximum 512') { lit.call('client_application_name', 'x' * 513) }
raises('a string is needed') { lit.call('client_application_name', 5) }
check(lit.call('time_zone', 'europe/warsaw') == ['Europe/Warsaw', "'Europe/Warsaw'"], 'zone: canonical spelling')
check(lit.call('time_zone', 'utc') == ['UTC', "'UTC'"] && lit.call('time_zone', 'Etc/UTC')[0] == 'Etc/UTC', 'UTC')
['+05:30', 'GMT+2', 'Etc/GMT-3', '5', 'UTC+1'].each { |z| raises('is an offset') { lit.call('time_zone', z) } }
raises('is not a time zone name') { lit.call('time_zone', 'Mars/Olympus') }
check(lit.call('query_timeout', '30') == [30, '30'], 'query_timeout')
raises('less than the minimum 0') { lit.call('query_timeout', -1) }

# ---- 4. quoting -----------------------------------------------------------------------------
evil = "x'; DROP TABLE t; --"
_row, sql, = S.statements(S.resolve('h', 5480, 'D', { 'client_application_name' => evil }, env)).first
check(sql == "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'", "one literal: #{sql}")
check(SmartWire.statement_heads(sql) == ['SET'], 'the statement has no second statement')
# (#1026 M1) String#sub reads \' \` \& \0 and \\ in its replacement as
# back-references: "\'" put the text AFTER {value} (the closing quote) into
# the statement, so the value ended the literal and injected a statement.
["\\'; DROP TABLE t; --", "\\`; DROP TABLE t; --", "a\\&b", "a\\0b", "a\\\\'b"].each do |v|
  _row, sql, = S.statements(S.resolve('h', 5480, 'D', { 'client_application_name' => v }, env)).first
  want = "SET CLIENT_APPLICATION_NAME TO '#{v.gsub("'", "''")}'"
  check(sql == want, "the value goes in verbatim: #{v.inspect} gave #{sql.inspect}")
  check(SmartWire.statement_heads(sql) == ['SET'], "one statement for #{v.inspect}: #{sql.inspect}")
end

# ---- 5. precedence and sections ---------------------------------------------------------
machine = write('machine.conf', <<~INI)
  # machine file
  [default]
  time_zone = UTC
  priority = low
  inlist_threshold = 10
  client_user_id = m

  [H:5480/d]
  priority = normal
INI
user = write('user.conf', <<~INI)
  ; user file
  [default]
  inlist_threshold = 20
  client_user_id = u
INI
e = env('SMARTWIRE_SESSION_MACHINE_FILE' => machine, 'SMARTWIRE_SESSION_USER_FILE' => user,
        'SMARTWIRE_SESSION_CLIENT-USER-ID' => 'e', 'SMARTWIRE_SESSION_CLIENT_ACCOUNTING_STRING' => 'acct')
r = S.resolve('h', 5480, 'D', { 'client_accounting_string' => 'conn' }, e)
got = r.to_h { |row, checked, _l, source| [row['name'], [checked, source]] }
check(got['priority'][0] == 'NORMAL' && got['priority'][1].include?('[H:5480/d]'), "target section wins: #{got['priority']}")
check(got['inlist_threshold'][0] == 20, "user over machine: #{got['inlist_threshold']}")
check(got['client_user_id'][0] == 'e', "environment over user: #{got['client_user_id']}")
check(got['client_accounting_string'][0] == 'conn', 'connect over environment')
check(got['time_zone'][0] == 'UTC', 'machine default stays')
check(r.map { |x| x[0]['rule_order'] } == r.map { |x| x[0]['rule_order'] }.sort, 'rule_order')
other = S.resolve('h', 5481, 'D', nil, e).to_h { |row, checked, *| [row['name'], checked] }
check(other['priority'] == 'LOW', 'another port: no target section')
two = write('two.conf', "[h:5480/d]\npriority = low\n[H:5480/D]\npriority = high\n")
raises('(line 1) and [H:5480/D] (line 3) both match') do
  S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => two))
end
check(S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => File.join(DIR, 'none.conf'))).empty?,
      'a missing file is not an error')
bad = write('bad1.conf', "priority = low\n")
raises('line 1: no [section] header') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => bad)) }
bad = write('bad2.conf', "[default]\n\npriority low\n")
raises("line 3: not 'key = value'") { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => bad)) }
bad = write('bad3.conf', "[default]\npriority = low\nPRIORITY = high\n")
raises("key 'priority' is given twice") { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => bad)) }
both = write('alias.conf', "[default]\ntimezone = UTC\n[h:5480/d]\ntime_zone = Europe/Warsaw\n")
z = S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => both)).first
check(z[1] == 'Europe/Warsaw', 'an alias in [default] and the name in the target section: no error, target wins')
raises('is not absolute') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_USER_FILE' => 'rel.conf')) }
nohome = S.default_paths({ 'HOME' => '' })
check(nohome[1].nil?, 'no HOME: no user file')

# ---- 6. file trust (POSIX) -------------------------------------------------------------
ww = write('ww.conf', "[default]\npriority = low\n", mode: 0o666)
File.chmod(0o666, ww)
raises('group-writable or world-writable') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => ww)) }
gw = write('gw.conf', "[default]\npriority = low\n", mode: 0o664)
File.chmod(0o664, gw)
raises('group-writable') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_USER_FILE' => gw)) }
S.machine_file_owner_uid = 12_345
raises("owned by uid #{Process.euid}, not root") { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => machine)) }
S.machine_file_owner_uid = Process.euid
if Process.euid.zero?
  foreign = write('foreign.conf', "[default]\npriority = low\n")
  File.chown(4242, nil, foreign)
  raises('owned by uid 4242, not the current user') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_USER_FILE' => foreign)) }
end
link = File.join(DIR, 'link.conf')
File.symlink(machine, link)
raises('is a symbolic link') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_MACHINE_FILE' => link)) }
FileUtils.mkdir_p(File.join(DIR, 'real'))
File.write(File.join(DIR, 'real', 's.conf'), "[default]\npriority = low\n")
File.symlink(File.join(DIR, 'real'), File.join(DIR, 'lnkdir'))
raises('its folder') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_USER_FILE' => File.join(DIR, 'lnkdir', 's.conf'))) }

# ---- 7. the site catalog -----------------------------------------------------------------
shipped = JSON.parse(File.read(S::CATALOG_FILE))
def catalog(rows) = JSON.generate('version' => 1, 'settings' => rows)
row = ->(over) { { 'rule_order' => 500, 'name' => 'x', 'aliases' => [], 'apply' => 'set', 'type' => 'bool', 'is_active' => true }.merge(over) }
off = shipped['settings'].find { |x| x['name'] == 'priority' }.merge('is_active' => false, 'reason_excluded' => 'site rule')
site = write('site.json', catalog([off, row.call('name' => 'enable_newthing', 'sql_template' => 'SET ENABLE_NEWTHING TO {value}')]))
se = env('SMARTWIRE_SESSION_CATALOG' => site)
raises("session setting 'priority' is not enabled: site rule") { S.resolve('h', 5480, 'D', { 'priority' => 'low' }, se) }
_r, sql, = S.statements(S.resolve('h', 5480, 'D', { 'enable-newthing' => 'yes' }, se)).first
check(sql == 'SET ENABLE_NEWTHING TO TRUE', "a site row adds a setting: #{sql.inspect}")
raises('the file does not exist') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_CATALOG' => File.join(DIR, 'no.json'))) }
raises('cannot read the session catalog') { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_CATALOG' => write('m.json', '{'))) }
[[{ 'apply' => 'client', 'name' => 'other_timer' }, 'apply=client is not implemented'],
 [{ 'sql_template' => 'SET A TO {value} {value}' }, 'exactly once'],
 [{ 'sql_template' => 'SELECT {value}' }, 'must start with SET'],
 [{ 'sql_template' => 'SET A TO {value}; DROP t' }, 'must not contain ";"'],
 [{ 'sql_template' => "SET A TO '{value}'" }, %(must not contain "'")],
 [{ 'sql_template' => 'SET A TO {value} -- x' }, 'must not contain "--"'],
 [{ 'type' => 'enum', 'allowed' => ['A B'], 'sql_template' => 'SET A TO {value}' }, 'is not a plain word'],
 [{ 'name' => 'tz2', 'aliases' => ['TimeZone'], 'sql_template' => 'SET A TO {value}' }, "the name 'timezone' is used by both"]].each do |over, word|
  raises(word) { S.resolve('h', 5480, 'D', nil, env('SMARTWIRE_SESSION_CATALOG' => write('r.json', catalog([row.call(over)])))) }
end
# A site row replaces a shipped row by the normalised name.
rename = shipped['settings'].find { |x| x['name'] == 'priority' }.merge('name' => 'Priority', 'allowed' => %w[LOW])
idx2 = S.load_catalog(env('SMARTWIRE_SESSION_CATALOG' => write('n.json', catalog([rename]))))
check(idx2['priority']['allowed'] == %w[LOW], 'a site row replaces by the normalised name')
File.chmod(0o666, site)
raises('world-writable') { S.resolve('h', 5480, 'D', nil, se) } # the trust check runs on every connect
File.chmod(0o644, site)

# ---- 8. connect ------------------------------------------------------------------------------
fake = FakeNps.new do |sql, c, f|
  case sql
  when /\ASET CLIENT_USER_ID TO 'refuse'/ then c.write(server_error('ERROR:  bad value'))
  when /\A(SET|ALTER)/i then c.write(done('SET VARIABLE') + ready)
  when 'NEVER'
    f.wait_cancel(5)
    c.write(server_error('ERROR:  Query was cancelled.'))
  when 'BEGIN' then c.write(done('BEGIN') + ready)
  when 'COMMIT'
    f.wait_cancel(5)
    c.write(server_error('ERROR:  Query was cancelled.'))
  when 'ROLLBACK' then c.write(done('ROLLBACK') + ready)
  else c.write(row_desc + data_row(1) + done + ready)
  end
end
ENV.update(BASE_ENV)
user_sql = -> { fake.seen.reject { |q| q.start_with?('set client_version', 'set nz_encoding', 'set DateStyle') } }
n = user_sql.call.size
c = connect(fake)
check(user_sql.call.size == n, 'no setting: no extra statement')
check(c.query_timeout.zero? && c.session_settings.empty?, 'defaults')
c.close
n = user_sql.call.size
c = connect(fake, session: { 'priority' => 'high', 'time_zone' => 'UTC', 'query_timeout' => '0.5'.to_i.to_s })
check(user_sql.call[n..] == ["SET TIME ZONE 'UTC'", 'ALTER SESSION SET PRIORITY TO HIGH'], "rule_order: #{user_sql.call[n..]}")
c.close
ENV['SMARTWIRE_SESSION_CLIENT_USER_ID'] = 'envuser'
n = user_sql.call.size
c = connect(fake)
check(user_sql.call[n..] == ["SET CLIENT_USER_ID TO 'envuser'"], 'the environment applies')
check(c.session_settings == [['client_user_id', 'envuser', 'environment SMARTWIRE_SESSION_*']], c.session_settings.inspect)
c.close
ENV.delete('SMARTWIRE_SESSION_CLIENT_USER_ID')
eof_before = fake.main_eof
begin
  connect(fake, session: { 'client_user_id' => 'refuse' })
  check(false, 'a failed SET must fail the connect')
rescue SE => e
  check(e.message.include?("session setting 'client_user_id' failed (from connect(session: ...)): ERROR:  bad value"), e.message)
end
sleep 0.2
check(fake.main_eof || eof_before, 'the failed SET closed the socket')
listener = TCPServer.new('127.0.0.1', 0)
begin
  SmartWire::Client.connect(host: '127.0.0.1', port: listener.addr[1], database: 'D', user: 'u', password: 'p',
                            session: { 'priority' => 'urgent' })
  check(false, 'a bad value must raise')
rescue SE => e
  check(e.message.include?('urgent'), e.message)
end
begin
  listener.accept_nonblock
  check(false, 'a bad session value opened a TCP connection')
rescue IO::WaitReadable
  nil
end
listener.close

# ---- 9. query_timeout ---------------------------------------------------------------------------
c = connect(fake, session: { 'statement_timeout' => '1' })
check(c.query_timeout == 1, "query_timeout from the alias: #{c.query_timeout}")
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
begin
  c.query('NEVER')
  check(false, 'NEVER must time out')
rescue SmartWire::QueryTimeoutError => e
  took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  check(e.sqlstate == '57014' && e.message.include?('query timeout expired'), e.message)
  check(took >= 0.9 && took < 4, "took #{took.round(2)} s")
end
check(fake.cancels.last == [4242, 0x5eed], 'the cancel carried the pid and key')
check(c.query('SELECT 1').rows == [['1']], 'the connection is in step after the timeout')
c.query_timeout = 0.3
check(c.each_row('SELECT 1', timeout: 0) { nil } == 1, 'each_row timeout: 0 = no limit')
begin
  c.each_row('NEVER') { nil }
  check(false, 'each_row uses query_timeout when timeout: is nil')
rescue SmartWire::QueryTimeoutError
  nil
end
# A timeout during COMMIT: the outcome, never a bare 57014.
c.query('BEGIN')
begin
  c.query('COMMIT')
  check(false, 'COMMIT must raise')
rescue SmartWire::CommitOutcomeUnknownError, SmartWire::TransactionRolledBackError => e
  check(%w[08007 40000].include?(e.sqlstate), "a timed-out COMMIT names its outcome: #{e.class} #{e.sqlstate}")
  check(c.last_commit_outcome == :unknown || c.last_commit_outcome == :rolled_back, c.last_commit_outcome.inspect)
rescue SmartWire::QueryTimeoutError => e
  check(false, "a timed-out COMMIT must not read as a plain timeout: #{e.message}")
end
check(!c.in_transaction?, 'no transaction after the timed-out COMMIT')
# No cancel key: the statement fails before the send.
c.instance_variable_set(:@backend_key, nil)
n = fake.seen.size
begin
  c.query('SELECT 1')
  check(false, 'no cancel key with a timeout must raise')
rescue SmartWire::Error => e
  check(e.message.include?('no cancel key') && fake.seen.size == n, e.message)
end
c.query_timeout = 0
check(c.query('SELECT 1').rows == [['1']], 'no timeout: no key needed')
begin
  c.query_timeout = -1
  check(false, 'a negative query_timeout must raise')
rescue SmartWire::Error => e
  check(e.message.include?('query_timeout'), e.message)
end
c.close

# (#1024, owner decision) The first statement of every session announces the
# client version. NPS 11.2 refuses JSON, JSONB and JSONPATH to a client that
# does not announce Release 11.2 or later ("Client does not support JSON
# datatype"). NPS 7.2 accepts the statement.
n = fake.seen.size
cv = connect(fake)
check(fake.seen[n] == "set client_version = 'Release 12.0.5.0'",
      "the first statement after the login sets CLIENT_VERSION: #{fake.seen[n].inspect}")
check(!cv.session_changed?, 'the CLIENT_VERSION of the connect is not a session change')
cv.close
fake.close
finish!
