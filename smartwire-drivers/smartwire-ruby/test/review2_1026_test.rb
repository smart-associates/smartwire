#!/usr/bin/env ruby
# frozen_string_literal: true

# Tests for the second review of PR #1026 (#983), against the fake appliance.
# M-A  A query timeout during COMMIT: the drain applies the COMMIT rules of
#      the main loop (#252 ROLLBACK tag, #282 "COMMIT ignored" notice). Only
#      a clean COMMIT tag reads as "committed". The message says "in
#      autocommit" only when autocommit is on.
# S-A  Two callers while an abandoned RowStream is open: one drains it
#      under the claim, the other gets "busy"; no caller hangs.
# S-B  A Statement, a RowStream and the transaction block value made
#      through a pool lease refuse after the checkin.
# S-C  changes_session? is an allowlist that fails closed; mark_session_dirty.
# S-D  A second Interrupt during the drain closes the socket and goes on.
# S-E  Client#close waits for the late-cancel read (no raw IOError).
# S-F  A throw from on_notice during the drain: the drain ends at 'Z', then
#      the throw goes on; the original exception wins over a drain exception.
# S-G  Client#close from another fiber of the same thread does not deadlock.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'smartwire/pool'
require_relative 'fake_nps_816'
require 'rbconfig'

SmartWire::Client.drain_seconds = 2

def section(name)
  return if ENV['ONLY'] && !name.start_with?(ENV['ONLY']) # run one section by hand

  puts "-- #{name}"
  yield
rescue Exception => e # rubocop:disable Lint/RescueException
  check(false, "#{name}: unexpected #{e.class}: #{e.message}\n#{e.backtrace.first(6).join("\n")}")
end

# ---- M-A --------------------------------------------------------------------
section('M-A timeout during COMMIT') do
  mode = nil
  slow = false
  fake = FakeNps.new do |sql, c, _f|
    case sql
    when 'BEGIN' then c.write(msg('C', "BEGIN\0") + ready)
    when 'COMMIT'
      sleep 0.6 if slow
      case mode
      when :rollback_tag then c.write(msg('C', "ROLLBACK\0") + ready)
      when :ignored then c.write(msg('N', "NOTICE:  COMMIT ignored, transaction aborted\n\0") + msg('C', "COMMIT\0") + ready)
      when :commit then c.write(msg('C', "COMMIT\0") + ready)
      end
    when /ROLLBACK\z/
      sleep 0.6 if slow
      c.write(msg('C', "BEGIN\0") + msg('C', "INSERT 0 1\0") + msg('C', "ROLLBACK\0") + ready)
    when /\AINSERT/
      sleep 0.6 if slow
      c.write(msg('C', "INSERT 0 1\0") + ready)
    else
      sleep 0.6 if slow
      c.write(row_desc + data_row(1) + done + ready)
    end
  end
  run = lambda do |m, timeout|
    mode = m
    slow = timeout
    c = connect(fake)
    c.query_timeout = 0.3 if timeout
    c.begin_transaction
    r = begin
      c.commit
      :ok
    rescue SmartWire::Error => e
      e
    end
    out = [r, c.last_commit_outcome, c.in_transaction?]
    c.close
    out
  end
  %i[rollback_tag ignored].each do |m|
    plain, = run.call(m, false)
    r, outcome, in_tx = run.call(m, true)
    check(plain.is_a?(SmartWire::TransactionRolledBackError), "M-A #{m} with no timeout gives 40000 (#{plain.inspect})")
    check(r.is_a?(SmartWire::TransactionRolledBackError) && r.sqlstate == '40000',
          "M-A #{m} after a timeout gives 40000, never 'committed' (#{r.class}: #{r.message rescue r})")
    check(outcome == :rolled_back, "M-A #{m}: last_commit_outcome is :rolled_back (#{outcome.inspect})")
    check(!in_tx, "M-A #{m}: no transaction is open after it")
  end
  r, outcome, = run.call(:commit, true)
  check(r.is_a?(SmartWire::CompletedAfterTimeoutError) && r.message.include?('the transaction is committed'),
        "M-A a clean COMMIT tag after a timeout reads as committed (#{r.class}: #{r.message rescue r})")
  check(r.is_a?(SmartWire::Error) && r.sqlstate == '01000', "M-A CompletedAfterTimeoutError has SQLSTATE 01000 (#{r.sqlstate rescue nil})")
  check(outcome == :committed, "M-A last_commit_outcome is :committed after a clean COMMIT tag (#{outcome.inspect})")

  slow = true
  c = connect(fake)
  c.query_timeout = 0.3
  r = (c.query('BEGIN; INSERT INTO t VALUES (1); ROLLBACK') rescue $!)
  check(r.is_a?(SmartWire::CompletedAfterTimeoutError) && r.message.include?('rolled back') &&
        !r.message.include?('in autocommit'),
        "M-A autocommit BEGIN; INSERT; ROLLBACK after a timeout says rolled back (#{r.message rescue r})")
  r = (c.query('SELECT 1') rescue $!)
  check(r.is_a?(SmartWire::CompletedAfterTimeoutError) && r.message.include?('in autocommit'),
        "M-A autocommit SELECT after a timeout says in autocommit (#{r.message rescue r})")
  c.close
  c = connect(fake, autocommit: false)
  c.query_timeout = 0.3
  r = (c.query('INSERT INTO t VALUES (1)') rescue $!)
  check(r.is_a?(SmartWire::CompletedAfterTimeoutError) && !r.message.include?('autocommit') &&
        r.message.include?('open transaction'),
        "M-A autocommit false: the message names the open transaction, not autocommit (#{r.message rescue r})")
  c.close
  fake.close
