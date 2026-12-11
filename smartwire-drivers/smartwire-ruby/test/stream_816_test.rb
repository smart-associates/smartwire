#!/usr/bin/env ruby
# Test for #816: Client#each_row gives the rows as the driver reads them from
# the socket (a block, or a RowStream without a block). An early end (break,
# an exception in the block, RowStream#close) reads the rest of the answer
# and never closes the socket mid-answer (#188); inside a transaction it
# never cancels. The each_row timeout counts only the wait for the server.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4
CANCELLED = server_error('ERROR:  Query was cancelled.')

# Rows until the client cancels; then the cancel answer. One writer thread.
def rows_until_cancel(c, f, limit = 3000)
  base = f.cancels.size
  c.write(row_desc)
  i = 0
  while f.cancels.size == base && i < limit
    c.write((1..50).map { data_row(i += 1) }.join)
    sleep 0.002
  end
  c.write(f.cancels.size == base ? done + ready : CANCELLED)
end

gate = Queue.new
fake = FakeNps.new do |sql, c, f|
  case sql
  when 'R1000' then c.write(row_desc + (1..1000).map { |i| data_row(i) }.join + done + ready)
  when 'GATED' # 5 rows, then wait until the client has row 5
    c.write(row_desc + (1..5).map { |i| data_row(i) }.join)
    gate.pop
    c.write((6..8).map { |i| data_row(i) }.join + done + ready)
  when 'ENDLESS' then rows_until_cancel(c, f)
  when 'R200' then c.write(row_desc + (1..200).map { |i| data_row(i) }.join + done + ready)
  when 'BEGIN' then c.write(done('BEGIN') + ready)
  when 'ROLLBACK' then c.write(done('ROLLBACK') + ready)
  when 'R20' then c.write(row_desc + (1..20).map { |i| data_row(i) }.join + done + ready)
  when 'STALL' # 3 rows, then silence until the cancel arrives
    base = f.cancels.size
    c.write(row_desc + (1..3).map { |i| data_row(i) }.join)
    80.times { break if f.cancels.size > base; sleep 0.1 }
    c.write(CANCELLED)
  when 'TWO' then c.write(row_desc + data_row(1) + done + row_desc + data_row(2) + done + ready)
  when 'CUT' then c.write(row_desc + (1..5).map { |i| data_row(i) }.join); sleep 0.2; c.close
  else c.write(row_desc + data_row(42) + done + ready)
  end
end

def ok42?(conn)
  r = conn.query('SELECT 42')
  r.rows == [['42']]
rescue StandardError
  false
end

conn = connect(fake)

# 1. Block form: every row, in order; returns the count; columns.
got = []
n = conn.each_row('R1000') { |r| got << r[0].to_i }
check(n == 1000 && got == (1..1000).to_a, "block: 1000 rows in order expected, got n=#{n} size=#{got.size}")
check(conn.stream_columns&.map(&:name) == ['x'], "columns: #{conn.stream_columns.inspect}")
puts 'ok #816 each_row block: 1000 rows in order, count, columns'

# 2. Rows reach the block before the server ends the answer (true streaming).
seen = []
err = begin
  Timeout.timeout(10) { conn.each_row('GATED') { |r| seen << r[0]; gate << true if r[0] == '5' } }
  nil
rescue Exception => e # rubocop:disable Lint/RescueException
  e
end
check(err.nil? && seen.size == 8, "gated: row 5 must arrive before the server sends the rest; got #{err.inspect} #{seen.inspect}")
puts 'ok #816 rows arrive before the server ends the answer'

# 3. break after 10 rows outside a transaction: cancel, drain, usable.
k = 0
conn.each_row('ENDLESS') { |_| break if (k += 1) == 10 }
check(k == 10, "break: 10 rows expected, got #{k}")
check(fake.cancels.empty?, "break: an early end must send no CancelRequest, got #{fake.cancels.size}")
check(ok42?(conn) && !fake.main_eof, 'break: the next query must work on the same socket')
puts 'ok #816 break outside a transaction: no cancel, rest drained, next query = 42'

# 4. break inside a transaction: no cancel; the rest is read and dropped.
conn.query('BEGIN')
k = 0
conn.each_row('R200') { |_| break if (k += 1) == 10 }
check(fake.cancels.empty?, "tx: no CancelRequest inside a transaction, got #{fake.cancels.size}")
check(ok42?(conn), 'tx: the next query must work after the drain')
conn.query('ROLLBACK')
puts 'ok #816 break inside a transaction: no cancel, rest drained'

