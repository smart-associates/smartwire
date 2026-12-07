#!/usr/bin/env ruby
# Test for #188: on a timeout or an interrupt while a statement runs, the
# driver must not close the socket (NPS 7.2 restarts when a client closes
# mid-query). It sends the NPS CancelRequest on a new connection, waits until
# the server closes that connection, drains the answer to 'Z' within one
# deadline, and closes only if that fails.
#
# Offline: a loopback fake appliance does the login (with BackendKeyData
# 'K'), answers queries by script, and accepts the 16-byte CancelRequest on
# a second connection to the same port.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
# A hung driver must fail the test, not hang CI.
Thread.new { sleep 180; warn 'FAILED: watchdog: the test did not end in 180 s'; exit!(1) }
def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

PID = 4242
KEY = 0x5eed1234

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

def answer_42
  msg('T', [1].pack('s>') + "?column?\0" + [23, 4, -1].pack('l> s> l>') + "\0") +
    msg('D', "\x80".b + [6].pack('l>') + '42') + msg('C', "SELECT 1\0") + msg('Z')
end

CANCELLED = msg('E', "ERROR:  Query was cancelled.\n\0") + msg('Z')

# One fake appliance per scenario. on_query(sql, sock, fake) answers a query;
# on_cancel(fake) runs for each CancelRequest, then the cancel socket closes.
class FakeNps
  attr_reader :port, :queries, :cancels, :main_eof
  attr_accessor :applied

  def initialize(on_query:, on_cancel: nil)
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @queries = Queue.new
    @seen = []
    @cancels = []
    @cancel_q = Queue.new
    @on_query = on_query
    @on_cancel = on_cancel
    @main_eof = false
    @thread = Thread.new { serve }
  end

  def seen = @seen.dup
  def wait_cancel(secs = 8)
    Timeout.timeout(secs) { @cancel_q.pop }
  rescue Timeout::Error
    nil
  end

  def close
    @server.close rescue nil
    @thread.kill
  end

  private

  def serve
    loop do
      c = @server.accept
      head = c.read(8)
      if head && head.unpack('l>l>') == [16, 80_877_102]
        Thread.new { cancel_conn(c) }
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def cancel_conn(c)
    pid, key = c.read(8).unpack('l>l>')
    @cancels << [pid, key]
    @on_cancel&.call(self)
    @cancel_q << true
    c.close
  end

  def main_conn(c, head)
    buf = head
    loop do # handshake frames: int32 length (with itself) + int16 opcode ...
      buf += c.read(4 - buf.bytesize) if buf.bytesize < 4
      n = buf.unpack1('N')
      payload = (buf[4..] || '') + c.read(n - buf.bytesize)
      buf = ''.b
      op = payload.unpack1('n')
      break if op == 1000 # CLIENT_DONE: no answer

      c.write('N')
    end
    c.write('R' + [0].pack('N') + msg('K', [PID, KEY].pack('l>l>')) + msg('Z'))
    loop do
      t = c.read(1)
      (@main_eof = true; break) if t.nil?
      c.read(4)
      sql = +''.b
      while (ch = c.read(1)) != "\0"
        (@main_eof = true; return) if ch.nil?
        sql << ch
      end
      @seen << sql
      if sql.start_with?('set ')
        c.write(msg('C', "SET VARIABLE\0") + msg('Z'))
      else
        @on_query.call(sql, c, self)
      end
    end
  rescue IOError, SystemCallError
    @main_eof = true
  end
end

def connect(fake) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')

def default_answer(sql, c)
  c.write(sql == 'SELECT 42' ? answer_42 : msg('C', "#{sql}\0") + msg('Z'))
end

# 1. A timeout mid-query: cancel with the right key, drain, connection stays usable.
fake = FakeNps.new(on_query: lambda { |sql, c, f|
  if sql == 'SLOW'
    c.write(CANCELLED) if f.wait_cancel
  else
    default_answer(sql, c)
  end
})
c = connect(fake)
err = begin
  Timeout.timeout(0.5) { c.query('SLOW') }
  nil
rescue Exception => e # rubocop:disable Lint/RescueException
  e
end
check(err.is_a?(Timeout::Error), "timeout: the caller must get its Timeout::Error, got #{err.inspect}")
check(fake.cancels == [[PID, KEY]], "timeout: one CancelRequest with the login key expected, got #{fake.cancels}")
r = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
check(r.respond_to?(:rows) && r.rows == [['42']], "timeout: the next query must return 42, got #{r.inspect}")
check(!fake.main_eof, 'timeout: the driver must not close the socket')
puts 'ok #188 timeout mid-query: CancelRequest sent, answer drained, next query = 42'

