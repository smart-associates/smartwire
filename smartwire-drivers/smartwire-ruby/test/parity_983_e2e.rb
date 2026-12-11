#!/usr/bin/env ruby
# Live #983 on real appliances: the transaction API and the failed state, a
# multi-statement script, a notice, a stream of a few thousand narrow rows
# with an early break and reuse, the pool, a batch insert, typed values for
# every type, session settings with SHOW, and query_timeout.
# Tables I983_* (dropped at the end). Small statements only (NPS 7.2).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby parity_983_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'bigdecimal'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
if hosts.empty? || user.nil? || password.nil? || db.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB'
  exit 2
end
# The session files of this machine must not change the test.
ENV['SMARTWIRE_SESSION_MACHINE_FILE'] = ''
ENV['SMARTWIRE_SESSION_USER_FILE'] = ''

$failures = 0
def check(cond, msg)
  if cond
    puts "  ok   #{msg}"
  else
    $failures += 1
    puts "  FAIL #{msg}"
  end
end

def expect(klass, label)
  yield
  check(false, "#{label}: no error")
rescue klass => e
  check(true, "#{label}: #{e.class} #{e.respond_to?(:sqlstate) ? e.sqlstate : ''}")
  e
end

TABLES = %w[I983_TX I983_S I983_B I983_T].freeze

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  opts = { host: host, user: user, password: password, database: db }
  c = SmartWire::Client.connect(**opts)
  count = ->(t) { c.query("SELECT COUNT(*) FROM #{t}").rows[0][0].to_i }
  begin
    TABLES.each { |t| c.query("DROP TABLE #{t} IF EXISTS") }

    # ---- transactions --------------------------------------------------------
    c.query('CREATE TABLE I983_TX (ID INT)')
    c.begin_transaction
    c.do('INSERT INTO I983_TX VALUES (1)')
    c.commit
    check(count.call('I983_TX') == 1 && !c.in_transaction?, 'begin + commit stores the row')
    c.begin_transaction
    c.do('INSERT INTO I983_TX VALUES (2)')
    c.rollback
    check(count.call('I983_TX') == 1, 'rollback drops the row')
    c.begin_transaction
    c.do('INSERT INTO I983_TX VALUES (3)')
    expect(SmartWire::Error, 'a failing statement in the transaction') { c.query('SELECT 1/0') }
    check(c.transaction_failed?, 'the transaction is failed')
    e = expect(SmartWire::TransactionAbortedError, 'the next statement') { c.query('SELECT 1') }
    check(e&.sqlstate == '25P02', 'it raises 25P02')
    e = expect(SmartWire::TransactionRolledBackError, 'commit of the failed transaction') { c.commit }
    check(e&.sqlstate == '40000', 'commit raises 40000')
    check(count.call('I983_TX') == 1 && !c.in_transaction?, 'the row of the failed transaction is not stored')
    v = c.transaction { |t| t.do('INSERT INTO I983_TX VALUES (4)'); :done }
    check(v == :done && count.call('I983_TX') == 2, 'transaction { } commits')
    begin
      c.transaction { |t| t.do('INSERT INTO I983_TX VALUES (5)'); raise ArgumentError }
    rescue ArgumentError
      nil
    end
    check(count.call('I983_TX') == 2, 'transaction { } rolls back on an error')
    c.autocommit = false
    c.do('INSERT INTO I983_TX VALUES (6)')
    check(c.in_transaction?, 'autocommit = false: the implicit BEGIN opened a transaction')
    c.rollback
    c.do('INSERT INTO I983_TX VALUES (7)')
    c.commit
    c.autocommit = true
    check(count.call('I983_TX') == 3, 'autocommit = false: rollback dropped 6, commit stored 7')

    # ---- multi-statement script and a notice ------------------------------------
    res = c.query_multi("INSERT INTO I983_TX VALUES (8); INSERT INTO I983_TX VALUES (9); \n" \
                        'DELETE FROM I983_TX WHERE ID = 9; SELECT COUNT(*) FROM I983_TX')
    check(res.map(&:update_count).first(3) == [1, 1, 1] && res.last.rows == [['4']],
          "query_multi: #{res.map(&:tag).inspect} #{res.last.rows.inspect}")
    got = []
    c.on_notice { |t| got << t }
    c.query('ROLLBACK')
    c.on_notice(nil)
    check(c.notices.any? { |t| t.include?('no transaction in progress') } && got == c.notices,
          "a notice reaches the caller: #{c.notices.inspect}")

    # ---- stream: a few thousand narrow rows, early break, reuse -------------------
    c.query('CREATE TABLE I983_S (N INT)')
    c.do("INSERT INTO I983_S SELECT X FROM (SELECT 1 AS X UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 " \
         'UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8) A')
    4.times { c.do('INSERT INTO I983_S SELECT N + (SELECT MAX(N) FROM I983_S) FROM I983_S') }
    c.do('INSERT INTO I983_S SELECT N + 128 FROM I983_S')
    c.do('INSERT INTO I983_S SELECT N + 256 FROM I983_S')
    c.do('INSERT INTO I983_S SELECT N + 512 FROM I983_S')
    c.do('INSERT INTO I983_S SELECT N + 1024 FROM I983_S')
    c.do('INSERT INTO I983_S SELECT N + 2048 FROM I983_S')
    total = count.call('I983_S')
    check(total == 4096, "#{total} rows to stream")
    rows = 0
    c.each_row('SELECT N FROM I983_S') { rows += 1 }
    check(rows == 4096, "each_row read #{rows} rows")
    seen = 0
    c.each_row('SELECT N FROM I983_S') { seen += 1; break if seen == 10 }
    check(seen == 10 && c.query('SELECT 1').rows == [['1']], 'early break after 10 rows; the connection is reused')
    s = c.each_row('SELECT N FROM I983_S ORDER BY N')
    first = s.first(3)
    check(first == [['1'], ['2'], ['3']] && s.closed? && count.call('I983_S') == 4096, 'RowStream#first(3), then reuse')

    # ---- batch insert ------------------------------------------------------------------
    c.query('CREATE TABLE I983_B (ID INT, NAME VARCHAR(10))')
    counts = c.execute_batch('INSERT INTO I983_B VALUES (?, ?)', (1..1500).map { |i| [i, "n'#{i}"] })
    check(counts.size == 1500 && counts.all?(1) && count.call('I983_B') == 1500, 'execute_batch: 1500 rows, one count each')
    check(c.query("SELECT NAME FROM I983_B WHERE ID = 7").rows == [["n'7"]], 'quotes bound safely')
    e = expect(SmartWire::Error, 'a batch with a value too long') do
      c.execute_batch('INSERT INTO I983_B VALUES (?, ?)', [[2001, 'ok'], [2002, 'x' * 50], [2003, 'ok']])
    end
    check(e&.message&.include?('set 2 of 3') && count.call('I983_B') == 1500, "all rolled back: #{e&.message}")
    st = c.prepare('SELECT NAME FROM I983_B WHERE ID = ?')
    check(st.query(1500).rows == [["n'1500"]], 'prepare + query')

    # ---- typed values for every type ------------------------------------------------------
    c.query('CREATE TABLE I983_T (I1 BYTEINT, I2 SMALLINT, I4 INTEGER, I8 BIGINT, N38 NUMERIC(38,10), N5 NUMERIC(5,2), ' \
            'R REAL, D DOUBLE PRECISION, B BOOLEAN, DT DATE, TM TIME, TS TIMESTAMP, TZ TIMETZ, IV INTERVAL, ' \
            'C CHAR(4), V VARCHAR(10), NC NCHAR(4), NV NVARCHAR(10), VB VARBINARY(10))')
    t = SmartWire::Client.connect(**opts, typed: true)
    vals = [-128, -32_768, 2_147_483_647, -9_223_372_036_854_775_808, BigDecimal('-1234567890123456789012345678.0123456789'),
            BigDecimal('-123.45'), 0.5, 0.1, true, Date.new(-43, 3, 15, Date::GREGORIAN), '23:59:59.5',
            Time.utc(2024, 2, 29, 10, 11, 12, 123_456), '10:00:00+02', '1 day 02:03:04', 'ab', 'xyz',
            'żó', '€uro', SmartWire::Blob.new("\x00\xFF'".b)]
    t.query(t.render_params("INSERT INTO I983_T VALUES (#{(['?'] * vals.size).join(', ')})", vals))
    t.query('INSERT INTO I983_T (I4) VALUES (NULL)')
    row = t.query('SELECT * FROM I983_T WHERE I4 IS NOT NULL').rows[0]
    want = [-128, -32_768, 2_147_483_647, -9_223_372_036_854_775_808, BigDecimal('-1234567890123456789012345678.0123456789'),
            BigDecimal('-123.45'), 0.5, 0.1, true, Date.new(-43, 3, 15, Date::GREGORIAN), '23:59:59.5',
            Time.utc(2024, 2, 29, 10, 11, 12, 123_456), '10:00:00+02', '1 day 02:03:04', 'ab  ', 'xyz', 'żó  ', '€uro', "\x00\xFF'".b]
    names = %w[I1 I2 I4 I8 N38 N5 R D B DT TM TS TZ IV C V NC NV VB]
    names.each_with_index do |nm, i|
      ok = row[i] == want[i] && (want[i].class == row[i].class || (want[i].is_a?(Integer) && row[i].is_a?(Integer)))
      check(ok, "typed #{nm}: #{row[i].inspect} (#{row[i].class})")
    end
    nulls = t.query('SELECT * FROM I983_T WHERE I4 IS NULL').rows[0]
    check(nulls.all?(&:nil?), 'NULL is nil in every typed column')
    nf = t.query("SELECT 7::BIGINT AS A, 1.25::NUMERIC(5,2) AS B, TRUE AS C, '2024-01-02'::DATE AS D, " \
                 "'2024-01-02 03:04:05.6'::TIMESTAMP AS E, X'0A0B' AS F").rows[0]
    check(nf == [7, BigDecimal('1.25'), true, Date.new(2024, 1, 2), Time.utc(2024, 1, 2, 3, 4, Rational(56, 10)), "\x0A\x0B".b],
          "typed values with no FROM: #{nf.inspect}")
    plain = c.query('SELECT I4, N5, B FROM I983_T WHERE I4 IS NOT NULL').rows[0]
    check(plain == ['2147483647', '-123.45', 'true'], "typed: false keeps Strings: #{plain.inspect}")
    t.close

    # ---- pool ------------------------------------------------------------------------------
    pool = SmartWire::Pool.new(size: 2, **opts)
    # (#1026) checkout gives a new Pool::Lease each time: compare the Client behind it.
    ids = 5.times.map { pool.with { |pc| pc.query('SELECT 1'); pc.instance_variable_get(:@client).object_id } }
    check(ids.uniq.size == 1 && pool.stats[:open] == 1, "pool reuses one connection: #{pool.stats}")
    pc = pool.checkout
    pc.begin_transaction
    pc.do('INSERT INTO I983_TX VALUES (100)')
    pconn = pc.instance_variable_get(:@client)
    pool.checkin(pc)
    check(count.call('I983_TX') == 4 && !pconn.in_transaction?, 'checkin rolled back the open transaction')
    th = 4.times.map { Thread.new { 5.times { pool.with { |x| x.query('SELECT COUNT(*) FROM I983_S') } } } }
    th.each(&:join)
    check(pool.stats[:open] <= 2, "threads share at most 2 connections: #{pool.stats}")
    pool.close

    # ---- session settings with SHOW -----------------------------------------------------------
    sc = SmartWire::Client.connect(**opts, session: { 'client_application_name' => 'I983 app', 'time_zone' => 'Europe/Warsaw',
                                                      'priority' => 'low', 'query_timeout' => '30' })
    shown = sc.query('SHOW CLIENT_APPLICATION_NAME')
    check(sc.notices.join(' ').include?('I983 app') || shown&.rows.to_s.include?('I983 app'),
          "SHOW CLIENT_APPLICATION_NAME: #{shown&.rows.inspect} #{sc.notices.inspect}")
    tz = sc.query('SHOW TIME ZONE')
    check((tz&.rows.to_s + sc.notices.join).match?(/Europe\/Warsaw/i), "SHOW TIME ZONE: #{tz&.rows.inspect} #{sc.notices.inspect}")
    check(sc.query_timeout == 30, 'query_timeout from the session settings')
    sc.close
    begin
      SmartWire::Client.connect(**opts, session: { 'time_zone' => '+05:30' })
      check(false, 'an offset time zone must be refused')
    rescue SmartWire::Session::SettingError => e
      check(e.message.include?('offset'), 'an offset time zone is refused before the connect')
    end

    # ---- query_timeout: cancel, 57014, the connection stays usable -------------------------------
    qc = SmartWire::Client.connect(**opts)
    qc.query_timeout = 0.3
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    e = expect(SmartWire::QueryTimeoutError, 'query_timeout 0.3 s on a long count') do
      qc.query('SELECT COUNT(*) FROM I983_S A, I983_S B, I983_S C')
    end
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    check(e&.sqlstate == '57014' && took < 15, "57014 after #{took.round(2)} s")
    qc.query_timeout = 0
    check(qc.query('SELECT 1').rows == [['1']], 'the connection stays usable after the timeout')
    qc.close
  rescue StandardError => e
    check(false, "#{e.class}: #{e.message}\n#{e.backtrace.first(3).join("\n")}")
  ensure
    begin
      c.rollback if c.in_transaction?
      TABLES.each { |tb| c.query("DROP TABLE #{tb} IF EXISTS") }
      left = c.query("SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME LIKE 'I983%'").rows[0][0]
      check(left == '0', "I983 tables dropped (#{left} left)")
    rescue SmartWire::Error => e
      check(false, "cleanup: #{e.message}")
    end
    c.close
  end
end
puts($failures.zero? ? 'LIVE OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