# 5. An exception in the block: drained, the same exception reaches the caller.
err = begin; conn.each_row('ENDLESS') { |_| raise ArgumentError, 'mine' }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(ArgumentError) && err.message == 'mine', "exception: own exception expected, got #{err.inspect}")
check(fake.cancels.empty? && ok42?(conn), 'exception: no cancel, drain, next query works')
err = begin; conn.each_row('ENDLESS') { |_| raise SmartWire::Error, 'own error type' }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err&.message == 'own error type' && ok42?(conn), "exception of the driver type: kept and drained, got #{err.inspect}")
puts 'ok #816 exception in the block: drained, exception unchanged'

# 6. RowStream: next, busy, close; Enumerable first(); Client#close drains.
s = conn.each_row('ENDLESS')
first = 10.times.map { s.next[0] }
check(first == (1..10).map(&:to_s), "next: #{first.inspect}")
s.close
check(s.closed? && fake.cancels.empty? && ok42?(conn), 'close: no cancel, the next query must work')
# (#816 review) Inside the block a second statement is busy: nothing sent.
berr = nil
conn.each_row('R20') do |_|
  before = fake.seen.size
  berr = begin; conn.query('SELECT 42'); nil; rescue SmartWire::Error => e; e; end
  check(fake.seen.size == before, 'busy: nothing may be sent')
  break
end
check(berr&.message&.start_with?('busy') && ok42?(conn), "busy in the block: a clear error, got #{berr.inspect}")
# (#816 review) A RowStream that the caller stops reading (or drops): the
# next statement on the connection drains it (no cancel); the stream then
# raises, never a normal end.
s = conn.each_row('ENDLESS')
3.times { s.next }
check(ok42?(conn), 'superseded: the next query must drain the open stream and work')
err = begin; s.next; nil; rescue StopIteration => e; e; rescue SmartWire::Error => e; e; end
check(err.is_a?(SmartWire::Error) && err.message.include?('later statement'), "superseded: #{err.inspect}")
s = conn.each_row('ENDLESS'); s.next; s = nil # dropped
check(ok42?(conn), 'dropped: the next query must work')
check(conn.each_row('R1000').first(3).map { |r| r[0] } == %w[1 2 3] && ok42?(conn), 'first(3) must end the stream')
check(conn.each_row('R20').to_a.size == 20, 'to_a reads every row')
check(fake.cancels.empty?, "RowStream: no CancelRequest on early ends, got #{fake.cancels.size}")
puts 'ok #816 RowStream: next, close drains (no cancel), first(3), to_a; busy in the block; a stopped or dropped stream is drained by the next query'

# 7. Slow consumer, fast server, short timeout: every row, no timeout.
k = 0
err = begin; conn.each_row('R20', timeout: 0.5) { |_| k += 1; sleep 0.1 }; nil; rescue StandardError => e; e; end
check(err.nil? && k == 20, "slow consumer: 20 rows and no timeout expected, got #{k} #{err.inspect}")
puts 'ok #816 timeout counts only the server wait: slow consumer reads all 20 rows (2 s > 0.5 s)'

# 8. A server stall: QueryTimeoutError 57014, cancel, usable.
c0 = fake.cancels.size
err = begin; conn.each_row('STALL', timeout: 0.5) { |_| nil }; nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::QueryTimeoutError) && err.sqlstate == '57014', "stall: 57014 expected, got #{err.inspect}")
check(fake.cancels.size == c0 + 1 && ok42?(conn), 'stall: one cancel and the next query works')
puts 'ok #816 server stall: QueryTimeoutError 57014, cancel + drain, next query = 42'

# 9. A caller Timeout.timeout while the block sleeps: drained, usable.
err = begin; Timeout.timeout(0.3) { conn.each_row('ENDLESS') { |_| sleep 1 } }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error) && ok42?(conn), "caller timeout: Timeout::Error and a usable connection, got #{err.inspect}")
puts 'ok #816 caller Timeout.timeout in the block: drained, next query = 42'

# 10. Two row sets: a clear error, the connection stays usable.
err = begin; conn.each_row('TWO') { |_| nil }; nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::Error) && err.message.include?('one row set') && ok42?(conn), "two sets: #{err.inspect}")
puts 'ok #816 two row sets: clear error, connection usable'