end

# ---- S-A --------------------------------------------------------------------
section('S-A settle under the claim') do
  fake = FakeNps.new do |sql, c, _f|
    if sql == 'BIG'
      c.write(row_desc)
      40.times { |i| c.write(data_row(i)); sleep 0.01 }
      c.write(done + ready)
    else
      c.write(row_desc + data_row(7) + done + ready)
    end
  end
  hung = 0
  wrong = []
  6.times do
    c = connect(fake)
    rs = c.each_row('BIG')
    rs.next
    go = Queue.new
    ths = Array.new(2) do
      Thread.new do
        go.pop
        c.query('SELECT 7').rows
      rescue SmartWire::Error => e
        e.message.start_with?('busy') ? :busy : e
      end
    end
    2.times { go << 1 }
    res = ths.map { |t| t.join(4) ? t.value : :hung }
    hung += res.count(:hung)
    ths.each { |t| t.kill if t.alive? }
    res.each { |r| wrong << r unless r == [['7']] || r == :busy || r == :hung }
    check(res.include?([['7']]), "S-A one caller gets its own answer (#{res.inspect})")
    after = c.closed? ? :closed : (c.query('SELECT 7').rows rescue $!)
    check(after == [['7']], "S-A the connection is in step after the race (#{after.inspect})")
    begin
      rs.next
      check(false, 'S-A the superseded RowStream raises')
    rescue SmartWire::Error => e
      check(e.message.include?('later statement'), "S-A the superseded RowStream says why (#{e.message})")
    end
    c.close rescue nil
  end
  check(hung.zero?, "S-A no caller hangs (#{hung} hung)")
  check(wrong.empty?, "S-A no caller gets a wrong answer (#{wrong.inspect})")
  fake.close
end

