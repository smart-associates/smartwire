#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for #983: docs/session-settings.md 9.10.1, no cancel after the
# complete answer. A cancel that reaches NPS after the 'Z' of a statement,
# inside a transaction, aborts the transaction.
# A  cancel() while the reader takes bytes that have arrived: held; the 'Z'
#    voids it, and no cancel goes out.
# B  A held cancel goes out when a 5 ms probe finds no byte.
# C  A held cancel goes out after 8 MiB of reading with no 'Z'.
# D  A held cancel goes out at the wall-clock bound when the caller has
#    stopped reading (cancel_hold_seconds; 30 s by default).
# E  A late 'E' that arrives after the 0.5 s late read is read before the
#    next statement (25P02), never as its answer; COMMIT then gives 40000.
# F  A held cancel goes out before a close of the socket mid-answer.
# G  cancel() goes at once while a drain waits on the server.
# H, N  The held cancel of a query timeout: after 8 MiB or 1 s of reading, or
#    at the wall-clock bound; the statement ends with the timeout error.
# K, L  A hold ends with its statement; the read time counts from the hold.
# M  The drain of a large answer is fast and drops what it read.
# O  Client#close from the on_notice handler is refused.
# P  A cancel() between the probe of the reader and its wait is not lost.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 3
mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
log = Queue.new
fake = FakeNps.new do |sql, c, f|
  case sql
  when 'BEGIN', 'ROLLBACK', 'COMMIT' then c.write(msg('C', "#{sql}\0") + ready)
  when 'ROWS_SOON' # A: the whole answer arrives with the notice
    c.write(msg('N', "NOTICE:  go\n\0") + row_desc + data_row(1) + data_row(2) + done + ready)
  when 'SILENT' # B and F: nothing after the notice until a cancel
    f.forget_cancels
    c.write(msg('N', "NOTICE:  go\n\0"))
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    got = f.wait_cancel(2)
    log << [:silent, got ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 : nil]
    c.write(server_error('ERROR:  Query was cancelled.')) if got
  when 'GARBAGE' # F: a message that is no protocol message, after the notice
    f.forget_cancels
    c.write(msg('N', "NOTICE:  go\n\0") + "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a".b)
    log << [:garbage, f.wait_cancel(2)]
  when 'BIG' # C: 24 MiB of rows with no gap, then the 'Z'
    c.write(msg('N', "NOTICE:  go\n\0") + row_desc)
    row = data_row('x' * 1000)
    chunk = row * 512
    base = f.cancels.size
    # 24 MiB: more than the socket buffers hold, so the client has read far
    # more than 8 MiB when the last write returns.
    48.times { c.write(chunk) }
    log << [:big, f.cancels.size - base]
    c.write(done + ready)
  when 'STREAM_STALL' # D: one row, then nothing until a cancel
    f.forget_cancels
    c.write(row_desc + data_row(1))
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    got = f.wait_cancel(3)
    log << [:stall, got ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 : nil]
    c.write(server_error('ERROR:  Query was cancelled.'))
  when 'FLOOD' # H: rows with no gap until a cancel comes, then the error
    sleep 0.05 # the client waits for the first byte
    c.write(row_desc)
    row = data_row('x' * 1000) * 256
    n = 0
    (c.write(row); n += 1) while f.cancels.size == f.instance_variable_get(:@flood_base) && n < 200_000
    log << [:flood, n]
    c.write(server_error('ERROR:  Query was cancelled.'))
  when 'TWO_ROWS_SLOW' # G: a row, then the rest only after a cancel
    f.forget_cancels
    c.write(row_desc + data_row(1) + data_row(2))
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    got = f.wait_cancel(2.5)
    log << [:slow, got ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 : nil]
    c.write(got ? server_error('ERROR:  Query was cancelled.') : done + ready)
  when 'ROW_THEN_STALL' # N: one row, then the error after a cancel
    f.forget_cancels
    sleep 0.05 # the client waits for the first byte
    c.write(row_desc + data_row(1))
    got = f.wait_cancel(3)
    log << [:row_stall, got]
    c.write(server_error('ERROR:  Query was cancelled.'))
  when 'STALL_PLAIN' # P: nothing until a cancel
    f.forget_cancels
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    got = f.wait_cancel(2)
    log << [:plain, got ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 : nil]
    c.write(got ? server_error('ERROR:  Query was cancelled.') : row_desc + data_row(1) + done + ready)
  when 'FAILS' # K: an error after the notice
    c.write(msg('N', "NOTICE:  go\n\0") + server_error('ERROR:  no such thing'))
  when 'CROSS' # E: the answer completes after the cancel; the late 'E' comes 1.2 s later
    f.wait_cancel(3)
    c.write(row_desc + data_row(8) + done + ready)
    sleep 1.2
    c.write(server_error('ERROR:  Query was cancelled.'))
  else
    c.write(row_desc + data_row(42) + done + ready)
  end