# 11. Client#close with an open RowStream: drained first, no error.
s = conn.each_row('ENDLESS')
s.next
c0 = fake.cancels.size
err = begin; conn.close; nil; rescue StandardError => e; e; end
check(err.nil? && fake.cancels.size == c0 && s.closed?, "close with open stream: no cancel expected, #{err.inspect}")
puts 'ok #816 Client#close drains an open RowStream first'

# 12. A network fault mid-stream: a SmartWire::Error, the connection is closed.
conn = connect(fake)
err = begin; conn.each_row('CUT') { |_| nil }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(SmartWire::Error), "cut: a SmartWire::Error expected, got #{err.class}: #{err.inspect}")
err2 = begin; conn.query('SELECT 42'); nil; rescue SmartWire::Error => e; e; end
check(err2&.message == 'connection is closed', "cut: the connection must be marked closed, got #{err2.inspect}")
puts 'ok #816 network fault mid-stream: SmartWire::Error, connection closed'

# 13. (#816 review) Client#close while a RowStream is open: the stream ends
# with an error, never as a normal end of rows.
conn = connect(fake)
s = conn.each_row('ENDLESS')
s.next
conn.close
err = begin; s.next; nil; rescue StopIteration => e; e; rescue SmartWire::Error => e; e; end
check(err.is_a?(SmartWire::ConnectionLostError) && err.message.include?('closed before the end of the stream'),
      "closed stream: an error expected, got #{err.inspect}")
puts 'ok #816 a RowStream after Client#close raises, never StopIteration'

# 14. Client#close from another thread while the block form streams.
conn = connect(fake)
t = Thread.new { sleep 0.3; conn.close }
err = begin; conn.each_row('ENDLESS') { |_| sleep 0.01 }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
t.join
check(err.is_a?(SmartWire::Error), "close in another thread: a SmartWire::Error expected, got #{err.class} #{err.inspect}")
puts "ok #816 close from another thread ends the block form with #{err.class}"

# 14b. (#816 review) Client#close from another thread while a RowStream is
# open: no FiberError, the rest is drained on the socket (no cancel), and
# the stream then raises.
conn = connect(fake)
s = conn.each_row('ENDLESS')
s.next
c0 = fake.cancels.size
err = Thread.new { begin; conn.close; nil; rescue Exception => e; e; end }.value # rubocop:disable Lint/RescueException
check(err.nil? && fake.cancels.size == c0, "close from another thread: no error and no cancel, got #{err.inspect}")
check(conn.instance_variable_get(:@s).nil?, 'close from another thread: the socket must be closed')
err = begin; s.next; nil; rescue StopIteration => e; e; rescue SmartWire::Error => e; e; end
check(err.is_a?(SmartWire::ConnectionLostError), "close from another thread: the stream must raise, got #{err.inspect}")
s2 = connect(fake).each_row('ENDLESS')
s2.next
err = Thread.new { begin; s2.close; nil; rescue Exception => e; e; end }.value # rubocop:disable Lint/RescueException
check(err.nil? && s2.closed?, "RowStream#close from another thread: no FiberError, got #{err.inspect}")
puts 'ok #816 close of an open RowStream from another thread: drained, no FiberError, no cancel'

# 15. (#816 review) A silent server: closing the stream ends near the grace
# time (drain_seconds = 4), because the deadline wakes the socket wait.
silent = FakeNps.new do |sql, c, _f|
  if sql == 'BEGIN'
    c.write(done('BEGIN') + ready)
  else
    c.write(row_desc + (1..3).map { |i| data_row(i) }.join)
    sleep 30 # never answers, not even the cancel
  end
end
[false, true].each do |tx|
  conn = connect(silent, drain_seconds: 4)
  conn.query('BEGIN') if tx
  s = conn.each_row('SILENT')
  s.next
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  # (#816 review) A lost rest is never a silent success: close raises.
  cerr = begin; s.close; nil; rescue SmartWire::Error => e; e; end
  secs = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  check(cerr.is_a?(SmartWire::ConnectionLostError), "silent (tx=#{tx}): close must raise ConnectionLostError, got #{cerr.inspect}")
  check(secs.between?(3.5, 6.0), "silent (tx=#{tx}): close must end near 4 s, took #{secs.round(2)} s")
  err = begin; conn.query('SELECT 42'); nil; rescue SmartWire::Error => e; e; end
  check(err&.message == 'connection is closed', "silent (tx=#{tx}): the connection must be closed, got #{err.inspect}")
  puts "ok #816 silent server (tx=#{tx}): close ended after #{secs.round(2)} s, connection closed"
