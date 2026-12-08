#!/usr/bin/env ruby
# Test for #282: NPS 7.2 and 11.2 answer the COMMIT of a transaction that the
# server aborted with the NOTICE "transaction is aborted, COMMIT ignored; now
# accepting queries" and the tag COMMIT, and roll back (measured live). The
# tag alone read as success. The driver must raise TransactionRolledBackError
# (SQLSTATE 40000) with the notice text:
# - case-insensitive, also when COMMIT is not the first statement;
# - only for the statement that the notice belongs to;
# - also when the link drops or a later drain fails after the notice.
# The transaction state must not stay "committed" (open) after the 40000.
#
# Offline: a loopback fake appliance answers each query by script.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$stderr.sync = true
$failures = 0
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

def tag(t) = msg('C', "#{t}\0")

def rows(col, *vals)
  msg('T', [1].pack('s>') + "#{col}\0" + [23, 4, -1].pack('l> s> l>') + "\0") +
    vals.map { |v| msg('D', "\x80".b + [4 + v.bytesize].pack('l>') + v) }.join +
    msg('C', "SELECT\0")
end

Z = msg('Z')

# One fake appliance per scenario. The script maps a SQL text to the answer
# bytes, or to a lambda(sock) for a special answer (close the socket).
class FakeNps
  attr_reader :port, :seen

  def initialize(script)
    @script = script
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @seen = []
    @thread = Thread.new { serve }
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
        Thread.new { c.read(8); c.close }
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def main_conn(c, head)
    buf = head
    loop do
      n = buf.unpack1('N')
      payload = buf[4..] + c.read(n - buf.bytesize)
      buf = ''.b
      break if payload.unpack1('n') == 1000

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
        c.write(tag('SET VARIABLE') + Z)
        next
      end
      @seen << sql
      a = @script.fetch(sql) { tag(sql.split.first.upcase) + Z }
      a.respond_to?(:call) ? a.call(c) : c.write(a)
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

# Answer with these bytes, then close the socket (the link is lost).
def then_close(bytes = '')
  lambda do |s|
    s.write(bytes) unless bytes.empty?
    s.close
  end
end

NOTICE = "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n\0"
IGN = msg('N', NOTICE) + tag('COMMIT')

script = {
  'commit' => IGN + Z,
  'COMMIT work' => msg('N', "NOTICE:  Transaction Is Aborted, commit IGNORED\n\0") + tag('COMMIT') + Z,
  'insert into T values (1); commit; select 42' => tag('INSERT 0 1') + IGN + rows('A', '42') + Z,
  'insert into T values (2); commit' =>
    msg('N', "NOTICE:  COMMIT ignored (not this statement)\n\0") + tag('INSERT 0 1') + tag('COMMIT') + Z,
  'commit; select 42' => then_close(IGN),
  'commit; select 1/0' => then_close(IGN + msg('E', "ERROR:  Divide by 0\n\0")),
  'commit;' => then_close(msg('N', NOTICE)),
  'select 42' => rows('A', '42') + Z
}
fake = FakeNps.new(script)
c = connect(fake)
c.query('begin')
c.query('insert into T values (1)')
k, e = outcome { c.query('commit') }
check(k == :err && e.is_a?(SmartWire::TransactionRolledBackError) && sqlstate(e) == '40000' &&
      e.message.include?('rolled back, not committed') && e.message.include?('COMMIT ignored; now accepting queries'),
      "notice: COMMIT ignored must raise 40000 with the notice text, got #{k} #{e.inspect}")
check(!c.send(:instance_variable_get, :@in_tx), 'notice: the transaction must not stay open after the 40000')
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "notice: the session is idle after the 40000, got #{k} #{r.inspect}")
check(!fake.seen.include?('ROLLBACK'), "notice: the server already rolled back, no ROLLBACK is sent, seen #{fake.seen}")
c.query('begin')
k, e = outcome { c.query('COMMIT work') }
check(k == :err && sqlstate(e) == '40000', "notice: the match must ignore case, got #{k} #{e.inspect}")
c.query('begin')
k, e = outcome { c.query_multi('insert into T values (1); commit; select 42') }
check(k == :err && sqlstate(e) == '40000' && e.results&.size == 1 && e.results[0].update_count == 1,
      "notice: COMMIT as the 2nd statement must raise 40000 with the earlier results, got #{k} #{e.inspect}")
c.query('begin')
k, r = outcome { c.query_multi('insert into T values (2); commit') }
check(k == :ok && r.size == 2 && r[1].tag == 'COMMIT',
      "notice: a notice of another statement must not fail the COMMIT, got #{k} #{r.inspect}")
c.close
c = connect(fake)
k, e = outcome { c.query('commit; select 42') }
check(k == :err && sqlstate(e) == '40000', "notice: a link lost after the notice must still give 40000, got #{k} #{e.inspect}")
c = connect(fake)
k, e = outcome { c.query('commit; select 1/0') }
check(k == :err && sqlstate(e) == '40000', "notice: a failed drain after the notice must still give 40000, got #{k} #{e.inspect}")
c = connect(fake)
k, e = outcome { c.query('commit;') }
check(k == :err && sqlstate(e) == '40000',
      "notice: the notice arrived, then the link was lost before the tag: 40000, got #{k} #{e.inspect}")
fake.close
puts 'ok #282 COMMIT ignored notice raises 40000, scoped to its statement, kept after a lost link'

if $failures.zero?
  puts 'ALL PASS commit_ignored_282_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
