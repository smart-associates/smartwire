#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the small API items of CATALOG-AND-LOAD.md section 6 in Ruby:
# 1  Client#transaction: commit, rollback, the refusals inside the block.
# 2  connect(on_connect:): runs after the login, a failure closes the
#    connection, a transaction left open is refused, a bad value is refused
#    before any network I/O.
# 3  Pool#stats: waits, timeouts, discarded, closed. A lease gives the lease
#    to transaction.
# 4  Client#status_message: the last command tag.
# 5  Client#call_procedure: a checked name and bound values.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4

def raises(klass = SmartWire::Error, part = nil)
  yield
  nil
rescue StandardError => e
  e.is_a?(klass) && (part.nil? || e.message.include?(part)) ? e : nil
end

# A fake that follows BEGIN, COMMIT and ROLLBACK, answers FAIL with an error
# that aborts the transaction, MULTI with two statements and INS with an
# INSERT tag.
class Fake
  attr_reader :fake

  def initialize
    @in_tx = false
    @failed = false
    @fake = FakeNps.new { |sql, c, _f| c.write(answer(sql)) }
  end

  def seen = @fake.seen.reject { |s| s.start_with?('set ') }

  def answer(sql)
    up = sql.strip.upcase
    return done('BEGIN') + ready.tap { @in_tx = true; @failed = false } if up == 'BEGIN'
    return done('ROLLBACK') + ready.tap { @in_tx = false; @failed = false } if up == 'ROLLBACK'
    return done('COMMIT') + ready.tap { @in_tx = false; @failed = false } if up == 'COMMIT'
    return msg('N', "NOTICE:  aborted\n\0") + done('*ABORT STATE*') + ready if @failed

    case up
    when 'FAIL'
      @failed = true if @in_tx
      server_error('ERROR:  division by zero')
    when 'INS' then done('INSERT 0 5') + ready
    when 'MULTI' then done('INSERT 0 2') + done('UPDATE 3') + ready
    when 'HALF' then done('INSERT 0 2') + server_error('ERROR:  second statement failed')
    else row_desc + data_row(1) + done + ready
    end
  end
end

# ---- 1 transaction ----------------------------------------------------------------
f = Fake.new
c = connect(f.fake)
v = c.transaction { |conn| conn.query('SELECT 1').rows }
check(v == [['1']] && f.seen.last(3) == ['BEGIN', 'SELECT 1', 'COMMIT'], "the block commits and gives its value (#{f.seen.last(3)})")
raises(ArgumentError) { c.transaction { |conn| conn.query('SELECT 1'); raise ArgumentError, 'boom' } } || check(false, 'the error of the block goes on')
check(f.seen.last == 'ROLLBACK' && !c.in_transaction?, 'an exception rolls back')
# An open transaction before the block: refused, nothing sent.
c.begin_transaction
n = f.seen.size
check(raises(SmartWire::Error, 'open already') { c.transaction { :never } } && f.seen.size == n, 'a block while a transaction is open raises and sends nothing')
c.rollback
# A failed transaction before the block: refused too.
c.begin_transaction
raises { c.query('FAIL') }
check(c.transaction_failed?, 'the transaction is failed')
n = f.seen.size
check(raises(SmartWire::Error, 'open already') { c.transaction { :never } } && f.seen.size == n, 'a block while a transaction is failed raises and sends nothing')
c.rollback
# autocommit false: a statement before the block opened a transaction.
c.autocommit = false
c.query('SELECT 1')
check(raises(SmartWire::Error, 'open already') { c.transaction { :never } }, 'with autocommit false, a statement before the block opened a transaction: refused')
c.rollback
c.autocommit = true