end
# The block form on a silent server: break raises ConnectionLostError too.
conn = connect(silent, drain_seconds: 4)
berr = begin; conn.each_row('SILENT') { |_| break }; nil; rescue SmartWire::Error => e; e; end
check(berr.is_a?(SmartWire::ConnectionLostError) && berr.message.include?('may still run the statement') &&
      berr.message.include?('rolls back an open transaction'), "silent block break: ConnectionLostError expected, got #{berr.inspect}")
puts 'ok #816 silent server: break raises ConnectionLostError, never a silent success'
silent.close

# 16. (#816 owner) drain_seconds is a connection option, default 60, and
# restarts at each message: a slow server (gaps 1.5 s < limit 2 s, total
# 6 s > limit) drains with no error.
check(SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p').drain_seconds == 60,
      'drain_seconds default must be 60')
slow = FakeNps.new do |sql, c, _f|
  next c.write(row_desc + data_row(42) + done + ready) if sql == 'SELECT 42'

  c.write(row_desc + (1..3).map { |i| data_row(i) }.join)
  4.times { |k| sleep 1.5; c.write(data_row(100 + k)) }
  c.write(done + ready)
end
conn = connect(slow, drain_seconds: 2)
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
serr = begin; conn.each_row('SLOW') { |_| break }; nil; rescue StandardError => e; e; end
secs = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
check(serr.nil? && secs > 5 && ok42?(conn), "slow server: no error and a usable connection, got #{serr.inspect} after #{secs.round(1)} s")
puts "ok #816 slow server (gaps 1.5 s, limit 2 s): drained with no error after #{secs.round(1)} s"
err = begin; SmartWire::Client.connect(host: '127.0.0.1', port: slow.port, database: 'D', user: 'u', password: 'p', drain_seconds: 0); rescue SmartWire::Error => e; e; end
check(err.is_a?(SmartWire::Error) && err.message.include?('drain_seconds'), "drain_seconds 0 must be refused, got #{err.inspect}")
slow.close

# ---- #1026: the cancel and drain after a timeout or an interrupt ---------------------------------
SmartWire::Client.drain_seconds = 1
cx = FakeNps.new do |sql, c, f|
  case sql
  when 'LONG' then sleep 2.5; c.write(row_desc + data_row(1) + done + ready) # ignores every cancel
  when 'NEVER' # answers only after a cancel
    f.wait_cancel(8) ? c.write(CANCELLED) : c.write(row_desc + data_row(0) + done + ready)
  else c.write(row_desc + data_row(42) + done + ready)
  end
end
mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
failing_cancel = lambda do |conn, fail_first|
  n = 0
  conn.define_singleton_method(:send_cancel_request) do
    n += 1
    next super() if n > fail_first

    warn 'stub: the cancel send failed'
    false
  end
end

# M6. A cancel that cannot be sent (9.9.3, 9.10.3): no deadline starts, the
# statement runs on, and the driver never reports "cancelled". Before, the
# driver drained for drain_seconds, closed the socket mid-query and raised
# 57014 for a statement that the server still ran.
c6 = connect(cx)
failing_cancel.(c6, 99)
c6.query_timeout = 0.2
t0 = mono.()
r = begin; c6.query('LONG'); rescue StandardError => e; e; end
check(r.is_a?(SmartWire::Result) && r.rows == [['1']], "M6 timeout, failed cancel: the statement ran on and gave its rows: #{r.inspect}")
check(mono.() - t0 > 2.3 && !c6.closed? && !cx.main_eof, "M6: the socket stayed open until the answer: #{(mono.() - t0).round(2)} s")
c6.query_timeout = 0
# The interrupt path: the exception stays, but only after the answer is read.
t0 = mono.()
err = begin; Timeout.timeout(0.2) { c6.query('LONG') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error) && mono.() - t0 > 2.3 && !c6.closed? && ok42?(c6),
      "M6 interrupt, failed cancel: read to the end, then Timeout::Error: #{err.inspect} #{(mono.() - t0).round(2)} s")
# A first send that fails, a later one that goes out: the deadline starts at
# the real send, and the drain ends with the server's answer.
c6b = connect(cx)
failing_cancel.(c6b, 1)
c0 = cx.cancels.size
err = begin; Timeout.timeout(0.2) { c6b.query('NEVER') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error) && cx.cancels.size == c0 + 1 && !c6b.closed? && ok42?(c6b),
      "M6 retry: the second send went out and the drain ended: #{err.inspect}, cancels #{cx.cancels.size - c0}")
[c6, c6b].each(&:close)