# 2. The public cancel from another thread: the statement ends with the server error.
t = Thread.new { sleep 0.3; c.cancel }
err = begin; Timeout.timeout(10) { c.query('SLOW') }; nil; rescue StandardError => e; e; end
check((t.value rescue nil) == true, 'cancel: must return true when the server took the request')
check(err && err.message.include?('Query was cancelled'), "cancel: the statement must fail with the server error, got #{err.inspect}")
r = c.query('SELECT 42')
check(r.rows == [['42']], "cancel: next query must return 42, got #{r.rows.inspect}")
puts 'ok #188 Client#cancel from another thread: statement cancelled, next query = 42'
c.close
fake.close

# 3. A late cancel: the statement ends on its own just as the cancel arrives,
# and the server applies the cancel 1 s later. The next statement must not be
# the one that is cancelled.
hit = nil
fake = FakeNps.new(
  on_query: lambda { |sql, c2, f|
    if sql == 'LATE'
      c2.write(msg('C', "SELECT 0\0") + msg('Z')) if f.wait_cancel
    elsif !f.applied && !f.cancels.empty?
      hit = sql
      c2.write(CANCELLED) # the late cancel stops this statement
    else
      default_answer(sql, c2)
    end
  },
  on_cancel: lambda { |f|
    f.instance_variable_get(:@cancel_q) << true # LATE ends on its own now
    sleep 1.0
    f.applied = true
  }
)
c = connect(fake)
err = begin; Timeout.timeout(0.5) { c.query('LATE') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error), "late: Timeout::Error expected, got #{err.inspect}")
r = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
check(r.respond_to?(:rows) && r.rows == [['42']], "late: the next query must get its own answer, got #{r.inspect}")
check(hit.nil?, "late: the late cancel hit the next statement #{hit.inspect}")
puts 'ok #188 late cancel: the driver waits for the cancel socket, next query = 42'
c.close
fake.close

# 4. A cancel that lands after BEGIN completed: the driver rolls back.
fake = FakeNps.new(on_query: lambda { |sql, c2, f|
  if sql == 'BEGIN'
    c2.write(msg('C', "BEGIN\0") + msg('Z')) if f.wait_cancel
  else
    default_answer(sql, c2)
  end
})
c = connect(fake)
err = begin; Timeout.timeout(0.5) { c.query('BEGIN') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error), "begin: Timeout::Error expected, got #{err.inspect}")
r = c.query('SELECT 42')
check(r.rows == [['42']], 'begin: next query = 42')
check(fake.seen.last(2) == ['ROLLBACK', 'SELECT 42'], "begin: ROLLBACK must follow, got #{fake.seen.inspect}")
puts 'ok #188 cancel after BEGIN completed: the driver sent ROLLBACK'
c.close
fake.close

# 6. F2 addendum 3: cancel() from another thread fires just as the statement
# ends by itself, and the server applies it 1 s later. The next statement
# must return its own answer. cancel() when idle sends nothing.
hit = nil
fake = FakeNps.new(
  on_query: lambda { |sql, c2, f|
    if sql == 'QUICK'
      sleep 0.3
      c2.write(msg('C', "SELECT 0\0") + msg('Z'))
    elsif !f.applied && !f.cancels.empty?
      hit = sql
      c2.write(CANCELLED)
    else
      default_answer(sql, c2)
    end
  },
  on_cancel: lambda { |f| sleep 1.0; f.applied = true }
)
c = connect(fake)
check(c.cancel == false && fake.cancels.empty?, 'idle: cancel() must send nothing when no statement runs')
t = Thread.new { sleep 0.29; c.cancel }
r1 = begin; c.query('QUICK'); rescue StandardError => e; e; end
r2 = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
t.join
check(!r1.is_a?(Exception) || r1.message.include?('cancelled'), "race: QUICK gave #{r1.inspect}")
check(r2.respond_to?(:rows) && r2.rows == [['42']], "race: the next statement must get its own answer, got #{r2.inspect}")
check(hit.nil?, "race: the cancel hit the next statement #{hit.inspect}")
puts "ok #188 cancel() racing the end of a statement (#{fake.cancels.size} sent): next query = 42"
c.close
fake.close