# ---- S-B --------------------------------------------------------------------
section('S-B lease objects after checkin') do
  fake = FakeNps.new do |sql, c, _f|
    if sql =~ /\A(BEGIN|COMMIT|ROLLBACK)/ then c.write(msg('C', "#{Regexp.last_match(1)}\0") + ready)
    else c.write(row_desc + data_row(1) + done + ready)
    end
  end
  pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')
  st = raw = rs = st_rs = nil
  pool.with do |l|
    st = l.prepare('SELECT ?')
    check(st.query(5).rows == [['1']], 'S-B a Statement of a lease works before the checkin')
    v = l.transaction { |conn| raw = conn; :value }
    check(v == :value, 'S-B Lease#transaction gives the value of the block')
    rs = l.each_row('SELECT 42') # not started
    st_rs = st.each_row(9)       # not started, through the Statement
    check(l.autocommit = true, 'S-B a setter through the lease works')
  end
  check(raw.is_a?(SmartWire::Pool::Lease), "S-B the transaction block gets the lease, not the Client (#{raw.class})")
  held = pool.checkout # caller B holds the same (only) connection now
  held.begin_transaction
  n = fake.seen.size
  [['Statement#query', -> { st.query(7) }], ['transaction block value', -> { raw.query('SELECT 8') }],
   ['transaction block rollback', -> { raw.rollback }], ['RowStream#to_a', -> { rs.to_a }],
   ['RowStream of a Statement', -> { st_rs.to_a }], ['Statement#each_row', -> { st.each_row(3) { nil } }]].each do |label, call|
    r = begin
      call.call
      :sent
    rescue SmartWire::Error => e
      e
    end
    check(r.is_a?(SmartWire::Error) && r.message.include?('checked in'), "S-B #{label} refuses after the checkin (#{r.inspect[0, 120]})")
  end
  check(fake.seen[n..].empty?, "S-B nothing went out on the connection of caller B (#{fake.seen[n..].inspect})")
  check(held.in_transaction?, 'S-B the transaction of caller B is still open')
  pool.checkin(held)
  pool.close
  fake.close
end

