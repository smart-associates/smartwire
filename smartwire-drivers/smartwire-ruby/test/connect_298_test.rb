#!/usr/bin/env ruby
# Test for #298 (follow-ups from the review of PR #294), connect path:
# 2. A failed connect closes its socket at once (it stayed open until GC).
# 6. A connect_timeout error names the real cause: a half-sent server error
#    text must not hide the deadline, and a slow Kerberos (KDC) step is
#    named, not blamed on the server.
#
# Offline: a loopback fake appliance.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$stderr.sync = true
$failures = 0
Thread.new { sleep 120; warn 'FAILED: watchdog: the test did not end in 120 s'; exit!(1) }

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

# A fake appliance. on_op(opcode, sock) may answer a handshake frame itself
# (return true). It records when the client closes the socket: closed_at.
class FakeNps
  attr_reader :port, :closed

  def initialize(on_op: nil)
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @on_op = on_op
    @closed = false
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
      Thread.new { conn(c) }
    end
  rescue IOError, SystemCallError
    nil
  end

  def conn(c)
    loop do
      n = c.read(4).unpack1('N')
      payload = c.read(n - 4)
      op = payload.unpack1('n')
      next if @on_op&.call(op, c)

      c.write('N')
    end
  rescue IOError, SystemCallError, NoMethodError
    nil
  ensure
    c.close rescue nil
  end
end

def connect(fake, **o)
  Timeout.timeout(8) do
    SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'U', password: 'p', **o)
  end
end

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end

# 2. A failed connect closes the socket. The fake answers the database frame
# with a framed error text and then keeps its side open and reads: it sees EOF
# only when the client closes. GC is stopped so a late finalizer cannot hide
# a missing close.
GC.disable
eof_seen = Queue.new
fake = FakeNps.new(on_op: lambda { |op, c|
  next false unless op == 2

  c.write("Ebad database\0")
  # block until the client closes its end
  eof_seen << (c.read(1).nil? ? :eof : :data)
  true
})
k, e = outcome { connect(fake) }
check(k == :err && e.is_a?(SmartWire::Error), "item 2: the connect must fail, got #{k} #{e.inspect}")
got = begin
  Timeout.timeout(3) { eof_seen.pop }
rescue Timeout::Error
  :open
end
check(got == :eof, "item 2: a failed connect must close its socket at once, the server saw #{got.inspect}")
fake.close
GC.enable
puts 'ok #298 item 2: a failed connect closes the socket'

# 6a. The server sends the start of an error text and then stops (no NUL).
# The deadline is the cause. The error used to be "authentication failed:
# partial (frame 'E')" and said nothing about the deadline.
fake = FakeNps.new(on_op: lambda { |op, c|
  next false unless op == 2

  c.write('Epartial reason')
  sleep 6
  true
})
t = Time.now
k, e = outcome { connect(fake, connect_timeout: 1) }
check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('connect_timeout 1') &&
      e.message.include?('did not complete the handshake'),
      "item 6: a half-sent error text must not hide the deadline, got #{k} #{e.inspect}")
check(Time.now - t < 4, "item 6: the deadline must end the connect near 1 s, took #{(Time.now - t).round(1)} s")
fake.close

# 6b. A slow Kerberos (KDC) step used most of the budget: the error names the
# KDC and does not blame the server. A fast step keeps the server message.
def deadline_error(kdc_secs)
  a, b = UNIXSocket.pair
  cl = SmartWire::Client.allocate
  cl.instance_variable_set(:@s, a)
  cl.instance_variable_set(:@connect_timeout, 4)
  cl.instance_variable_set(:@kdc_secs, kdc_secs)
  cl.instance_variable_set(:@io_deadline, Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1)
  outcome { cl.send(:wait_io, a, :read) }
ensure
  b&.close
end
k, e = deadline_error(3.5)
check(k == :err && e.message.include?('KDC') && e.message.include?('connect_timeout 4') && !e.message.include?('did not complete'),
      "item 6: a slow KDC step must be named, got #{k} #{e.inspect}")
k, e = deadline_error(0.1)
check(k == :err && e.message.include?('did not complete the handshake'),
      "item 6: a fast KDC step keeps the server message, got #{k} #{e.inspect}")
k, e = deadline_error(0.0)
check(k == :err && e.message.include?('did not complete the handshake'),
      "item 6: no Kerberos step keeps the server message, got #{k} #{e.inspect}")
puts 'ok #298 item 6: connect_timeout errors name the real cause'

if $failures.zero?
  puts 'ALL PASS connect_298_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