# Inside the block: nested, commit, rollback, autocommit, COMMIT and ROLLBACK text.
c.transaction do |conn|
  n = f.seen.size
  check(raises(SmartWire::Error, 'nested') { conn.transaction { :never } }, 'a nested block raises')
  check(raises(SmartWire::Error, 'commit inside Client#transaction') { conn.commit }, 'commit inside the block raises')
  check(raises(SmartWire::Error, 'rollback inside Client#transaction') { conn.rollback }, 'rollback inside the block raises')
  check(raises(SmartWire::Error, 'setting autocommit inside') { conn.autocommit = false }, 'an autocommit change inside the block raises')
  ['COMMIT', 'rollback', 'SELECT 1; COMMIT', '/* x */ ROLLBACK', "SELECT 'a'; /* a /* b */ c */ ROLLBACK"].each do |sql|
    check(raises(SmartWire::Error, 'COMMIT or ROLLBACK in the SQL text') { conn.query(sql) }, "#{sql.inspect} inside the block raises")
    check(raises(SmartWire::Error, 'COMMIT or ROLLBACK in the SQL text') { conn.query_multi(sql) }, "#{sql.inspect} by query_multi raises")
  end
  check(f.seen.size == n, "the refusals sent nothing (#{f.seen.drop(n).inspect})")
  # Text that only holds the words is fine.
  conn.query("SELECT 'commit; rollback'")
  conn.query('SELECT 1 /* a /* b */ commit */')
  check(f.seen.last == 'SELECT 1 /* a /* b */ commit */', 'a literal or a nested comment with the words is sent')
end
check(f.seen.last == 'COMMIT' && !c.in_transaction?, 'the block still commits after the refusals')
check(c.autocommit == true, 'and autocommit is as before')
# After the block the calls work again.
c.begin_transaction
c.commit
check(!c.in_transaction?, 'commit works again after the block')
# A rescued failure inside the block: the end raises TransactionRolledBackError.
e = raises(SmartWire::TransactionRolledBackError) { c.transaction { |conn| (conn.query('FAIL') rescue nil); :done } }
check(e && f.seen.last == 'ROLLBACK' && !c.in_transaction?, 'a rescued failed statement makes the end of the block raise TransactionRolledBackError')
# A break leaves by rollback and frees the block flag.
c.transaction { |conn| conn.query('SELECT 1'); break }
check(f.seen.last == 'ROLLBACK', 'a break rolls back')
c.begin_transaction
c.rollback
check(!c.in_transaction?, 'rollback works after a break')
c.close
f.fake.close

# ---- 2 on_connect -----------------------------------------------------------------
f = Fake.new
got = nil
c = connect(f.fake, on_connect: ->(conn) { got = conn; conn.query('SET SCHEMA S1') })
check(got.equal?(c) && f.seen.include?('SET SCHEMA S1'), 'on_connect gets the new connection and runs a statement')
check(!c.session_changed?, 'the statements of on_connect are no session change (a SET is one for the pool, later)')
c.query('SET SCHEMA S2')
check(c.session_changed?, 'a SET after the connect is a session change')
c.close
# A failure closes the connection and goes to the caller.
seen_conn = nil
e = raises(RuntimeError, 'setup failed') { connect(f.fake, on_connect: ->(conn) { seen_conn = conn; raise 'setup failed' }) }
check(e && seen_conn.closed?, 'a failure of on_connect closes the connection and raises the error')
# A transaction left open is refused and closed.
e = raises(SmartWire::Error, 'left a transaction open') { connect(f.fake, on_connect: ->(conn) { seen_conn = conn; conn.begin_transaction }) }
check(e && seen_conn.closed?, 'a transaction left open by on_connect raises and closes the connection')
c = connect(f.fake, autocommit: false, on_connect: ->(conn) { conn.query('SELECT 1'); conn.commit })
check(!c.in_transaction?, 'with autocommit false, commit in on_connect is accepted')
c.close
# Refused before any network I/O.
dead = TCPServer.new('127.0.0.1', 0)
port = dead.addr[1]
dead.close
e = raises(SmartWire::Error, 'on_connect must respond to call') { SmartWire::Client.connect(host: '127.0.0.1', port: port, database: 'D', user: 'u', on_connect: 5) }
check(e, 'a value that is not callable is refused before any connect (the port is closed)')
check(raises(SmartWire::Error, 'on_connect must respond to call') { SmartWire::Pool.new(on_connect: 'x', host: 'h', database: 'D', user: 'u') }, 'a pool refuses a bad on_connect at once')
# A pool gives each new connection to on_connect.
calls = 0
pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: f.fake.port, database: 'D', user: 'u', password: 'p',
                           on_connect: ->(conn) { calls += 1; conn.query('SELECT 1') })