# S2 (#1025 class). A cancel that reaches NPS after the 'Z' of the
# statement hits the session while it is idle. Live NPS 7.2 and 11.2
# (2026-12-11): in a transaction the server then aborts the transaction
# and sends 'E' "Query was cancelled." and 'Z' (within 10 ms); outside a
# transaction it sends nothing. This fake does the same.
late_tx = false
lx = FakeNps.new do |sql, c, f|
  case sql
  when 'BEGIN' then late_tx = true; c.write(done('BEGIN') + ready)
  when 'ROLLBACK' then late_tx = false; c.write(done('ROLLBACK') + ready)
  when 'QUICK' then sleep 0.1; c.write(row_desc + data_row(7) + done + ready)
  when 'ENDS' # completes after the timeout; a cancel that comes after the 'Z' aborts the transaction
    sleep 0.4
    c.write(row_desc + data_row(8) + done + ready)
    c.write(CANCELLED) if late_tx && f.wait_cancel(1)
  when 'DEAF' # ignores the first cancel; ends at 1.1 s
    f.wait_cancel(3)
    sleep 0.2
    c.write(row_desc + data_row(9) + done + ready)
  when 'ESPLIT' then c.write(msg('E', "ERROR:  bad\n\0")); c.flush; sleep 1.0; c.write(ready)
  else c.write(row_desc + data_row(42) + done + ready)
  end
end
# 1. The time runs out while the answer lands: the wait says "not ready",
# but the 'Z' is on the socket. No cancel, and the statement's result.
orig_wait = SmartWire.method(:wait_ready)
stub_wait = lambda do |pred|
  SmartWire.define_singleton_method(:wait_ready) do |io, dir, t|
    next orig_wait.call(io, dir, t) unless pred.call(t)

    sleep(t ? [t, 0.4].max : 0.4) # the timer fires late: the data landed meanwhile
    nil
  end
end
c2a = connect(lx)
c2a.query_timeout = 0.05
once = true
stub_wait.(->(_t) { once && !(once = false) })
c0 = lx.cancels.size
r = begin; c2a.query('QUICK'); rescue StandardError => e; e; ensure SmartWire.define_singleton_method(:wait_ready, orig_wait); end
check(r.is_a?(SmartWire::Result) && r.rows == [['7']], "S2: the answer was in: its result, not 57014: #{r.inspect}")
check(lx.cancels.size == c0, "S2: no cancel after the 'Z' arrived: #{lx.cancels.size - c0}")
c2a.close
# 2. The cancel went out while the statement ran, and the statement still
# completed. In a transaction the late 'E' and 'Z' follow: the driver reads
# them and marks the transaction failed. Before, they stayed on the socket
# and the NEXT statement read them as its own answer.
c2b = connect(lx)
c2b.query_timeout = 0.2
c2b.begin_transaction
err = begin; c2b.query('ENDS'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::QueryTimeoutError) && err.message.include?('aborted'),
      "S2: the late cancel aborted the transaction: 57014 with a note: #{err.inspect}")
check(c2b.in_transaction? && c2b.transaction_failed?, 'S2: the late cancel aborted the transaction: the driver says so')
c2b.query_timeout = 0
err = begin; c2b.query('SELECT 42'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::TransactionAbortedError), "S2: the next statement is refused (25P02), not fed the late 'E': #{err.inspect}")
c2b.rollback
check(!c2b.closed? && ok42?(c2b), "S2: after ROLLBACK the connection is in step")
c2b.close
# 3. (#1026 note) The second cancel at half the deadline: when the 'Z' is
# in already, it is not sent.
SmartWire::Client.drain_seconds = 2 # the second cancel is due 1 s after the first
c2c = connect(lx)
stub_wait.(->(t) { t && t > 0.7 && t <= 1.0 }) # the wait that ends at the time of the second cancel
c0 = lx.cancels.size
err = begin; Timeout.timeout(0.1) { c2c.query('DEAF') }; nil; rescue Exception => e; e; ensure SmartWire.define_singleton_method(:wait_ready, orig_wait); end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error) && !c2c.closed? && ok42?(c2c), "S2 resend: drained: #{err.inspect}")
check(lx.cancels.size == c0 + 1, "S2 resend: no second cancel after the 'Z' arrived: #{lx.cancels.size - c0}")
c2c.close
SmartWire::Client.drain_seconds = 1
# 5. Client#cancel from another thread, just as the statement ends inside a
# transaction: the cancel reaches the server after the 'Z'. The driver
# reads the late 'E' and 'Z' before the call returns.
c2e = connect(lx)
c2e.begin_transaction
Thread.new { sleep 0.25; c2e.cancel } # 'ENDS' answers at 0.4 s; the server applies the cancel after it
r = begin; c2e.query('ENDS'); rescue StandardError => e; e; end
# (docs/session-settings.md 9.10.1) The statement completed, but the cancel
# crossed it and the server aborted the transaction: 57014, connection open.
check(r.is_a?(SmartWire::Error) && r.sqlstate == '57014' && r.message.include?('aborted'),
      "S2 cancel(): the late cancel raises 57014 (9.10.1): #{r.inspect}")
