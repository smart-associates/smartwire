#!/usr/bin/env ruby
# Test for #237 (the #153 defect class): the driver must never report success
# for work that the server did not do.
#
# NPS sends ReadyForQuery with an EMPTY body (no transaction-status byte).
# After an error inside a transaction it answers every later statement with a
# NOTICE and the tag "*ABORT STATE*" and no error, and it answers COMMIT with
# the tag "COMMIT" while it rolls back (both measured live on NPS 7.2 and
# 11.2). Only the client can know that the transaction failed, so the driver
# tracks it from the tags and the errors.
#
# Offline: a loopback fake appliance does the login and answers each query by
# script, with the frames that the live appliances send.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
# A hung driver must fail the test, not hang CI.
Thread.new { sleep 120; warn 'FAILED: watchdog: the test did not end in 120 s'; exit!(1) }
SmartWire::Client.drain_seconds = 3

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

def rows(col, *vals)
  msg('T', [1].pack('s>') + "#{col}\0" + [23, 4, -1].pack('l> s> l>') + "\0") +
    vals.map { |v| msg('D', "\x80".b + [4 + v.bytesize].pack('l>') + v) }.join +
    msg('C', "SELECT\0")
end

Z = msg('Z')
ABORTED = msg('N', "NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n\0") +
          msg('C', "*ABORT STATE*\0") + Z