# 5. A trickling server: the drain ends at its deadline and closes.
SmartWire::Client.drain_seconds = 2
fake = FakeNps.new(on_query: lambda { |sql, c2, f|
  if sql == 'TRICKLE'
    f.wait_cancel
    # A notice header that announces 1000 bytes, then one byte per 0.2 s:
    # only the drain deadline can end this.
    c2.write('N' + "\xFF\xFF\xFF\xFF".b + [1000].pack('N'))
    loop { c2.write('x'); sleep 0.2 }
  else
    default_answer(sql, c2)
  end
})
c = connect(fake)
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
err = begin; Timeout.timeout(0.5) { c.query('TRICKLE') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
el = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
check(err.is_a?(Timeout::Error), "trickle: Timeout::Error expected, got #{err.inspect}")
check(el > 2.0 && el < 5.0, "trickle: the drain must end at its deadline, took #{el.round(2)} s")
r = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
check(r.is_a?(SmartWire::Error) && r.message.include?('closed'), "trickle: the connection must be closed, got #{r.inspect}")
sleep 0.5
check(fake.main_eof, 'trickle: the server must see the close')
puts "ok #188 trickling server: drain stopped after #{el.round(1)} s and closed the connection"
SmartWire::Client.drain_seconds = 10
fake.close

# 7. F2 addendum 4: the first cancel is lost (the server ignores it). At half
# the drain deadline the driver sends it again; the call ends with the
# timeout and the connection stays open.
SmartWire::Client.drain_seconds = 4
fake = FakeNps.new(on_query: lambda { |sql, c2, f|
  if sql == 'DEAF'
    f.wait_cancel # the first cancel is ignored
    c2.write(CANCELLED) if f.wait_cancel
  else
    default_answer(sql, c2)
  end
})
c = connect(fake)
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
err = begin; Timeout.timeout(0.5) { c.query('DEAF') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
el = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
check(err.is_a?(Timeout::Error), "deaf: Timeout::Error expected, got #{err.inspect}")
check(fake.cancels.size == 2, "deaf: two CancelRequests expected, got #{fake.cancels.size}")
check(el < 4.4, "deaf: the second cancel must end the drain before the deadline, took #{el.round(2)} s")
r = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
check(r.respond_to?(:rows) && r.rows == [['42']], "deaf: the connection must stay open, got #{r.inspect}")
check(!fake.main_eof, 'deaf: the driver must not close the socket')
puts "ok #188 lost first cancel: resent at half the deadline after #{el.round(1)} s, next query = 42"
SmartWire::Client.drain_seconds = 10
c.close
fake.close

# 8. F2 addendum 4: close from another thread while a query runs cancels and
# drains first; the query ends with the server error, then the socket closes.
fake = FakeNps.new(on_query: lambda { |sql, c2, f|
  if sql == 'SLOW'
    c2.write(CANCELLED) if f.wait_cancel
  else
    default_answer(sql, c2)
  end
})
c = connect(fake)
qt = Thread.new { begin; c.query('SLOW'); nil; rescue StandardError => e; e; end }
sleep 0.3
c.close
err = qt.value
check(err && err.message.include?('Query was cancelled'), "close: the query must end with the cancel error, got #{err.inspect}")
check(fake.cancels.size == 1, "close: one CancelRequest expected, got #{fake.cancels.size}")
sleep 0.3
check(fake.main_eof, 'close: the socket must be closed after the drain')
puts 'ok #188 close from another thread: cancelled and drained before the close'
fake.close

# 9. A timeout whose class is a StandardError (Timeout.timeout(n, klass)) is
# an interrupt too: cancel and drain, not a driver error.
MyTimeout = Class.new(StandardError)
[MyTimeout, Timeout::Error].each do |klass|
  fake = FakeNps.new(on_query: lambda { |sql, c2, f|
    if sql == 'SLOW'
      c2.write(CANCELLED) if f.wait_cancel
    else
      default_answer(sql, c2)
    end
  })
  c = connect(fake)
  err = begin; Timeout.timeout(0.5, klass) { c.query('SLOW') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
  check(err.is_a?(klass), "#{klass}: the caller must get its #{klass}, got #{err.inspect}")
  check(fake.cancels == [[PID, KEY]], "#{klass}: one CancelRequest expected, got #{fake.cancels}")
  r = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
  check(r.respond_to?(:rows) && r.rows == [['42']], "#{klass}: the next query must return 42, got #{r.inspect}")
  puts "ok #188 Timeout.timeout(n, #{klass}): cancelled and drained, next query = 42"
  c.close
  fake.close
end

# 10. Rule F: a driver error while a statement runs closes the connection.
fake = FakeNps.new(on_query: lambda { |sql, c2, _f|
  sql == 'BAD' ? c2.write("?\0\0\0\0\0\0\0\0") : default_answer(sql, c2)
})
c = connect(fake)
err = begin; c.query('BAD'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::Error), "driver error: SmartWire::Error expected, got #{err.inspect}")
r = begin; c.query('SELECT 42'); rescue StandardError => e; e; end
check(r.is_a?(SmartWire::Error) && r.message.include?('closed'), "driver error: the connection must be closed, got #{r.inspect}")
puts 'ok #188 driver error mid-statement: the connection is closed'
c.close
fake.close

exit($failures.zero? ? 0 : 1)