end
ok42 = ->(c) { (c.query('SELECT 42').rows rescue $!) == [['42']] }

# A ----------------------------------------------------------------------------
c = connect(fake)
c.begin_transaction
c.on_notice { |_t| c.cancel } # the reader runs: it takes bytes, it does not wait
n0 = fake.cancels.size
r = (c.query('ROWS_SOON') rescue $!)
sleep 0.2
check(r.is_a?(SmartWire::Result) && r.rows == [['1'], ['2']], "A the statement completes (#{r.inspect[0, 100]})")
check(fake.cancels.size == n0, "A the held cancel is void at the 'Z': no cancel went out (#{fake.cancels.size - n0})")
check(c.in_transaction? && !c.transaction_failed?, 'A the transaction is not aborted')
c.on_notice(nil)
check(ok42.call(c), 'A the connection is in step')
c.rollback
c.close

# B ----------------------------------------------------------------------------
c = connect(fake)
c.on_notice { |_t| c.cancel }
r = (c.query('SILENT') rescue $!)
_, dt = log.pop
check(dt && dt < 0.5, "B the probe finds no byte and the held cancel goes out at once (#{dt.inspect} s)")
check(r.is_a?(SmartWire::Error) && r.message.include?('cancelled'), "B the statement is cancelled (#{r.inspect[0, 100]})")
c.on_notice(nil)
check(ok42.call(c), 'B the connection is in step')
c.close

# C ----------------------------------------------------------------------------
c = connect(fake)
c.on_notice { |_t| c.cancel }
r = (c.query('BIG') rescue $!)
_, ncancel = log.pop
check(ncancel == 1, "C after 8 MiB with no 'Z' the held cancel goes out (#{ncancel} cancels)")
check(r.is_a?(SmartWire::Result), "C the answer is read to its end (#{r.class})")
c.on_notice(nil)
check(ok42.call(c), 'C the connection is in step')
c.close

# D ----------------------------------------------------------------------------
SmartWire::Client.cancel_hold_seconds = 0.6
c = connect(fake)
rs = c.each_row('STREAM_STALL')
rs.next # the reader stops: the stream waits for the caller
t0 = mono.call
check(c.cancel == true, 'D cancel() holds the cancel and returns true')
_, waited = log.pop
held_for = mono.call - t0
check(waited && held_for >= 0.5 && held_for < 1.5,
      "D the cancel goes out at the wall-clock bound, not at once (#{held_for.round(2)} s)")
r = (rs.close rescue $!)
check(!c.closed? && ok42.call(c), "D the stream drains and the connection is in step (#{r.inspect[0, 80]})")
c.close
SmartWire::Client.cancel_hold_seconds = 30.0

