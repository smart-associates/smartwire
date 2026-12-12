#!/usr/bin/env ruby
# Test for #983, part 5: Fiber-scheduler friendly I/O.
# Under a Fiber scheduler (Ruby 3.0+), a wait for the server must yield to
# other fibers of the thread. IO.select does not call the scheduler on
# Ruby 3.0 (measured: no io_wait call), so one wait blocked every fiber of
# the thread. The driver now waits with IO#wait_readable and
# IO#wait_writable, which call the scheduler hook io_wait.
# Each case: one fiber runs a driver call that waits about 0.4 s for the
# fake server; a second fiber ticks every 20 ms. The ticks DURING the call
# prove that the wait yielded.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4

# A small select-based Fiber scheduler (the hooks of Ruby 3.0).
class TestScheduler
  attr_reader :io_waits

  def initialize
    @readable = {}
    @writable = {}
    @waiting = {}
    @ready = []
    @blocking = 0
    @io_waits = 0
    @urgent = IO.pipe
    @lock = Mutex.new
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def run
    while @readable.any? || @writable.any? || @waiting.any? || @blocking.positive? || @ready.any?
      t = @waiting.values.min
      t = t ? [t - now, 0].max : nil
      t = 0 if @ready.any?
      r, w = IO.select(@readable.keys + [@urgent.first], @writable.keys, [], t)
      fired = {}
      r&.each do |io|
        next @urgent.first.read_nonblock(64, exception: false) if io == @urgent.first

        f = @readable.delete(io)
        fired[f] = IO::READABLE if f
      end
      w&.each do |io|
        f = @writable.delete(io)
        fired[f] = (fired[f] || 0) | IO::WRITABLE if f
      end
      fired.each { |f, ev| f.resume(ev) if f.alive? }
      t = now
      @waiting.select { |_f, d| d <= t }.each_key do |f|
        @waiting.delete(f)
        f.resume if f.alive?
      end
      ready = @lock.synchronize { @ready.slice!(0..) }
      ready.each { |f| f.resume if f.alive? }
    end
  end

  def io_wait(io, events, timeout)
    @io_waits += 1
    f = Fiber.current
    @readable[io] = f if (events & IO::READABLE).nonzero?
    @writable[io] = f if (events & IO::WRITABLE).nonzero?
    @waiting[f] = now + timeout if timeout
    r = Fiber.yield
    r || false
  ensure # also when Fiber#raise ends the wait (#1026)
    @waiting.delete(f)
    @readable.delete(io)
    @writable.delete(io)
  end

  def kernel_sleep(d = nil)
    @waiting[Fiber.current] = now + d if d
    Fiber.yield
    true
  end

  def block(_blocker, timeout = nil)
    @waiting[Fiber.current] = now + timeout if timeout
    @blocking += 1
    begin
      Fiber.yield
    ensure
      @blocking -= 1
      @waiting.delete(Fiber.current)
    end
  end

  def unblock(_blocker, fiber)
    @lock.synchronize { @ready << fiber }
    @urgent.last.write_nonblock('.', exception: false)
  end

  def close = run
  def fiber(&blk) = Fiber.new(blocking: false, &blk).tap(&:resume)
end

# Run blk in a fiber beside a ticker fiber; return [ticks during blk, blk value or error].
def beside_ticker
  ticks = 0
  during = nil
  out = nil
  hooks = 0
  Thread.new do
    s = TestScheduler.new
    Fiber.set_scheduler(s)
    stop = false
    Fiber.schedule do
      start = ticks
      begin
        out = yield
      rescue StandardError => e
        out = e
      end
      during = ticks - start
      stop = true
      hooks = s.io_waits
    end
    Fiber.schedule do
      until stop
        ticks += 1
        sleep 0.02
      end
    end
  end.join
  [during, out, hooks]
end

fake = FakeNps.new do |sql, c, f|
  case sql
  when 'SLOW'
    sleep 0.4
    c.write(row_desc + data_row(1) + done + ready)
  when 'NEVER' # answers only after a cancel
    f.wait_cancel(5)
    c.write(server_error('ERROR:  Query was cancelled.'))
  else c.write(row_desc + data_row(1) + done + ready)
  end
end

# 1. The handshake (connect_timeout: the deadline reads).
fake.login_delay = 0.4
during, out, hooks = beside_ticker { connect(fake, connect_timeout: 5) }
check(out.is_a?(SmartWire::Client), "connect under the scheduler: #{out.inspect}")
check(during >= 5, "the handshake wait yielded to the other fiber: #{during} ticks, #{hooks} io_wait calls")
out.close if out.is_a?(SmartWire::Client)
fake.login_delay = nil