# ---- S-C --------------------------------------------------------------------
section('S-C session change allowlist') do
  dirty = ["SET TIME ZONE 'UTC'", 'SELECT 1; set catalog OTHER', 'CREATE TEMP TABLE X (A INT)',
           'CREATE TEMPORARY TABLE X (A INT)', 'CREATE GLOBAL TEMPORARY TABLE X (A INT)', 'CREATE LOCAL TEMP TABLE X (A INT)',
           'ALTER SESSION SET PRIORITY TO LOW', 'RESET TIME ZONE', 'RESET ALL',
           'CALL MYPROC()', 'EXEC MYPROC()', 'EXECUTE MYPROC()', 'EXECUTE PROCEDURE MYPROC()', 'exec myproc()',
           'VACUUM', 'LOCK TABLE T', 'SET/**/SCHEMA OTHER', "/* c */ -- x\n  SET SCHEMA S",
           "\u00A0SET SCHEMA S", '/* /* nested */ SELECT 1; */ CALL P()', 'SELECT 1; /* c */ CALL P()',
           'INSERT INTO T VALUES (1); SET X = 1', "SELECT 1;\nCREATE\tTEMP TABLE X (A INT)", 'CREATE', 'ALTER',
           '(SELECT 1)', 'SELECT 1 AS A INTO TEMP TABLE X', 'select a into temporary x from t',
           'SELECT 1 INTO /* c */ TEMP X', 'WITH A AS (SELECT 1 AS X) SELECT X INTO TEMP T2 FROM A',
           'SELECT 1 INTO GLOBAL TEMP X', 'SELECT 1 INTO LOCAL TEMP X', "SET CLIENT_VERSION = 'Release 7.2.1.0'",
           "SELECT 'unterminated"]
  clean = ['SELECT 1', 'select 1;', 'WITH A AS (SELECT 1) SELECT * FROM A', 'INSERT INTO T VALUES (1)', 'UPDATE T SET A = 1',
           'DELETE FROM T', 'TRUNCATE TABLE T', 'BEGIN', 'START TRANSACTION', 'COMMIT', 'END', 'ROLLBACK', 'ABORT',
           'SHOW TIME ZONE', 'EXPLAIN SELECT 1', 'DROP TABLE T', 'GRANT SELECT ON T TO U', 'REVOKE SELECT ON T FROM U',
           "COMMENT ON TABLE T IS 'SET x'", 'GROOM TABLE T', 'GENERATE STATISTICS ON T', 'CREATE TABLE T (A INT)',
           'CREATE OR REPLACE VIEW V AS SELECT 1', "CREATE EXTERNAL TABLE E SAMEAS T USING (DATAOBJECT ('/tmp/x'))",
           'ALTER TABLE T ADD COLUMN B INT', "-- SET x\nSELECT 1", '/* SET */ SELECT 1', "SELECT 'SET x'; INSERT INTO T VALUES (1)",
           'SELECT 1; ; ', 'SELECT MYPROC()', '',
           "SELECT 'INTO TEMP' FROM T", 'SELECT "INTO" FROM T', "SELECT 1 -- into temp x\n FROM T", 'SELECT 1 /* INTO TEMP */ FROM T',
           'SELECT 1 AS A INTO I1036_T FROM T', 'SELECT INTO_TEMP FROM T', "SELECT 'it''s' INTO X FROM T",
           "CREATE OR REPLACE PROCEDURE P() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC BEGIN EXECUTE IMMEDIATE 'SET X = 1'; CALL Q(); END; END_PROC"]
  dirty.each { |q| check(SmartWire.changes_session?(q), "S-C #{q.inspect} is a session change") }
  clean.each { |q| check(!SmartWire.changes_session?(q), "S-C #{q.inspect} is no session change") }

  fake = FakeNps.new do |sql, c, _f|
    if sql =~ /\A(BEGIN|COMMIT|ROLLBACK)/ then c.write(msg('C', "#{Regexp.last_match(1)}\0") + ready)
    elsif sql =~ /\ACREATE/i then c.write(msg('C', "CREATE TABLE\0") + ready)
    else c.write(row_desc + data_row(1) + done + ready)
    end
  end
  pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')
  logins = -> { fake.seen.count { |q| q.start_with?('set nz_encoding') } }
  pool.with { |l| l.query('SELECT 1') }
  before = logins.call
  pool.with { |l| l.query('CREATE TEMP TABLE t1 (a int)') }
  pool.with { |l| l.query('SELECT 1') }
  check(logins.call - before == 1, "S-C after CREATE TEMP TABLE the next caller gets a new session (#{logins.call - before} logins)")
  before = logins.call
  pool.with { |l| l.query('SELECT 1') }
  check(logins.call == before, 'S-C a clean statement keeps the session in the pool')
  pool.with do |l|
    l.query('SELECT MYPROC()')
    l.mark_session_dirty
  end
  pool.with { |l| l.query('SELECT 1') }
  check(logins.call - before == 1, "S-C Lease#mark_session_dirty drops the session (#{logins.call - before} logins)")
  pool.close
  c = connect(fake)
  check(!c.session_changed?, 'S-C a new connection is clean')
  c.mark_session_dirty
  check(c.session_changed?, 'S-C Client#mark_session_dirty marks the session')
  c.close
  r = (c.mark_session_dirty rescue $!)
  check(r.is_a?(SmartWire::Error), 'S-C mark_session_dirty on a closed connection raises')
  fake.close
end

