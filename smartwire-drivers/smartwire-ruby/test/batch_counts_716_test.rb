#!/usr/bin/env ruby
# Test for #716: when statement k of a text fails, the error names k, the rows of
# statements 1..k-1 and the commit state. It says "committed" only when certain.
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

ERR = msg('E', "ERROR:  value 'toolong' too large for column\0") + Z
ABORTED = tag('*ABORT STATE*') + Z

def err_text(c, sql)
  k, e = outcome { c.query_multi(sql) }
  check(k == :err, "#{sql}: must raise, got #{k}")
  e.respond_to?(:message) ? e.message : ''
end

def no_claim(t) = !t.match?(/statement \d+ failed| ran \(|(are|is) committed/)

script = {
  'insert a; insert b; insert c' => tag('INSERT 0 1') + tag('INSERT 0 2') + ERR,
  'begin; insert a; insert c' => tag('BEGIN') + tag('INSERT 0 1') + ERR,
  'insert c' => ERR,
  'insert a; commit; insert c' => tag('INSERT 0 1') + tag('COMMIT') + ERR,
  'begin; insert a; commit' => tag('BEGIN') + tag('INSERT 0 1') + tag('ROLLBACK') + Z,
  'insert a; insert b' => tag('INSERT 0 1') + ABORTED,
  'insert a; insert c; select 1' => then_close(tag('INSERT 0 1')),
  "insert a; select 'open" => tag('INSERT 0 1') + ERR
}
fake = FakeNps.new(script)

# autocommit: set 3 fails after 1 + 2 rows
c = connect(fake)
t = err_text(c, 'insert a; insert b; insert c')
check(t.include?('statement 3 failed') && t.include?('(3 rows)') && t.include?('are committed') && t.include?('too large'),
      "autocommit note missing: #{t}")
# first statement fails: plain error
t = err_text(c, 'insert c')
check(no_claim(t) && t.include?('too large'), "first-statement failure must stay plain: #{t}")
# transaction started in the text: not committed
c = connect(fake)
t = err_text(c, 'begin; insert a; insert c')
check(t.include?('statement 3 failed') && t.include?('(1 row)') && t.include?('not committed, the transaction is aborted'),
      "transaction note missing: #{t}")
# batch inside an open transaction: not committed, never committed
c = connect(fake)
c.query('begin')
t = err_text(c, 'insert a; insert b; insert c')
check(t.include?('not committed') && !t.include?(' are committed'), "open-transaction batch: #{t}")
# explicit COMMIT in the text: no claim
c = connect(fake)
t = err_text(c, 'insert a; commit; insert c')
check(no_claim(t), "COMMIT in the text must make no claim: #{t}")
# COMMIT answered with ROLLBACK (40000): no claim
c = connect(fake)
k, e = outcome { c.query_multi('begin; insert a; commit') }
check(k == :err && sqlstate(e) == '40000' && no_claim(e.message), "40000 must make no claim: #{e.inspect}")
# guard error (aborted state tag): no claim
c = connect(fake)
t = err_text(c, 'insert a; insert b')
check(no_claim(t), "guard error must make no claim: #{t}")
# connection lost: no claim
c = connect(fake)
k, e = outcome { c.query_multi('insert a; insert c; select 1') }
check(k == :err && no_claim(e.message), "lost link must make no claim: #{e.inspect}")
# text that cannot be split: no claim
c = connect(fake)
t = err_text(c, "insert a; select 'open")
check(no_claim(t), "unsplittable text must make no claim: #{t}")
fake.close
puts 'ok #716 multi-statement failure notes'

if $failures.zero?
  puts 'ALL PASS batch_counts_716_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