check(c2e.transaction_failed?, 'S2 cancel(): the late cancel aborted the transaction, and the driver says so')
err = begin; c2e.query('SELECT 42'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::TransactionAbortedError), "S2 cancel(): the next statement is not fed the late 'E': #{err.inspect}")
c2e.rollback
check(!c2e.closed? && ok42?(c2e), 'S2 cancel(): in step after ROLLBACK')
c2e.close
# 4. An interrupt after the server's 'E' (the read of its 'Z'): the
# statement has ended, so no cancel.
c2d = connect(lx)
c0 = lx.cancels.size
err = begin; Timeout.timeout(0.3) { c2d.query('ESPLIT') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(lx.cancels.size == c0, "S2: no cancel after the server's 'E': #{lx.cancels.size - c0}")
check(!c2d.closed? && ok42?(c2d), "S2: in step after the 'E': #{err.inspect}")
c2d.close
lx.close

# S1. The statement completes during the drain after the timeout cancel
# (the server ignored the cancel, for example in the commit phase): 'C'
# and 'Z', no 'E'. It was NOT cancelled. Before, the driver said 57014
# "cancelled", and a caller that retried stored the row twice. Now a
# distinct error says that it completed and where its work is.
SmartWire::Client.drain_seconds = 3
s1tx = false
s1 = FakeNps.new do |sql, c, f|
  case sql
  when 'BEGIN' then s1tx = true; c.write(done('BEGIN') + ready)
  when 'ROLLBACK', 'COMMIT' then s1tx = false; c.write(done(sql) + ready)
  when /\A(BEGIN; )?INSERT/
    f.wait_cancel(2) # the cancel arrives in the commit phase; the server ignores it
    s1tx = true if sql.start_with?('BEGIN')
    c.write((sql.start_with?('BEGIN') ? done('BEGIN') : '') + done('INSERT 0 1') + ready)
  else c.write(row_desc + data_row(42) + done + ready)
  end
end
cs1 = connect(s1)
cs1.query_timeout = 0.2
err = begin; cs1.do('INSERT INTO t VALUES (1)'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::CompletedAfterTimeoutError) && !err.is_a?(SmartWire::QueryTimeoutError),
      "S1 autocommit: a distinct error, never 57014: #{err.inspect}")
check(err&.message.to_s.include?('INSERT 0 1') && err.message.include?('committed') && err.sqlstate != '57014',
      "S1 autocommit: the error names the tag and the commit: #{err&.message}")
check(!cs1.closed? && !cs1.in_transaction? && ok42?(cs1), 'S1 autocommit: in step')
cs1.begin_transaction
n = s1.seen.size
err = begin; cs1.do('INSERT INTO t VALUES (2)'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::CompletedAfterTimeoutError) && err.message.include?('open transaction'),
      "S1 in a transaction: the work is in the open transaction: #{err.inspect}")
check(cs1.in_transaction? && !cs1.transaction_failed? && !s1.seen[n..].include?('ROLLBACK'),
      "S1 in a transaction: the transaction stays open and usable: #{s1.seen[n..].inspect}")
cs1.commit
# A text that opens the transaction itself: the driver must not roll back a
# statement that completed (the old rule rolled back after a cancelled BEGIN).
n = s1.seen.size
err = begin; cs1.query('BEGIN; INSERT INTO t VALUES (3)'); nil; rescue StandardError => e; e; end
check(err.is_a?(SmartWire::CompletedAfterTimeoutError) && cs1.in_transaction? && !s1.seen[n..].include?('ROLLBACK'),
      "S1 BEGIN in the text: no ROLLBACK of the completed work: #{err.inspect} #{s1.seen[n..].inspect}")
cs1.rollback
cs1.close
s1.close

SmartWire::Client.drain_seconds = 4
cx.close
fake.close
finish!
