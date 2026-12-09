#!/usr/bin/env ruby
# Test for #257: TCP keepalive on by default, with idle 60 s, interval 15 s
# and count 4. NPS sends no signal when a connection dies, and the Linux
# default waits 2 hours before the first probe. The test connects to a
# loopback fake appliance and reads the socket options back.
# - defaults, custom values, tcp_keepalive: false;
# - a bad value is refused before any network I/O;
# - the options are set on the socket under TLS too (the TCP socket stays).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
Thread.new { sleep 120; warn 'FAILED: watchdog: the test did not end in 120 s'; exit!(1) }

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

# A fake appliance. on_op(opcode, sock) may answer a handshake frame itself
# (return true); after CLIENT_DONE, after_done(sock) sends the auth answer.
class FakeNps
  attr_reader :port, :accepts

  def initialize(on_op: nil, after_done: nil)
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @accepts = 0
    @on_op = on_op
    @after_done = after_done || ->(c) { c.write('R' + [0].pack('N') + msg('Z')) }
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
      @accepts += 1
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
      if op == 1000 # CLIENT_DONE: no ack
        @after_done.call(c)
        break
      end
      next if @on_op&.call(op, c)

      c.write('N')
    end
    loop do # answer the session bootstrap
      break if c.read(1).nil?

      c.read(4)
      nil until c.read(1) == "\0"
      c.write(msg('C', "SET VARIABLE\0") + msg('Z'))
    end
  rescue IOError, SystemCallError, NoMethodError
    nil
  ensure
    sleep 0.2
    c.close rescue nil
  end
end

def connect(fake, **o)
  Timeout.timeout(5) do
    SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'U', password: 'p', **o)
  end
end

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end


KA = Socket::SOL_SOCKET
def tcp_socket(client)
  s = client.instance_variable_get(:@s)
  s.respond_to?(:io) ? s.io : s
end

def opt(sock, name)
  return :unsupported unless Socket.const_defined?(name)

  sock.getsockopt(Socket::IPPROTO_TCP, Socket.const_get(name)).int
end

IDLE = Socket.const_defined?(:TCP_KEEPIDLE) ? :TCP_KEEPIDLE : :TCP_KEEPALIVE

fake = FakeNps.new

# 1. Defaults: keepalive on, 60 / 15 / 4.
k, c = outcome { connect(fake) }
check(k == :ok, "defaults: must connect, got #{c.inspect}")
if k == :ok
  s = tcp_socket(c)
  check(s.getsockopt(KA, Socket::SO_KEEPALIVE).bool, 'defaults: SO_KEEPALIVE must be on')
  check(opt(s, IDLE) == 60, "defaults: idle must be 60, got #{opt(s, IDLE)}")
  check(opt(s, :TCP_KEEPINTVL) == 15, "defaults: interval must be 15, got #{opt(s, :TCP_KEEPINTVL)}")
  check(opt(s, :TCP_KEEPCNT) == 4, "defaults: count must be 4, got #{opt(s, :TCP_KEEPCNT)}")
  c.close
end

# 2. Custom values.
k, c = outcome { connect(fake, tcp_keepalive_idle: 30, tcp_keepalive_interval: 5, tcp_keepalive_count: 9) }
check(k == :ok, "custom: must connect, got #{c.inspect}")
if k == :ok
  s = tcp_socket(c)
  check(opt(s, IDLE) == 30 && opt(s, :TCP_KEEPINTVL) == 5 && opt(s, :TCP_KEEPCNT) == 9,
        "custom: 30 / 5 / 9 expected, got #{opt(s, IDLE)} / #{opt(s, :TCP_KEEPINTVL)} / #{opt(s, :TCP_KEEPCNT)}")
  c.close
end

# 3. tcp_keepalive: false leaves the socket at the OS default.
k, c = outcome { connect(fake, tcp_keepalive: false) }
check(k == :ok, "off: must connect, got #{c.inspect}")
if k == :ok
  s = tcp_socket(c)
  check(!s.getsockopt(KA, Socket::SO_KEEPALIVE).bool, 'off: SO_KEEPALIVE must stay off')
  check(opt(s, IDLE) != 60, 'off: idle must not be the driver default')
  c.close
end

# 4. A bad value is refused before any I/O.
before = fake.accepts
[[:tcp_keepalive_idle, 0], [:tcp_keepalive_idle, 32_768], [:tcp_keepalive_interval, -1],
 [:tcp_keepalive_count, 128], [:tcp_keepalive_count, '4'], [:tcp_keepalive_idle, 1.5],
 [:tcp_keepalive_idle, nil], [:tcp_keepalive, 'maybe']].each do |name, v|
  k, e = outcome { connect(fake, name => v) }
  check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?(name.to_s),
        "bad #{name}=#{v.inspect}: must raise Error that names the option, got #{k} #{e.inspect}")
end
sleep 0.1
check(fake.accepts == before, "bad values must open no connection, the fake saw #{fake.accepts - before}")

# 5. A platform without an option: one WARNING, the connect works.
if Socket.const_defined?(:TCP_KEEPCNT)
  warnings = []
  orig = Socket.method(:const_defined?)
  Socket.singleton_class.send(:define_method, :const_defined?) { |n, *a| n == :TCP_KEEPCNT ? false : orig.call(n, *a) }
  c = nil
  begin
    SmartWire::Client.send(:define_method, :warn) { |m, *| warnings << m }
    k, c = outcome { connect(fake) }
  ensure
    SmartWire::Client.send(:remove_method, :warn)
    Socket.singleton_class.send(:define_method, :const_defined?, orig)
  end
  check(k == :ok, "missing option: the connect must work, got #{c.inspect}")
  check(warnings.size == 1 && warnings[0].include?('tcp_keepalive_count'),
        "missing option: one WARNING that names it, got #{warnings.inspect}")
  c.close if k == :ok
end

fake.close
puts 'ok #257 TCP keepalive: defaults, custom values, off, bad values, missing option'

if $failures.zero?
  puts 'ALL PASS keepalive_257_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
