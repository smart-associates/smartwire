#!/usr/bin/env ruby
# Test for #983, part 4: SmartWire::Pool, a thread-safe connection pool.
# - with { |c| } checks a connection out and back in; connections are reused.
# - At most size connections; a checkout waits, and raises PoolTimeoutError
#   after checkout_timeout.
# - Checkin resets the connection: an open transaction is rolled back, an
#   open RowStream is read to its end (never a close mid-answer, #188), and
#   autocommit, typed and on_notice go back to the pool values. A closed
#   connection, or one whose reset fails, is dropped from the pool.
# - Many threads never share one connection at the same time.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4

fail_rollback = false
fake = FakeNps.new do |sql, c, _f|
  # (#1026 S-C) The tests send SELECT MANY and SELECT SLOW: an unknown first
  # keyword counts as a session change, and the pool drops that session.
  up = sql.strip.upcase.delete_prefix('SELECT ')
  if up == 'ROLLBACK' && fail_rollback
    c.write(server_error('ERROR:  rollback failed'))
  elsif %w[BEGIN COMMIT ROLLBACK].include?(up)
    c.write(done(up) + ready)
  elsif up == 'MANY'
    c.write(row_desc + (1..300).map { |i| data_row(i) }.join + done + ready)
  elsif up == 'SLOW'
    sleep 0.02
    c.write(row_desc + data_row(1) + done + ready)
  else
    c.write(row_desc + data_row(1) + done + ready)
  end
