#!/usr/bin/env ruby
# frozen_string_literal: true

# Live checks for the second review of PR #1026 (#983). Run it on NPS 11.2
# only: it sends cancels (NPS 7.2 restarts on some cancel and close races).
# - M-A: a query timeout during a COMMIT that the server rolls back ("COMMIT
#   ignored") gives 40000; a timeout during a clean COMMIT reads as
#   committed (CompletedAfterTimeoutError, 01000) and the row is stored.
#   The test hides the failed state from the driver, so that the COMMIT
#   goes out, and uses a 1 ms timeout, so that the answer comes after it.
# - S-C: CREATE TEMP TABLE by a pool user closes that session at checkin;
#   the next user gets a new session without the temp table. A clean
#   statement keeps the session. mark_session_dirty through a lease.
# - S-B: a Statement of a lease refuses after the checkin.
# Tables I983_R2 and I983_R2_TMP (temp). Dropped at the end.
#   SMARTWIRE_TEST_HOSTS=host SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby review2_1026_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'smartwire/pool'

host = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',').first
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
if host.nil? || user.nil? || password.nil? || db.nil?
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

opts = { host: host, database: db, user: user, password: password }
c = SmartWire::Client.connect(**opts)
puts "NPS #{c.query('select version()').rows[0][0][/Release ([\d.]+)/, 1]}"
c.query('DROP TABLE I983_R2 IF EXISTS')
c.query('CREATE TABLE I983_R2 (A INT) DISTRIBUTE ON RANDOM')
begin
  # ---- M-A: a COMMIT that the server ignores, answered after the timeout --
  drained = false
  5.times do |i|
    c.begin_transaction
    c.query("INSERT INTO I983_R2 VALUES (#{100 + i})")
    (c.query('SELECT 1/0') rescue nil) # the server aborts the transaction
    check(c.transaction_failed?, "M-A try #{i + 1}: the transaction failed on the server")
    # Hide the failed state, so that the driver sends COMMIT (the server
    # answers "COMMIT ignored" and the tag COMMIT, #282).
    c.instance_variable_set(:@tx_failed, false)
    c.query_timeout = 0.001
    r = begin
      c.commit
      :ok
    rescue SmartWire::Error => e
      e
    end
    c.query_timeout = 0
    sent = c.instance_variable_get(:@cancels_sent).to_i
    check(r.is_a?(SmartWire::TransactionRolledBackError) && r.sqlstate == '40000',
          "M-A try #{i + 1}: COMMIT ignored gives 40000 (#{r.class}: #{r.message rescue r}; cancels #{sent})")
    check(!c.in_transaction?, "M-A try #{i + 1}: no transaction is open")
    if sent.positive?
      drained = true
      check(c.last_commit_outcome == :rolled_back, "M-A the timeout path gives last_commit_outcome :rolled_back (#{c.last_commit_outcome.inspect})")
      break
    end
  end
  check(drained, 'M-A the timeout fired before the answer at least once (the drain path ran)')
  n = c.query('SELECT COUNT(*) FROM I983_R2 WHERE A >= 100').rows[0][0].to_i
  check(n.zero?, "M-A no row of the ignored COMMIT is stored (#{n})")

  # ---- M-A: a clean COMMIT answered after the timeout ---------------------
  committed = false
  5.times do |i|
    c.begin_transaction
    c.query("INSERT INTO I983_R2 VALUES (#{200 + i})")
    c.query_timeout = 0.001
    r = begin
      c.commit
      :ok
    rescue SmartWire::Error => e
      e
    end
    c.query_timeout = 0
    stored = c.query("SELECT COUNT(*) FROM I983_R2 WHERE A = #{200 + i}").rows[0][0].to_i
    if r.is_a?(SmartWire::CompletedAfterTimeoutError)
      committed = true
      check(r.sqlstate == '01000' && r.message.include?('the transaction is committed'),
            "M-A clean COMMIT after the timeout: #{r.message[0, 160]}")
      check(stored == 1, "M-A the row of the clean COMMIT is stored (#{stored})")
      check(c.last_commit_outcome == :committed, "M-A last_commit_outcome :committed (#{c.last_commit_outcome.inspect})")
      break
    else
      check(r == :ok || r.is_a?(SmartWire::QueryTimeoutError) || r.is_a?(SmartWire::CommitOutcomeUnknownError),
            "M-A try #{i + 1}: COMMIT gives a known outcome (#{r.inspect[0, 120]}; stored #{stored})")
      check(!(r.is_a?(SmartWire::QueryTimeoutError) && stored == 1), "M-A try #{i + 1}: never 57014 for a stored row")
      c.rollback if c.in_transaction?
    end
  end
  # Measured on NPS 11.2: a cancel that reaches a COMMIT in progress gives
  # "Query was cancelled." with the row STORED, or "Transaction rolled back
  # by client" with no row. So the driver must say 08007 there (never 57014,
  # never "rolled back"); a clean COMMIT tag after the timeout is rare.
  puts "  note a clean COMMIT tag after the timeout #{committed ? 'was' : 'was not'} seen (the cancel hit the COMMIT)"
  check((c.query('SELECT 1').rows rescue $!) == [['1']], 'M-A the connection is in step after the timeouts')

  # ---- S-C and S-B: the pool -----------------------------------------------
  pool = SmartWire::Pool.new(size: 1, **opts)
  pid = ->(l) { l.instance_variable_get(:@client).instance_variable_get(:@backend_pid) }
  first = second = nil
  st = nil
  pool.with do |l|
    first = pid.call(l)
    l.query('CREATE TEMP TABLE I983_R2_TMP (A INT)')
    l.query('INSERT INTO I983_R2_TMP VALUES (1)')
    st = l.prepare('SELECT ?')
    check(l.session_changed?, 'S-C CREATE TEMP TABLE marks the session as changed')
  end
  r = (st.query(1) rescue $!)
  check(r.is_a?(SmartWire::Error) && r.message.include?('checked in'), "S-B a Statement of the lease refuses after the checkin (#{r.class})")
  pool.with do |l|
    second = pid.call(l)
    r = (l.query('SELECT COUNT(*) FROM I983_R2_TMP') rescue $!)
    check(r.is_a?(SmartWire::Error), "S-C the next user does not see the temp table (#{r.class}: #{r.message[0, 80] rescue r})")
  end
  check(first != second, "S-C the next user got a new session (backend pid #{first} -> #{second})")
  third = nil
  pool.with { |l| third = pid.call(l); l.query('SELECT COUNT(*) FROM I983_R2') }
  fourth = nil
  pool.with { |l| fourth = pid.call(l) }
  check(third == fourth, 'S-C a clean statement keeps the session in the pool')
  pool.with do |l|
    l.query('SELECT 1')
    l.mark_session_dirty
  end
  fifth = nil
  pool.with { |l| fifth = pid.call(l) }
  check(fifth != fourth, 'S-C Lease#mark_session_dirty drops the session at checkin')
  pool.close
ensure
  c.query('DROP TABLE I983_R2 IF EXISTS') rescue nil
  left = c.query("SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME LIKE 'I983_R2%'").rows[0][0].to_i rescue -1
  check(left.zero?, "I983_R2 tables dropped (#{left} left)")
  c.close
end

if $failures.zero?
  puts 'LIVE OK'
else
  puts "#{$failures} LIVE FAILURES"
  exit 1
end