pool.with { |l| l.query('SELECT 2') }
pool.with { |l| l.query('SELECT 3') }
check(calls == 1 && pool.stats[:open] == 1, "the pool reuses the connection: on_connect ran once (#{calls})")
pool.close

# ---- 3 pool stats -----------------------------------------------------------------
pool = SmartWire::Pool.new(size: 1, checkout_timeout: 0.3, host: '127.0.0.1', port: f.fake.port, database: 'D', user: 'u', password: 'p')
st = pool.stats
check(st == { size: 1, open: 0, idle: 0, in_use: 0, waits: 0, timeouts: 0, discarded: 0, closed: false }, "a new pool (#{st})")
lease = pool.checkout
check(raises(SmartWire::PoolTimeoutError) { pool.checkout(timeout: 0.2) }, 'the second checkout times out')
st = pool.stats
check(st[:waits] == 1 && st[:timeouts] == 1 && st[:in_use] == 1 && st[:open] == 1, "one wait and one timeout (#{st})")
# A checkout that waits and then gets the connection counts as a wait, not a timeout.
t = Thread.new { pool.checkout(timeout: 3) }
sleep 0.2
pool.checkin(lease)
l2 = t.value
st = pool.stats
check(st[:waits] == 2 && st[:timeouts] == 1 && st[:in_use] == 1, "a wait that got the connection (#{st})")
l2.mark_session_dirty
pool.checkin(l2)
st = pool.stats
check(st[:discarded] == 1 && st[:open] == 0 && st[:idle] == 0, "a dirty connection is discarded at its checkin (#{st})")
pool.with { |l| l.query('SELECT 1') }
check(pool.stats[:waits] == 2 && pool.stats[:idle] == 1, 'a checkout that does not wait adds no wait')
pool.close
check(pool.stats[:closed] == true, 'closed shows in stats')
# transaction on a pooled connection gives the lease.
pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: f.fake.port, database: 'D', user: 'u', password: 'p')
pool.with do |lease2|
  lease2.transaction { |x| check(x.equal?(lease2), 'transaction on a lease gives the lease') }
end
pool.close

# ---- 4 status_message -------------------------------------------------------------
c = connect(f.fake)
check(c.status_message.nil?, 'no statement, no tag')
c.query('INS')
check(c.status_message == 'INSERT 0 5', "the tag of an INSERT (#{c.status_message.inspect})")
c.query('SELECT 1')
check(c.status_message == 'SELECT', 'the tag of a SELECT')
c.query_multi('MULTI')
check(c.status_message == 'UPDATE 3', 'the last statement of a text gives its tag')
raises { c.query('HALF') }
check(c.status_message == 'INSERT 0 2', "a later statement failed: the tag of the last one that completed (#{c.status_message.inspect})")
raises { c.query('FAIL') }
check(c.status_message.nil?, 'the first statement failed: nil')
c.do('INS')
check(c.status_message == 'INSERT 0 5', 'do sets it too')
c.autocommit = false
c.query('INS')
check(c.status_message == 'INSERT 0 5', 'the BEGIN that autocommit false sends first is not the tag of the call')
c.rollback
c.close

# ---- 5 call_procedure -------------------------------------------------------------
c = connect(f.fake)
c.call_procedure('ADMIN.ADD_ONE', 41, "it's")
check(f.seen.last == "CALL ADMIN.ADD_ONE( 41, 'it''s')" || f.seen.last.start_with?('CALL ADMIN.ADD_ONE('), "CALL with bound values (#{f.seen.last})")
check(!f.seen.last.include?('?'), 'the placeholders are replaced')
c.call_procedure('P')
check(f.seen.last == 'CALL P()', "no parameters (#{f.seen.last})")
c.call_procedure('"My Proc"', nil)
check(f.seen.last.include?('CALL "My Proc"(') && f.seen.last.include?('NULL'), "a quoted name, a NULL (#{f.seen.last})")
n = f.seen.size
['p(); DROP TABLE t', 'a.b.c', 'p --', '', 'p q', "p\n(", 'a."b', nil, :p, '1p'].each do |bad|
  check(raises(SmartWire::Error, 'not a procedure name') { c.call_procedure(bad) }, "the name #{bad.inspect} is refused")
end
check(f.seen.size == n, 'a refused name sends nothing')
c.close
f.fake.close

finish!