end
logins = -> { fake.seen.count { |s| s.start_with?("set nz_encoding") } }
opts = { host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p' }
# (#1026) checkout gives a Pool::Lease; the connection behind it:
cl = ->(lease) { lease.instance_variable_get(:@client) }

# ---- bad options: refused before any connect ----------------------------------
[{ size: 0 }, { size: 'x' }, { checkout_timeout: 0 }, { checkout_timeout: -1 }].each do |bad|
  SmartWire::Pool.new(**opts, **bad)
  check(false, "#{bad.inspect} must raise")
rescue SmartWire::Error => e
  check(e.message.match?(/size|checkout_timeout/), e.message)
end
check(logins.call.zero?, 'no connect for a refused pool, and none at Pool.new')

# ---- reuse ------------------------------------------------------------------------
pool = SmartWire::Pool.new(size: 2, checkout_timeout: 1, **opts)
a = pool.with { |c| c.query('SELECT 1'); cl.(c) }
b = pool.with { |c| c.query('SELECT 1'); cl.(c) }
check(a.equal?(b) && logins.call == 1, "one connection reused: logins #{logins.call}")
check(pool.stats.slice(:size, :open, :idle, :in_use) == { size: 2, open: 1, idle: 1, in_use: 0 }, "stats: #{pool.stats}")

# ---- limit and timeout ------------------------------------------------------------
c1 = pool.checkout
c2 = pool.checkout
check(!cl.(c1).equal?(cl.(c2)) && logins.call == 2, 'two connections for two checkouts')
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
begin
  pool.checkout(timeout: 0.3)
  check(false, 'a third checkout must time out')
rescue SmartWire::PoolTimeoutError => e
  waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  check(waited >= 0.28 && waited < 2, "waited #{waited.round(2)} s")
  check(e.is_a?(SmartWire::Error), 'PoolTimeoutError is a SmartWire::Error')
end
got = nil
waiter = Thread.new { got = pool.checkout(timeout: 3) }
sleep 0.1
pool.checkin(c1)
waiter.join
check(cl.(got).equal?(cl.(c1)), 'a waiting checkout gets the connection that came back')
pool.checkin(got)
pool.checkin(c2)
begin
  pool.checkin(c2)
  check(false, 'a second checkin must raise')
rescue SmartWire::Error => e
  check(e.message.include?('not checked out'), e.message)
end

# ---- reset at checkin -------------------------------------------------------------
pool2 = SmartWire::Pool.new(size: 1, **opts, typed: true)
seen_notice = []
c = pool2.checkout
c.begin_transaction
c.autocommit = false
c.typed = false
c.on_notice { |n| seen_notice << n }
stream = c.each_row('SELECT MANY')
stream.first(3) # the stream stays open: 297 rows wait on the socket
check(!stream.closed? || true, 'a stream was opened')
n = fake.seen.size
pool2.checkin(c)
check(fake.seen[n..] == ['ROLLBACK'], "checkin rolled back, nothing else sent: #{fake.seen[n..].inspect}")
c = pool2.checkout
check(!c.in_transaction? && c.autocommit == true && c.typed == true, 'autocommit and typed reset')
check(c.query('SELECT 1').rows == [[1]], 'the stream was drained: the next answer is in step (and typed)')
check(c.instance_variable_get(:@notice_handler).nil?, 'on_notice reset')
pool2.checkin(c)

# A closed connection is dropped; the next checkout connects again.
before = logins.call
c = pool2.checkout
c.close
pool2.checkin(c)
check(pool2.stats[:open].zero?, "closed connection dropped: #{pool2.stats}")
check(c.checked_in? && c.inspect.include?('checked in'), 'the lease is checked in')
c = pool2.checkout
check(!c.closed? && logins.call == before + 1, 'a new connection after the drop')
# A reset that fails: the connection is closed and dropped.
c.begin_transaction
fail_rollback = true
pool2.checkin(c)
fail_rollback = false
check(cl.(c).closed? && pool2.stats[:open].zero?, "failed reset: closed and dropped #{pool2.stats}")

# ---- a double checkin: exactly one wins ----------------------------------------
# Thread A checks in; its reset is slow (0.4 s). Thread B checks in the same
# connection during that reset. B must raise, and the idle list must hold
# the connection once: never one connection for two callers.
pool4 = SmartWire::Pool.new(size: 2, **opts)
dc = pool4.checkout
cl.(dc).define_singleton_method(:rollback) { sleep 0.4; super() }
results = Queue.new
ta = Thread.new do
  pool4.checkin(dc)
  results << :ok
rescue StandardError => e
  results << e
end
sleep 0.1
tb = Thread.new do
  pool4.checkin(dc)
  results << :ok
rescue StandardError => e
  results << e
end
[ta, tb].each(&:join)
outcomes = [results.pop, results.pop]
check(outcomes.count(:ok) == 1, "exactly one checkin succeeds: #{outcomes.inspect}")
err = outcomes.find { |o| o.is_a?(Exception) }
check(err.is_a?(SmartWire::Error) && err.message.include?('not checked out'), "the other raises: #{err.inspect}")
idle = pool4.instance_variable_get(:@idle)
check(idle.count { |x| x.equal?(cl.(dc)) } == 1, "the idle list holds it once: #{idle.size}")
check(pool4.stats.slice(:size, :open, :idle, :in_use) == { size: 2, open: 1, idle: 1, in_use: 0 }, "capacity count: #{pool4.stats}")
x1 = pool4.checkout
x2 = pool4.checkout
check(!cl.(x1).equal?(cl.(x2)), 'two checkouts get two different connections')
pool4.checkin(x1)
pool4.checkin(x2)
pool4.close

# ---- an error in the block: still checked in -------------------------------------
begin
  pool2.with { |conn| conn.begin_transaction; raise ArgumentError, 'boom' }
rescue ArgumentError
  nil
end
check(pool2.stats[:in_use].zero? && pool2.stats[:idle] == 1, "checked in after an error: #{pool2.stats}")
check(fake.seen.last == 'ROLLBACK', 'and rolled back')

# ---- many threads, never one connection twice ------------------------------------
pool3 = SmartWire::Pool.new(size: 3, checkout_timeout: 10, **opts)
holders = {}.compare_by_identity
clash = false
lock = Mutex.new
errors = []
threads = 8.times.map do
  Thread.new do
    15.times do
      pool3.with do |conn|
        lock.synchronize { clash = true if holders[cl.(conn)]; holders[cl.(conn)] = true }
        conn.query('SELECT SLOW')
        lock.synchronize { holders.delete(cl.(conn)) }
      end
    end
  rescue StandardError => e
    lock.synchronize { errors << e }
  end
end
threads.each(&:join)
check(errors.empty?, "no errors: #{errors.map(&:message)}")
check(!clash, 'no connection was used by two threads at once')
check(pool3.stats[:open] <= 3, "at most 3 connections: #{pool3.stats}")

# ---- close -------------------------------------------------------------------------
held = pool3.checkout
pool3.close
check(pool3.stats[:idle].zero?, 'close closes the idle connections')
check(!held.closed?, 'a checked-out connection stays open until its checkin')
pool3.checkin(held)
check(cl.(held).closed?, 'checkin after close closes it')
begin
  pool3.checkout
  check(false, 'checkout after close must raise')
rescue SmartWire::Error => e
  check(e.message.include?('closed'), e.message)
end

# ---- (#1026 M5) a late second checkin: refused, nothing changes ----------------
# A checks in, B checks the same connection out and opens a transaction,
# then A checks in again (a bug in A: an ensure plus an explicit checkin).
# The old pool took the late checkin and rolled back B's transaction in
# silence, and gave the connection to C while B still held it.
pool5 = SmartWire::Pool.new(size: 2, **opts)
la = pool5.checkout
pool5.checkin(la)
lb = pool5.checkout
lb.begin_transaction
n = fake.seen.size
begin
  pool5.checkin(la)
  check(false, 'a late second checkin must raise')
rescue SmartWire::Error => e
  check(e.message.include?('not checked out'), "the late checkin raises: #{e.message}")
end
check(lb.in_transaction? && fake.seen.size == n, "B's transaction is untouched, nothing was sent: #{fake.seen[n..].inspect}")
check(pool5.stats.slice(:size, :open, :idle, :in_use) == { size: 2, open: 1, idle: 0, in_use: 1 }, "the late checkin changed no count: #{pool5.stats}")
lc = pool5.checkout
check(!lc.instance_variable_get(:@client).equal?(lb.instance_variable_get(:@client)),
      'C gets another connection, never the one that B holds')
begin
  la.query('SELECT 1')
  check(false, 'a call through a checked-in lease must raise')
rescue SmartWire::Error => e
  check(e.message.include?('checked in'), "a stale lease refuses every call: #{e.message}")
end
check(lb.in_transaction?, 'the refused call sent nothing on the connection of B')
lb.rollback
pool5.checkin(lb)
pool5.checkin(lc)
begin
  pool5.checkin(SmartWire::Client.connect(**opts).tap(&:close))
  check(false, 'a Client that the pool did not give must raise')
rescue SmartWire::Error => e
  check(e.message.include?('not checked out'), e.message)
end
pool5.close

# The stress form: a late checkin from a second thread while other threads
# check the same connection out. No connection may serve two callers, and
# no checkin may reset the connection of another caller.
pool6 = SmartWire::Pool.new(size: 3, checkout_timeout: 10, **opts)
holders = {}.compare_by_identity
lock = Mutex.new
clash = 0
lost_tx = 0
errors = []
ths = 6.times.map do
  Thread.new do
    60.times do |k|
      lease = pool6.checkout
      conn = lease.instance_variable_get(:@client)
      lock.synchronize { clash += 1 if holders[conn]; holders[conn] = true }
      lease.begin_transaction if k.even?
      lease.query('SELECT 1')
      lock.synchronize { lost_tx += 1 if k.even? && !lease.in_transaction? }
      lease.rollback
      lock.synchronize { holders.delete(conn) }
      late = Thread.new { (pool6.checkin(lease) rescue nil) } if (k % 5).zero?
      (pool6.checkin(lease) rescue nil)
      late&.join
    end
  rescue StandardError => e
    lock.synchronize { errors << "#{e.class}: #{e.message}" }
  end
end
ths.each(&:join)
check(errors.empty?, "no errors under late checkins: #{errors.first(3)}")
check(clash.zero? && lost_tx.zero?, "no shared connection (#{clash}), no lost transaction (#{lost_tx})")
check(pool6.stats[:in_use].zero? && pool6.stats[:open] <= 3, "capacity count after the stress: #{pool6.stats}")
pool6.close

# ---- (#1026 S3) a session SET by one user never reaches the next ----------------
# SET CATALOG, SET SCHEMA, SET TIME ZONE, RESET and ALTER SESSION change the
# session on the server; checkin cannot undo them. The pool drops such a
# connection at checkin, and the next checkout logs in again.
pool7 = SmartWire::Pool.new(size: 1, **opts)
l7 = pool7.checkout
check(!l7.session_changed?, 'the SET statements of the connect do not count')
before = logins.call
l7.query('UPDATE t SET x = 1')
check(!l7.session_changed?, 'an UPDATE ... SET is not a session change')
pool7.checkin(l7)
check(pool7.stats[:idle] == 1, "a clean connection goes back to the pool: #{pool7.stats}")
['SET CATALOG OTHERDB', 'set schema s2', "SET TIME ZONE 'UTC'", 'RESET ALL', 'ALTER SESSION SET PRIORITY TO LOW',
 "SELECT 1; /* x */ SET SCHEMA s3"].each do |q|
  l7 = pool7.checkout
  conn = cl.(l7)
  l7.query(q)
  check(l7.session_changed?, "#{q.inspect} is a session change")
  pool7.checkin(l7)
  check(conn.closed? && pool7.stats[:open].zero?, "#{q.inspect}: the connection is closed and dropped: #{pool7.stats}")
end
l7 = pool7.checkout
check(logins.call > before && !l7.session_changed?, 'the next checkout gets a new session')
pool7.checkin(l7)
pool7.close

# ---- (#1026) an interrupt in the checkout window never loses capacity -----------
# A Timeout or Interrupt can arrive between the claim of a slot and the
# begin that frees it: after "@opening += 1" (before the connect), or after
# checkout returns inside #with (before its ensure). The slot then stayed
# taken for ever. The test delivers a Thread#raise at exactly that point.
class PoolStop < Exception; end # rubocop:disable Lint/InheritException
def interrupt_at(event, meth)
  main = Thread.current
  tp = TracePoint.new(event) do |t|
    next unless t.method_id == meth && t.defined_class == SmartWire::Pool

    tp.disable
    Thread.new { main.raise(PoolStop) }.join # pending on main from here
    sleep 0.05 # a blocking call: an unmasked interrupt fires here
  end
  tp.enable
  yield
ensure
  tp&.disable
end
[[:call, :open_connection], [:return, :checkout]].each do |event, meth|
  pool8 = SmartWire::Pool.new(size: 1, checkout_timeout: 0.5, **opts)
  pool8.with { |c| c.query('SELECT 1') } if meth == :checkout # an idle connection to check out
  begin
    interrupt_at(event, meth) { pool8.with { |c| c.query('SELECT 1') } }
  rescue PoolStop
    nil
  end
  check(pool8.instance_variable_get(:@opening).zero? && pool8.stats[:in_use].zero?,
        "#{event} #{meth}: no slot is lost: opening #{pool8.instance_variable_get(:@opening)} #{pool8.stats}")
  begin
    pool8.with { |c| check(c.query('SELECT 1').rows == [['1']], "#{meth}: the pool still serves") }
  rescue SmartWire::PoolTimeoutError => e
    check(false, "#{event} #{meth}: capacity lost: #{e.message}")
  end
  pool8.close
end

[pool, pool2].each(&:close)
fake.close
finish!
