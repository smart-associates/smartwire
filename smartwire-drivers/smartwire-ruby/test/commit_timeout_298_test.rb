#!/usr/bin/env ruby
# Test for #298 item 4: a Timeout or Interrupt during a COMMIT.
# - The ROLLBACK tag or the "COMMIT ignored" notice arrived first: the answer
#   is known, so raise 40000 (TransactionRolledBackError).
# - Neither arrived: the outcome is unknown, so raise 08007
#   (CommitOutcomeUnknownError).
# - The COMMIT tag arrived (committed), or the text has no COMMIT: the
#   timeout error stays as it was.
#
# Offline: a loopback fake appliance sends part of the answer, stalls, then
# sends ReadyForQuery (so the driver cancel and drain ends cleanly).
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


# Send these bytes, stall (the timeout fires), then end the answer.
def stall_after(bytes = '', later = '')
  lambda do |s|
    s.write(bytes) unless bytes.empty?
    sleep 1.2
    s.write(later + Z)
  end
end

notice = msg('N', "NOTICE:  current transaction is aborted, COMMIT ignored\0")
script = {
  'commit' => stall_after,
  'commit; select 1' => stall_after(tag('COMMIT')),
  'commit ignored' => stall_after(notice),
  'select slow' => stall_after,
  'select 42' => rows('A', '42') + Z
}
fake = FakeNps.new(script)

def timed(c, sql) = outcome { Timeout.timeout(0.4) { c.query(sql) } }

c = connect(fake)
k, e = timed(c, 'commit')
check(k == :err && e.is_a?(SmartWire::CommitOutcomeUnknownError) && sqlstate(e) == '08007',
      "item 4: a timeout during COMMIT with no answer must give 08007, got #{k} #{e.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "item 4: the connection must stay usable, got #{k} #{r.inspect}")

c = connect(fake)
k, e = timed(c, 'commit ignored')
check(k == :err && sqlstate(e) == '40000' && e.is_a?(SmartWire::TransactionRolledBackError),
      "item 4: a timeout after the COMMIT ignored notice must give 40000, got #{k} #{e.inspect}")

c.close
fake.close

script = {
  'commit' => stall_after(tag('ROLLBACK')),
  'select slow' => stall_after,
  'commit work' => stall_after,
  'commit; select 1' => stall_after(tag('COMMIT'))
}
fake = FakeNps.new(script)
c = connect(fake)
k, e = timed(c, 'commit')
check(k == :err && sqlstate(e) == '40000' && e.is_a?(SmartWire::TransactionRolledBackError),
      "item 4: a timeout after the ROLLBACK tag of a COMMIT must give 40000, got #{k} #{e.inspect}")
c = connect(fake)
k, e = timed(c, 'select slow')
check(k == :err && e.is_a?(Timeout::Error), "item 4: a timeout outside COMMIT must stay Timeout::Error, got #{k} #{e.inspect}")
c = connect(fake)
k, e = timed(c, 'commit; select 1')
check(k == :err && e.is_a?(Timeout::Error),
      "item 4: a timeout after the COMMIT tag (committed) must stay Timeout::Error, got #{k} #{e.inspect}")
# An Interrupt (Ctrl-C) stays an Interrupt. The outcome goes to last_commit_outcome.
def interrupted(c, sql)
  main = Thread.current
  Thread.new { sleep 0.4; main.raise(Interrupt) }
  outcome { c.query(sql) }
end

c = connect(fake)
k, e = interrupted(c, 'commit')
check(k == :err && e.instance_of?(Interrupt), "item 4: an Interrupt during COMMIT must stay Interrupt, got #{k} #{e.inspect}")
check(c.last_commit_outcome == :rolled_back, "item 4: Interrupt after the ROLLBACK tag: :rolled_back, got #{c.last_commit_outcome.inspect}")
c = connect(fake)
k, e = interrupted(c, 'commit work')
check(k == :err && e.instance_of?(Interrupt), "item 4: an Interrupt with no answer must stay Interrupt, got #{k} #{e.inspect}")
check(c.last_commit_outcome == :unknown, "item 4: Interrupt, no answer: last_commit_outcome must be :unknown, got #{c.last_commit_outcome.inspect}")
c = connect(fake)
k, e = interrupted(c, 'commit; select 1')
check(k == :err && e.instance_of?(Interrupt), "item 4: Interrupt after the COMMIT tag must stay Interrupt, got #{k} #{e.inspect}")
check(c.last_commit_outcome == :committed, "item 4: Interrupt after the COMMIT tag: :committed, got #{c.last_commit_outcome.inspect}")
fake.close
puts 'ok #298 item 4: Timeout during COMMIT gives 40000 or 08007'

if $failures.zero?
  puts 'ALL PASSED'
else
  warn "#{$failures} FAILED"
  exit 1
end
