#!/usr/bin/env ruby
# Live checks for the review fixes of PR #1026 (#983) on real appliances:
# - CLIENT_VERSION at login (#1024): login works; on NPS 11 and later the
#   JSON, JSONB and JSONPATH values come back as text.
# - M1: a session value with \' \` \& goes in verbatim (SHOW reads it back).
# - M2: a SQL text with a NUL byte is refused, and the session stays in step.
# - S3: a SET by a pool user closes that connection at checkin.
# - S4: a Date before 1582 and a BC Date round-trip by the same day.
# - S5: a second thread is refused while a statement runs.
# - S2: Client#cancel that races the end of a statement inside a
#   transaction never leaves a late answer for the next statement.
# - Sequel: a BC Date and a Julian Date go in the NPS form and come back.
# Table I1026_D (dropped at the end). Small statements only (NPS 7.2).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby review_1026_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'date'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
if hosts.empty? || user.nil? || password.nil? || db.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB'
  exit 2
end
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

hosts.each_with_index do |host, k|
  label = "appliance #{k + 1}"
  opts = { host: host, database: db, user: user, password: password }
  c = SmartWire::Client.connect(**opts)
  ver = c.query('select version()').rows[0][0]
  major = ver[/Release (\d+)/, 1].to_i
  puts "#{label}: NPS #{major}"
  begin
    # (#1024) CLIENT_VERSION
    cv = c.query('show client_version') rescue nil
    check(c.notices.join.include?('12.0.5.0') || cv&.rows.to_s.include?('12.0.5.0'),
          "#{label}: SHOW CLIENT_VERSION gives the announced version: #{cv&.rows.inspect} #{c.notices.inspect}")
    if major >= 11
      { 'JSON' => %q('{"a":1}'::JSON), 'JSONB' => %q('{"a":1}'::JSONB), 'JSONPATH' => %q('$."a"'::JSONPATH) }.each do |name, expr|
        r = c.query("SELECT #{expr} AS V")
        v = r.rows[0][0]
        check(v.is_a?(String) && v.include?('a'), "#{label}: #{name} reads as text: #{v.inspect} (oid #{r.columns[0].oid})")
      rescue SmartWire::Error => e
        check(false, "#{label}: #{name}: #{e.message}")
      end
    end

    # M1: the value goes in verbatim
    evil = %q(a\'b\`c\&d)
    cs = SmartWire::Client.connect(**opts, session: { 'client_application_name' => evil })
    shown = cs.query('show client_application_name') rescue nil
    text = (shown&.rows&.flatten&.join || '') + cs.notices.join
    check(text.include?(evil), "#{label}: M1 SHOW CLIENT_APPLICATION_NAME is the value verbatim: #{text.inspect}")
    cs.close

    # M2: NUL refused, session in step
    begin
      c.query("SELECT 1\0SELECT 2")
      check(false, "#{label}: M2 a NUL byte must be refused")
    rescue SmartWire::Error => e
      check(e.message.include?('NUL'), "#{label}: M2 refused: #{e.message[0, 60]}")
    end
    check(c.query('SELECT 42').rows == [['42']], "#{label}: M2 the session is in step")

    # S4: dates before 1582 and BC
    c.do('DROP TABLE I1026_D IF EXISTS')
    c.do('CREATE TABLE I1026_D (K INT, D DATE)')
    dates = [Date.new(1000, 1, 1), Date.new(-43, 3, 15), Date.new(1582, 10, 4), Date.new(2024, 2, 29)]
    dates.each_with_index { |d, i| c.query_params('INSERT INTO I1026_D VALUES (?, ?)', [i, d]) }
    c.typed = true
    back = c.query('SELECT K, D FROM I1026_D ORDER BY K').rows.map { |r| r[1] }
    c.typed = false
    check(back.zip(dates).all? { |b, d| b.jd == d.jd }, "#{label}: S4 the same days come back: #{back.map(&:to_s)}")
    text = c.query("SELECT D FROM I1026_D WHERE K = 0").rows[0][0]
    check(text == '1000-01-06', "#{label}: S4 Julian 1000-01-01 is stored as Gregorian 1000-01-06: #{text}")

    # S3: a SET by a pool user closes that connection at checkin
    pool = SmartWire::Pool.new(size: 1, **opts)
    pid1 = pool.with { |l| l.query('select current_sid').rows[0][0] }
    pid2 = pool.with { |l| l.query("set client_application_name = 'i1026'"); l.query('select current_sid').rows[0][0] }
    pid3 = pool.with { |l| l.query('select current_sid').rows[0][0] }
    check(pid1 == pid2 && pid3 != pid2, "#{label}: S3 the session after the SET is a new one: #{[pid1, pid2, pid3].inspect}")
    pool.close

    # S5: a second thread is refused while a statement runs
    t = Thread.new { c.query('SELECT COUNT(*) FROM _V_DUAL A, _V_DUAL B') }
    sleep 0.01 until c.instance_variable_get(:@owner) || !t.alive?
    err = begin; c.query('SELECT 2'); nil; rescue SmartWire::Error => e; e; end
    t.join
    check(err.nil? || err.message.include?('busy'), "#{label}: S5 the second caller is refused or came after: #{err&.message.to_s[0, 40]}")
    check(c.query('SELECT 42').rows == [['42']], "#{label}: S5 the session is in step")

    # S2: Client#cancel racing the end of a statement inside a transaction
    late = 0
    12.times do |i|
      c.begin_transaction
      th = Thread.new { sleep(0.001 * i); c.cancel }
      begin
        c.query('SELECT COUNT(*) FROM I1026_D')
      rescue SmartWire::Error
        nil
      end
      th.join
      late += 1 if c.transaction_failed?
      c.rollback
      ok = (c.query('SELECT 42').rows == [['42']] rescue false)
      check(ok, "#{label}: S2 round #{i}: in step after the race (failed tx: #{c.transaction_failed?})") unless ok
      break unless ok
    end
    check(!c.closed? && c.query('SELECT 42').rows == [['42']], "#{label}: S2 12 cancel races in a transaction, in step (#{late} aborted)")

    # Sequel: BC and Julian dates
    begin
      $LOAD_PATH.unshift File.expand_path('../sequel-smartwire/lib', __dir__)
      require 'sequel'
      sdb = Sequel.connect(adapter: 'smartwire', host: host, database: db, user: user, password: password)
      sdb[:i1026_d].insert(k: 10, d: Date.new(-43, 3, 15, Date::GREGORIAN))
      sdb[:i1026_d].insert(k: 11, d: Date.new(1000, 1, 1))
      got = sdb[:i1026_d].where(k: [10, 11]).order(:k).select_map(:d)
      check(got[0] == Date.new(-43, 3, 15, Date::GREGORIAN) && got[1].jd == Date.new(1000, 1, 1).jd,
            "#{label}: Sequel BC and Julian dates round-trip: #{got.map(&:to_s)}")
      sdb.disconnect
    rescue LoadError
      puts "  skip Sequel (gem not installed)"
    end
  ensure
    (c.do('DROP TABLE I1026_D IF EXISTS') rescue nil) unless c.closed?
    c.close
  end
end
puts $failures.zero? ? 'ALL OK' : "#{$failures} FAILED"
exit($failures.zero? ? 0 : 1)