COMMIT_IGNORED = msg('N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n\0") +
                 msg('C', "COMMIT\0") + Z
CANCELLED = msg('E', "ERROR:  Query was cancelled.\n\0") + Z

# One fake appliance per scenario. The script maps a SQL text to the answer
# bytes, or to a lambda(sock, fake) for a special answer.
class FakeNps
  attr_reader :port, :seen

  def initialize(script)
    @script = script
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @seen = []
    @cancel_q = Queue.new
    @thread = Thread.new { serve }
  end

  def wait_cancel(secs = 5)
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
        Thread.new { c.read(8); @cancel_q << true; c.close }
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def main_conn(c, head)
    buf = head
    loop do # handshake frames: int32 length (with itself) + int16 opcode ...
      n = buf.unpack1('N')
      payload = buf[4..] + c.read(n - buf.bytesize)
      buf = ''.b
      break if payload.unpack1('n') == 1000 # CLIENT_DONE: no answer

      c.write('N')
      buf = c.read(4)
    end
    c.write('R' + [0].pack('N') + msg('K', [7, 9].pack('l>l>')) + Z)
    loop do
      break if c.read(1).nil?

      c.read(4)
      sql = +''.b
      while (ch = c.read(1)) != "\0"
        return if ch.nil?

        sql << ch
      end
      if sql.start_with?('set ')
        c.write(msg('C', "SET VARIABLE\0") + Z)
        next
      end
      @seen << sql
      # Blank SQL: the appliance answers EmptyQueryResponse, then 'Z'.
      a = @script.fetch(sql) { sql.strip.empty? ? msg('I', "\0") + Z : msg('C', "#{sql.split.first.upcase}\0") + Z }
      a.respond_to?(:call) ? a.call(c, self) : c.write(a)
    end
  rescue IOError, SystemCallError
    nil
  end
end

def connect(fake) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end

def sqlstate(e) = e.respond_to?(:sqlstate) ? e.sqlstate : nil

BASE = {
  'select * from SW237_NOSUCH' => msg('E', "ERROR:  relation does not exist SW237_NOSUCH\n\0") + Z,
  'select 42' => rows('A', '42') + Z,
  'begin' => msg('C', "BEGIN\0") + Z,
  'rollback' => msg('C', "ROLLBACK\0") + Z,
  'ROLLBACK' => msg('C', "ROLLBACK\0") + Z
}.freeze

# 1. Statements after an error in a transaction are refused (25P02), and the
# server never sees them. COMMIT is refused (40000): the driver sends ROLLBACK
# in its place, so nothing reads as committed.
fake = FakeNps.new(BASE.merge('insert into T values (1)' => ABORTED,
                              'select 99 as a' => ABORTED, 'commit' => COMMIT_IGNORED))
c = connect(fake)
c.query('begin')
k, e = outcome { c.query('select * from SW237_NOSUCH') }
check(k == :err, "tx: the failing select must raise, got #{e.inspect}")
k, e = outcome { c.query('insert into T values (1)') }
check(k == :err && sqlstate(e) == '25P02', "tx: INSERT after the error must raise 25P02, got #{k} #{e.inspect}")
check(e.is_a?(SmartWire::Error), "tx: the error must be a SmartWire::Error, got #{e.class}")
k, e = outcome { c.query('select 99 as a') }
check(k == :err && sqlstate(e) == '25P02', "tx: SELECT after the error must raise 25P02, got #{k} #{e.inspect}")
check(!fake.seen.include?('insert into T values (1)') && !fake.seen.include?('select 99 as a'),
      "tx: refused statements must not reach the server, seen #{fake.seen}")
k, e = outcome { c.query('commit') }
check(k == :err && sqlstate(e) == '40000' && e.message.include?('rolled back, not committed'),
      "tx: COMMIT of a failed transaction must raise 40000, got #{k} #{e.inspect}")
check(fake.seen.last == 'ROLLBACK' && !fake.seen.include?('commit'),
      "tx: the driver must send ROLLBACK in place of COMMIT, seen #{fake.seen}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "tx: after the refused COMMIT the session is idle again, got #{r.inspect}")
# ROLLBACK is the way out of a failed transaction and is never refused.
c.query('begin')
outcome { c.query('select * from SW237_NOSUCH') }
k, e = outcome { c.query('  rollback') }
check(k == :ok, "tx: ROLLBACK in a failed transaction must pass, got #{e.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "tx: after ROLLBACK the session is idle again, got #{r.inspect}")
# An error outside a transaction fails nothing later.
outcome { c.query('select * from SW237_NOSUCH') }
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "tx: an error in autocommit must not fail the next statement, got #{r.inspect}")
c.close
fake.close
puts 'ok #237 failed transaction: later statements raise 25P02, COMMIT raises 40000 and rolls back'

# 2. The tag "*ABORT STATE*" is never success, also when the driver did not
# see the error that aborted the transaction.
fake = FakeNps.new(BASE.merge('insert into T values (1)' => ABORTED))
c = connect(fake)
k, e = outcome { c.query('insert into T values (1)') }
check(k == :err && sqlstate(e) == '25P02', "abort tag: must raise 25P02, got #{k} #{e.inspect}")
k, e = outcome { c.query('select 42') }
check(k == :err && sqlstate(e) == '25P02', "abort tag: the transaction is failed now, got #{k} #{e.inspect}")
c.close
fake.close
puts 'ok #237 "*ABORT STATE*" tag raises 25P02'

# 3. COMMIT that the server answers with an error: the driver ends the
# transaction with ROLLBACK and raises 40000.
fake = FakeNps.new(BASE.merge('commit' => msg('E', "ERROR:  commit failed\n\0") + Z))
c = connect(fake)
c.query('begin')
k, e = outcome { c.query('commit') }
check(k == :err && sqlstate(e) == '40000' && e.message.include?('commit failed'),
      "commit error: must raise 40000 with the server text, got #{k} #{e.inspect}")
check(fake.seen.last == 'ROLLBACK', "commit error: the driver must send ROLLBACK, seen #{fake.seen}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "commit error: the session is idle again, got #{r.inspect}")
c.close
fake.close
puts 'ok #237 COMMIT answered with an error raises 40000 and rolls back'

# 4. Empty or blank SQL is refused before the send; the connection stays in step.
fake = FakeNps.new(BASE)
c = connect(fake)
['', " \n\t "].each do |sql|
  k, e = outcome { c.query(sql) }
  check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('empty SQL'),
        "empty: #{sql.inspect} must raise an empty-SQL error, got #{k} #{e.inspect}")
end
check(fake.seen.empty?, "empty: nothing may be sent for blank SQL, seen #{fake.seen}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "empty: the next query must return its own result, got #{k} #{r.inspect}")
c.close
fake.close
puts 'ok #237 empty SQL refused, nothing sent, next query = 42'

# 5. EmptyQueryResponse 'I' (live framing: marker, length 1, one NUL, then
# 'Z') is read whole, so the next statement gets its own answer.
fake = FakeNps.new(BASE.merge('/* only */' => msg('I', "\0") + Z))
c = connect(fake)
k, r = outcome { c.query('/* only */') }
check(k == :ok && r.nil?, "I: a statement with no result gives nil, got #{k} #{r.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "I: the next query must return its own result, got #{k} #{r.inspect}")
c.close
fake.close
puts "ok #237 EmptyQueryResponse 'I' read to 'Z'"

# 6. Multi-statement SQL: query_multi returns every result in order; query
# raises with all results when two statements return rows (#487); an error in the middle raises and
# keeps the results before it.
two = rows('A', '1') + rows('B', '2') + Z
fake = FakeNps.new(BASE.merge(
                     'select 1 as a; select 2 as b' => two,
                     'select 1 as a; select 1/0; select 3' =>
                       rows('A', '1') + msg('E', "ERROR:  Divide by 0\n\0") + Z,
                     'insert into T values (1); select 2 as b' =>
                       msg('C', "INSERT 0 1\0") + rows('B', '2') + Z
                   ))
c = connect(fake)
k, rs = outcome { c.query_multi('select 1 as a; select 2 as b') }
check(k == :ok && rs.size == 2 && rs.map { |x| x.columns.map(&:name) } == [['A'], ['B']] &&
      rs.map(&:rows) == [[['1']], [['2']]] && rs.map(&:tag) == %w[SELECT SELECT],
      "multi: two results in order expected, got #{k} #{rs.inspect}")
k, r = outcome { c.query('select 1 as a; select 2 as b') }
check(k == :err && r.results&.size == 2 && r.results.map(&:rows) == [[['1']], [['2']]],
      "multi (#487): query with two row sets raises with both results, got #{k} #{r.inspect}")
k, rs = outcome { c.query_multi('insert into T values (1); select 2 as b') }
check(k == :ok && rs.size == 2 && rs[0].update_count == 1 && rs[0].columns.empty? && rs[0].tag == 'INSERT 0 1' &&
      rs[1].rows == [['2']], "multi: DML result then row set expected, got #{k} #{rs.inspect}")
k, e = outcome { c.query_multi('select 1 as a; select 1/0; select 3') }
check(k == :err && e.message.include?('Divide by 0') && e.respond_to?(:results) &&
      e.results.size == 1 && e.results[0].rows == [['1']],
      "multi: an error in the middle must raise with the earlier results, got #{k} #{e.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "multi: the connection stays in step, got #{r.inspect}")
c.close
fake.close
puts 'ok #237 query_multi returns every result; a middle error raises with the earlier results'

# 7. A timeout cancels a statement inside a transaction: the transaction is
# failed, the next statement raises 25P02, COMMIT raises 40000 (#188 drain stays).
fake = FakeNps.new(BASE.merge(
                     'insert into T values (1)' => msg('C', "INSERT 0 1\0") + Z,
                     'select slow' => ->(s, f) { s.write(CANCELLED) if f.wait_cancel }
                   ))
c = connect(fake)
c.query('begin')
c.query('insert into T values (1)')
k, e = outcome { Timeout.timeout(0.5) { c.query('select slow') } }
check(k == :err && e.is_a?(Timeout::Error), "timeout: the caller must get Timeout::Error, got #{e.inspect}")
k, e = outcome { c.query('select 42') }
check(k == :err && sqlstate(e) == '25P02', "timeout: the next statement must raise 25P02, got #{k} #{e.inspect}")
k, e = outcome { c.query('commit') }
check(k == :err && sqlstate(e) == '40000', "timeout: COMMIT must raise 40000, got #{k} #{e.inspect}")
check(fake.seen.last == 'ROLLBACK' && !fake.seen.include?('commit'), "timeout: ROLLBACK expected, seen #{fake.seen}")
c.close
fake.close
puts 'ok #237 timeout cancel in a transaction leaves it failed; COMMIT raises 40000'

if $failures.zero?
  puts 'ALL PASS tx_state_237_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
