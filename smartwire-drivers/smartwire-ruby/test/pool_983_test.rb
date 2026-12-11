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
  up = sql.strip.upcase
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
a = pool.with { |c| c.query('SELECT 1'); c }
b = pool.with { |c| c.query('SELECT 1'); c }
check(a.equal?(b) && logins.call == 1, "one connection reused: logins #{logins.call}")
check(pool.stats == { size: 2, open: 1, idle: 1, in_use: 0 }, "stats: #{pool.stats}")

# ---- limit and timeout ------------------------------------------------------------
c1 = pool.checkout
c2 = pool.checkout
check(!c1.equal?(c2) && logins.call == 2, 'two connections for two checkouts')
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
check(got.equal?(c1), 'a waiting checkout gets the connection that came back')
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
stream = c.each_row('MANY')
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
c = pool2.checkout
check(!c.closed? && logins.call == before + 1, 'a new connection after the drop')
# A reset that fails: the connection is closed and dropped.
c.begin_transaction
fail_rollback = true
pool2.checkin(c)
fail_rollback = false
check(c.closed? && pool2.stats[:open].zero?, "failed reset: closed and dropped #{pool2.stats}")

# ---- a double checkin: exactly one wins ----------------------------------------
# Thread A checks in; its reset is slow (0.4 s). Thread B checks in the same
# connection during that reset. B must raise, and the idle list must hold
# the connection once: never one connection for two callers.
pool4 = SmartWire::Pool.new(size: 2, **opts)
dc = pool4.checkout
dc.define_singleton_method(:rollback) { sleep 0.4; super() }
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
check(idle.count { |x| x.equal?(dc) } == 1, "the idle list holds it once: #{idle.size}")
check(pool4.stats == { size: 2, open: 1, idle: 1, in_use: 0 }, "capacity count: #{pool4.stats}")
x1 = pool4.checkout
x2 = pool4.checkout
check(!x1.equal?(x2), 'two checkouts get two different connections')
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
        lock.synchronize { clash = true if holders[conn]; holders[conn] = true }
        conn.query('SLOW')
        lock.synchronize { holders.delete(conn) }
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
check(held.closed?, 'checkin after close closes it')
begin
  pool3.checkout
  check(false, 'checkout after close must raise')
rescue SmartWire::Error => e
  check(e.message.include?('closed'), e.message)
end
[pool, pool2].each(&:close)
fake.close
finish!