# ---- S-D --------------------------------------------------------------------
section('S-D a second interrupt during the drain') do
  SmartWire::Client.drain_seconds = 1
  fake = FakeNps.new do |sql, c, _f|
    case sql
    when 'NEVER'
      c.write(server_error('ERROR:  done late')) unless IO.select([c], nil, nil, 6.0)
    when 'DRIP'
      c.write(row_desc)
      30.times { |i| c.write(data_row(i)); sleep 0.3 }
      c.write(done + ready)
    else c.write(row_desc + data_row(1) + done + ready)
    end
  end
  mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  dead = TCPServer.new('127.0.0.1', 0)
  dead_port = dead.addr[1]
  dead.close
  { 'no cancel key' => ->(c) { c.instance_variable_set(:@backend_key, nil) },
    'cancel send fails' => ->(c) { c.instance_variable_set(:@peer, ['127.0.0.1', dead_port]) } }.each do |label, prep|
    c = connect(fake)
    prep.call(c)
    t0 = mono.call
    th = Thread.new do
      Timeout.timeout(0.3) { c.query('NEVER') }
    rescue Exception => e # rubocop:disable Lint/RescueException
      e
    end
    sleep 1.5
    th.raise(Interrupt, 'second interrupt')
    ended = th.join(2.0)
    dt = mono.call - t0
    r = ended ? th.value : :still_running
    check(ended && dt < 3.0, "S-D #{label}: the second interrupt ends the drain at once (#{dt.round(2)} s)")
    check(r.is_a?(Interrupt) && r.message == 'second interrupt', "S-D #{label}: the second interrupt goes on (#{r.inspect})")
    check(c.closed?, "S-D #{label}: the connection is closed")
    th.kill if th.alive?
    th.join(7)
    c.close rescue nil
  end
  # The drain of an abandoned RowStream (a server that sends a row every 0.3 s).
  c = connect(fake)
  rs = c.each_row('DRIP')
  rs.next
  t0 = mono.call
  th = Thread.new do
    c.query('SELECT 1')
  rescue Exception => e # rubocop:disable Lint/RescueException
    e
  end
  sleep 1.0
  th.raise(Interrupt, 'second interrupt')
  ended = th.join(2.0)
  dt = mono.call - t0
  r = ended ? th.value : :still_running
  check(ended && dt < 2.5, "S-D abandoned stream: the interrupt ends the drain at once (#{dt.round(2)} s)")
  check(r.is_a?(Interrupt), "S-D abandoned stream: the interrupt goes on (#{r.inspect})")
  check(c.closed?, 'S-D abandoned stream: the connection is closed')
  th.kill if th.alive?
  c.close rescue nil
  fake.close
ensure
  SmartWire::Client.drain_seconds = 2
end

# ---- S-E --------------------------------------------------------------------
section('S-E close waits for the late-cancel read') do
  SmartWire::Client.drain_seconds = 3
  fake = FakeNps.new do |sql, c, f|
    case sql
    when 'BEGIN' then c.write(msg('C', "BEGIN\0") + ready)
    when 'X'
      f.wait_cancel(3)
      c.write(server_error('ERROR:  Query was cancelled.'))
    else c.write(row_desc + data_row(1) + done + ready)
    end
  end
  results = Hash.new(0)
  3.times do |i|
    c = connect(fake)
    c.query('BEGIN')
    th = Thread.new do
      c.query('X')
      :ok
    rescue Exception => e # rubocop:disable Lint/RescueException
      e.class
    end
    sleep 0.1
    if i.zero?
      c.close # the close sends the cancel itself
    else
      # Client#cancel: the statement ends, and its late-cancel read waits
      # 1 s. A close in that second must wait for the read.
      c.cancel
      sleep 0.3
      c.close
    end
    results[th.value] += 1
  end
  check(results.keys == [SmartWire::Error], "S-E the statement ends with the server error, never a raw IOError (#{results.inspect})")
  fake.close
ensure
  SmartWire::Client.drain_seconds = 2
end