# E ----------------------------------------------------------------------------
c = connect(fake)
c.begin_transaction
Thread.new { sleep 0.1; c.cancel } # the reader waits: the cancel goes at once and crosses the answer
r = (c.query('CROSS') rescue $!)
check(r.is_a?(SmartWire::Result) && r.rows == [['8']], "E the statement completes (#{r.inspect[0, 100]})")
sleep 1.5 # the late 'E' arrives after the 0.5 s late read
r = (c.query('SELECT 42') rescue $!)
check(r.is_a?(SmartWire::TransactionAbortedError), "E the next statement reads the late 'E' first: 25P02 (#{r.inspect[0, 120]})")
r = (c.commit rescue $!)
check(r.is_a?(SmartWire::TransactionRolledBackError), "E COMMIT after the late abort gives 40000 (#{r.inspect[0, 100]})")
check(!c.closed? && ok42.call(c), 'E the connection stays open and in step')
c.close

# M: the drain of a large answer is fast. Before, the buffer kept the whole
# drained answer and each append copied it: 20 MiB did not end in 90 s, so
# the drain deadline closed the socket under the running statement.
c = connect(fake)
c.instance_variable_get(:@s).write("P\xFF\xFF\xFF\xFF".b + "BIG\0")
c.instance_variable_set(:@busy, true)
t0 = mono.call
ok = c.send(:drain_until, nil)
log.pop
check(ok && mono.call - t0 < 10, "M the drain of 9 MiB ends in seconds (#{(mono.call - t0).round(1)} s)")
check(c.instance_variable_get(:@rbuf).bytesize < (1 << 20), 'M the drain drops the bytes that it read')
check(ok42.call(c), 'M the connection is in step')
c.close

# G: cancel() while the drain of an early stream end waits on the server: the
# cancel goes at once (the reader is blocked), not at the 30 s bound.
c = connect(fake)
rs = c.each_row('TWO_ROWS_SLOW')
rs.next
closer = Thread.new { rs.close rescue $! }
sleep 0.3 # the drain waits on the server now
t0 = mono.call
c.cancel
_, dt = log.pop
check(dt && mono.call - t0 < 1.0, "G cancel() during a drain that waits goes at once (#{(mono.call - t0).round(2)} s)")
closer.join(5)
check(!c.closed? && ok42.call(c), 'G the connection is in step')
c.close

# H: the timeout moment comes while bytes arrive, and the server sends with no
# gap: after 8 MiB (or 1 s) the held cancel goes, and the statement ends with
# the timeout error, never with the server text alone.
fake.instance_variable_set(:@flood_base, fake.cancels.size)
c = connect(fake)
c.query_timeout = 0.2
# The timeout moment must come while bytes arrive: make the wait for the
# first byte use the whole budget, and still end with a byte.
$late_wait = true
module SmartWire
  class << self
    alias wait_ready_real wait_ready
    def wait_ready(io, dir, timeout)
      r = wait_ready_real(io, dir, timeout)
      if $late_wait && r && timeout.is_a?(Float) && timeout > 0.1
        $late_wait = false
        sleep 0.25
      end
      r
    end
  end
end
r = (c.query('FLOOD') rescue $!)
_, nflood = log.pop
check(!$late_wait, 'H the timeout moment came while bytes arrived')
check(nflood >= 4, "H the cancel was held while the answer arrived (#{nflood} chunks of 256 KiB before it)")
check(r.is_a?(SmartWire::QueryTimeoutError), "H the statement ends with the timeout error (#{r.inspect[0, 120]})")
check(fake.cancels.size - fake.instance_variable_get(:@flood_base) == 1, "H one cancel went out (#{fake.cancels.size - fake.instance_variable_get(:@flood_base)}, #{nflood} chunks)")
c.query_timeout = 0
check(!c.closed? && ok42.call(c), 'H the connection is in step')
c.close