c = connect(fake)
# 2. each_row with timeout: (the server-wait budget).
during, out, = beside_ticker { n = 0; c.each_row('SLOW', timeout: 5) { n += 1 }; n }
check(out == 1, "each_row under the scheduler: #{out.inspect}")
check(during >= 5, "the each_row timeout wait yielded: #{during} ticks")

# 3. A timeout: the cancel connection and the drain after it.
during, out, = beside_ticker { c.each_row('NEVER', timeout: 0.1) { nil } }
check(out.is_a?(SmartWire::QueryTimeoutError), "timeout raises 57014: #{out.inspect}")
check(during >= 3, "the cancel and the drain yielded: #{during} ticks")
check(c.query('SELECT 1').rows == [['1']], 'the connection is in step after the timeout')

# 4. A plain query (readpartial: already fiber friendly; kept as a guard).
during, out, = beside_ticker { c.query('SLOW').rows }
check(out == [['1']] && during >= 5, "query wait yielded: #{during} ticks")

# 5. (#1026 S5) Two callers on one Client: the second is refused, nothing
# is sent. Before, fiber B wrote its statement while fiber A waited for its
# answer: B read A's answer, and A read B's (or the stream broke).
n = fake.seen.size
ra = rb = nil
Thread.new do
  Fiber.set_scheduler(TestScheduler.new)
  Fiber.schedule { ra = (c.query('SLOW').rows rescue $!) }
  Fiber.schedule { rb = (c.query('SELECT 2').rows rescue $!) }
end.join
check(ra == [['1']], "fiber A gets its own answer: #{ra.inspect}")
check(rb.is_a?(SmartWire::Error) && rb.message.include?('busy'), "fiber B is refused: #{rb.inspect}")
check(fake.seen[n..] == ['SLOW'], "only A's statement was sent: #{fake.seen[n..].inspect}")
check(c.query('SELECT 3').rows == [['1']], 'the connection is in step after the refusal')
# The same from two threads.
n = fake.seen.size
ta = Thread.new { c.query('SLOW').rows rescue $! }
sleep 0.1
tb = (c.query('SELECT 2').rows rescue $!)
check(ta.value == [['1']], "thread A gets its answer: #{ta.value.inspect}")
check(tb.is_a?(SmartWire::Error) && tb.message.include?('busy'), "thread B is refused: #{tb.inspect}")
check(fake.seen[n..] == ['SLOW'], "only A's statement was sent: #{fake.seen[n..].inspect}")
# A call from inside the on_notice handler (same fiber) would interleave too.
nf = FakeNps.new { |_q, sock, _f| sock.write(msg('N', "NOTICE:  hi\n\0") + row_desc + data_row(1) + done + ready) }
inner = nil
cn = connect(nf, on_notice: ->(_t) { inner = (cn.query('SELECT 9') rescue $!) })
check(cn.query('SELECT 1').rows == [['1']], 'the outer statement completes')
check(inner.is_a?(SmartWire::Error) && inner.message.include?('busy'), "a call from the handler is refused: #{inner.inspect}")
check(nf.seen.count { |q| q == 'SELECT 9' }.zero?, 'the inner statement was not sent')
cn.close
nf.close

# 6. (#1026 M3) Fiber#raise during the drain after a cancel (Async::Task#stop
# raises in the task this way). handle_interrupt does not hold it back. The
# drain must still read the answer to 'Z' (bounded by the cancel deadline),
# and only then raise. Before, the raise left the drain and the driver
# closed the socket under the running statement (NPS 7.2 restarts).
slowcancel = FakeNps.new do |sql, sock, f|
  if sql == 'LONG'
    f.wait_cancel(5)
    sleep 1.0 # the server needs 1 s to end the cancelled statement
    sock.write(server_error('ERROR:  Query was cancelled.'))
  else sock.write(row_desc + data_row(1) + done + ready)
  end
end
[:query, :each_row].each do |how|
  cm = connect(slowcancel)
  cm.query_timeout = 0.2 if how == :query
  out = nil
  Thread.new do
    Fiber.set_scheduler(TestScheduler.new)
    q = Fiber.schedule do
      how == :query ? cm.query('LONG') : cm.each_row('LONG', timeout: 0.2) { nil }
    rescue Exception => e # rubocop:disable Lint/RescueException
      out = e
    end
    Fiber.schedule do
      sleep 0.6 # the drain after the cancel runs now
      q.raise(RuntimeError, 'task stopped') if q.alive?
    end
  end.join
  check(out.is_a?(RuntimeError) && out.message == 'task stopped', "#{how}: the Fiber#raise goes to the caller: #{out.inspect}")
  check(!cm.closed?, "#{how}: the socket stayed open: the drain read the answer to 'Z'")
  check(!cm.closed? && cm.query('SELECT 1').rows == [['1']], "#{how}: the connection is in step after the drain")
  cm.close unless cm.closed?
end
slowcancel.close
c.close
fake.close
finish!