# ---- S-F --------------------------------------------------------------------
class ReviewFirst < Exception; end # rubocop:disable Lint/InheritException
class ReviewSecond < Exception; end # rubocop:disable Lint/InheritException
section('S-F on_notice throw and raise during the drain') do
  SmartWire::Client.drain_seconds = 3
  fake = FakeNps.new do |sql, c, f|
    case sql
    when 'X'
      c.write(msg('N', "NOTICE:  one\n\0"))
      f.wait_cancel(3)
      sleep 0.2
      c.write(msg('N', "NOTICE:  two\n\0"))
      sleep 0.2
      c.write(server_error('ERROR:  Query was cancelled.'))
    when 'ROWS'
      c.write(row_desc + data_row(1) + data_row(2) + msg('N', "NOTICE:  late\n\0") + data_row(3) + done + ready)
    else c.write(row_desc + data_row(1) + done + ready)
    end
  end
  n = 0
  c = connect(fake, on_notice: ->(_t) { n += 1; raise(n == 1 ? ReviewFirst : ReviewSecond, "from notice #{n}") })
  r = begin
    c.query('X')
    :ok
  rescue Exception => e # rubocop:disable Lint/RescueException
    e
  end
  check(r.is_a?(ReviewFirst), "S-F the original exception goes on, not the drain one (#{r.class}: #{r.message rescue r})")
  check(!c.closed? && (c.query('SELECT 1').rows rescue nil) == [['1']], 'S-F the connection stays usable after the drain')
  c.close

  n = 0
  sleep 0.3 # the fake sees the close of the connection above
  fake.main_eof = false
  c = connect(fake, on_notice: ->(_t) { n += 1; throw :stop, n })
  r = catch(:stop) { c.query('X'); :not_thrown }
  check(r == 1, "S-F the first throw goes on with its value (#{r.inspect})")
  check(n == 2, "S-F the drain read on to the second notice (#{n} notices)")
  check(!c.closed?, 'S-F a throw during the drain does not close the socket mid-answer')
  check(!fake.main_eof, 'S-F the server saw no close mid-query')
  check((c.query('SELECT 1').rows rescue $!) == [['1']], 'S-F the connection is in step after the throw')
  c.close

  # A throw from the handler in the drain of an early stream end, with no
  # exception in flight: the drain reads to 'Z', then the throw goes on.
  c = connect(fake)
  rs = c.each_row('ROWS')
  rs.next
  c.on_notice { |_t| throw :late, :caught }
  r = catch(:late) { rs.close; :no_throw }
  check(r == :caught, "S-F the throw of the drain goes on after the drain (#{r.inspect})")
  c.on_notice(nil)
  check(!c.closed? && (c.query('SELECT 1').rows rescue $!) == [['1']], 'S-F the connection is in step after the stream drain')
  c.close
  fake.close
ensure
  SmartWire::Client.drain_seconds = 2
end

# ---- S-G --------------------------------------------------------------------
# The old code deadlocked the whole process (no thread ran, not even the
# watchdog), so the parent runs the case in a child process and kills it
# when it does not end.
section('S-G close from another fiber of the same thread') do
  unless ENV['SW_SG_CHILD']
    pid = Process.spawn({ 'SW_SG_CHILD' => '1', 'ONLY' => 'S-G' }, RbConfig.ruby, __FILE__)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    status = nil
    until (status = Process.wait2(pid, Process::WNOHANG)&.last) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
    unless status
      Process.kill(:KILL, pid)
      Process.wait(pid)
    end
    check(status, 'S-G the case ends: no deadlock of the process')
    check(status.nil? || status.success?, 'S-G every check of the case passed (see its FAILED lines above)')
    next
  end
  src = File.read(File.expand_path('fiber_io_983_test.rb', __dir__))
  eval(src[/^class TestScheduler.*?^end\n/m]) unless defined?(TestScheduler) # rubocop:disable Security/Eval
  midclose = []
  fake = FakeNps.new do |sql, c, f|
    if sql == 'SLOW'
      f.wait_cancel(1.0)
      if IO.select([c], nil, nil, 0.3) && c.read_nonblock(1, exception: false).nil?
        midclose << :closed_mid_query
      else
        c.write(server_error('ERROR:  Query was cancelled.'))
      end
    else
      c.write(row_desc + data_row(1) + done + ready)
    end
  end
  c = connect(fake)
  ra = rb = nil
  th = Thread.new do
    Fiber.set_scheduler(TestScheduler.new)
    Fiber.schedule do
      ra = begin
        c.query('SLOW').rows
      rescue Exception => e # rubocop:disable Lint/RescueException
        e
      end
    end
    Fiber.schedule do
      sleep 0.2
      rb = begin
        c.close
        :closed
      rescue Exception => e # rubocop:disable Lint/RescueException
        e
      end
    end
  end
  done_in_time = th.join(6)
  check(done_in_time, 'S-G no deadlock: both fibers end')
  th.kill unless done_in_time
  check(rb == :closed, "S-G fiber B closed the connection (#{rb.inspect})")
  check(ra.is_a?(SmartWire::Error) && ra.message.include?('cancelled'), "S-G fiber A got the cancel error (#{ra.inspect[0, 120]})")
  check(midclose.empty?, "S-G the server saw no close mid-query (#{midclose.inspect})")
  check(fake.cancels.size >= 1, 'S-G the close sent a cancel first')
  check(c.closed?, 'S-G the connection is closed')
  fake.close
end

finish!