# N: the timeout moment came while bytes arrived (the cancel is held), and
# the caller stopped reading: the wall-clock bound sends the cancel. The
# stream then ends with the timeout error. The server's "Query was
# cancelled." is the answer to that cancel, never the error of the statement.
SmartWire::Client.cancel_hold_seconds = 0.4
c = connect(fake)
$late_wait = true
rs = c.each_row('ROW_THEN_STALL', timeout: 0.2)
first = (rs.next rescue $!)
check(first == ['1'] && !$late_wait, "N the first row arrives at the timeout moment (#{first.inspect[0, 80]})")
_, got = log.pop
check(got, 'N the wall-clock bound sends the held cancel of the timeout')
sleep 0.2 # the answer to the cancel is in the socket now
r = (rs.next rescue $!)
check(r.is_a?(SmartWire::QueryTimeoutError), "N the stream ends with the timeout error (#{r.inspect[0, 120]})")
check(!c.closed? && ok42.call(c), 'N the connection is in step')
c.close
SmartWire::Client.cancel_hold_seconds = 30.0

# K: a statement that ended (here with an error) takes its held cancel with
# it: the timer never sends it into the next statement.
SmartWire::Client.cancel_hold_seconds = 0.3
c = connect(fake)
c.on_notice { |_t| c.cancel }
n0 = fake.cancels.size
(c.query('FAILS') rescue nil)
c.on_notice(nil)
check(c.instance_variable_get(:@hold_run).nil?, 'K the hold ends with the statement')
sleep 0.6
check(fake.cancels.size == n0 && ok42.call(c), "K no cancel went out after the end (#{fake.cancels.size - n0})")
c.close
SmartWire::Client.cancel_hold_seconds = 30.0

# L: the 1 s of reading counts from the hold moment, never the wait on the
# server before it (a timeout hold starts inside a read that waited long).
c = SmartWire::Client.allocate
c.instance_variable_set(:@read_t0, mono.call - 5)
c.instance_variable_set(:@hold_at, mono.call)
check(c.send(:hold_read_now) < 0.5, "L the wait before the hold does not count (#{c.send(:hold_read_now)})")

# P: cancel() comes between the probe of the reader and its wait on the
# server. The reader must see the new hold before it blocks, or the cancel
# goes out only at the wall-clock bound.
c = connect(fake)
armed = true
c.define_singleton_method(:probe_before_wait) do |dir|
  if armed
    armed = false
    @cancel_mutex.synchronize { start_hold(@running, public: true) } # as cancel() does when the reader runs
    return false
  end
  super(dir)
end
r = (c.query('STALL_PLAIN') rescue $!)
_, dt = log.pop
check(dt && dt < 1.0, "P a cancel between the probe and the wait goes out at once (#{dt.inspect} s)")
check(r.is_a?(SmartWire::Error) && r.message.include?('cancelled'), "P the statement is cancelled (#{r.inspect[0, 80]})")
c.close

# F: a held cancel goes out before the driver closes the socket in the
# middle of an answer (here: a protocol error closes at once).
c = connect(fake)
c.on_notice { |_t| c.cancel } # held: the reader runs
r = (c.query('GARBAGE') rescue $!)
_, got = log.pop
check(got, "F the held cancel went out before the close of the socket (#{r.inspect[0, 80]})")
check(c.closed?, 'F the connection is closed')

# O: Client#close from the on_notice handler is refused: the statement that
# called the handler still runs, and a close under it restarts NPS 7.2.
c = connect(fake)
seen = nil
c.on_notice { |_t| seen = (c.close rescue $!) }
r = (c.query('ROWS_SOON') rescue $!)
check(seen.is_a?(SmartWire::Error) && seen.message.include?('nothing was closed'), "O close in the handler is refused (#{seen.inspect[0, 80]})")
check(r.is_a?(SmartWire::Result) && r.rows == [['1'], ['2']] && !c.closed?, "O the statement completes (#{r.inspect[0, 80]})")
c.on_notice(nil)
c.close
check(c.closed?, 'O close after the statement closes')

fake.close
finish!
