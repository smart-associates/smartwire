#!/usr/bin/env ruby
# Test for #238: the connect path.
# 1. security_level must be an Integer 0..3. Any other value is refused
#    before any network I/O (level 4 used to hang; -1 connected in cleartext).
# 2. The appliance sends a handshake 'E' as raw text up to a NUL, with no
#    length (live: "EIncorrect request type\0" after SSL_NEGOTIATE). The
#    driver read four text bytes as a length and blocked for ever.
# 3. After AUTH_OK the 'E' is framed (marker, length, text; live: wrong
#    database name). The driver split the frame at its first NUL and
#    reported "authentication failed: " with an empty reason.
#
# Offline: a loopback fake appliance sends the bytes that the live
# appliances send.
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

# 1. Invalid security_level: refused before any I/O, with a clear error.
fake = FakeNps.new
[4, 9, -1, '2', 2.0, nil, true].each do |lvl|
  k, e = outcome { connect(fake, security_level: lvl) }
  check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('security_level') && e.message.include?(lvl.inspect),
        "level #{lvl.inspect}: must raise a SmartWire::Error that names security_level, got #{k} #{e.inspect}")
end
sleep 0.1
check(fake.accepts.zero?, "invalid levels must open no connection, the fake saw #{fake.accepts}")
[0, 1, 2].each do |lvl|
  k, e = outcome { connect(fake, security_level: lvl) }
  check(k == :ok, "level #{lvl}: must connect to a cleartext server, got #{e.inspect}")
  e.close if k == :ok
end
fake.close
puts 'ok #238 security_level outside 0..3 refused before any I/O'

# 2. A raw-text 'E' after SSL_NEGOTIATE (live form): a fast error with the text.
fake = FakeNps.new(on_op: lambda { |op, c|
  next false unless op == 11

  c.write("EIncorrect request type\0")
  true
})
t = Time.now
k, e = outcome { connect(fake, security_level: 2) }
check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('Incorrect request type'),
      "raw E at secure_session: must raise with the server text, got #{k} #{e.inspect}")
check(Time.now - t < 3, "raw E at secure_session: must not block, took #{(Time.now - t).round(1)} s")
fake.close
puts "ok #238 raw-text 'E' in the handshake is read to its NUL"

# 3. A framed 'E' after AUTH_OK (live form for a wrong database name).
nosuch = "FATAL 1:  Database \"NOSUCH\" does not exist.\n\0"
fake = FakeNps.new(after_done: lambda { |c|
  c.write('R' + [0].pack('N') + 'E' + [0, nosuch.bytesize].pack('NN') + nosuch)
})
k, e = outcome { connect(fake) }
check(k == :err && e.message.include?('Database "NOSUCH" does not exist'),
      "framed E after AUTH_OK: must give the server reason, got #{k} #{e.inspect}")
fake.close

# 4. A framed 'E' with no text: the error must still say what failed.
fake = FakeNps.new(after_done: lambda { |c|
  c.write('R' + [0].pack('N') + 'E' + [0, 1].pack('NN') + "\0")
})
k, e = outcome { connect(fake) }
check(k == :err && !e.message.strip.end_with?(':') && e.message.include?('no reason') && e.message.include?("'D'"),
      "empty E reason: the error must say what failed, got #{k} #{e.inspect}")
fake.close

# 5. A raw-text 'E' after the password (live form for a wrong password).
fake = FakeNps.new(after_done: lambda { |c|
  c.write('R' + [5].pack('N') + 'JH')
  n = c.read(4).unpack1('N')
  c.read(n - 4)
  c.write("EPassword authentication failed for user 'U'\0")
})
k, e = outcome { connect(fake) }
check(k == :err && e.message.include?("Password authentication failed for user 'U'"),
      "raw E after the password: must give the server text, got #{k} #{e.inspect}")
fake.close
puts "ok #238 'E' after the auth request gives the server reason (framed, empty, raw)"

if $failures.zero?
  puts 'ALL PASS connect_238_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
