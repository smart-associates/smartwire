#!/usr/bin/env ruby
# Test for #271.
# 1. read_handshake_error read 4 bytes before it chose the raw or the framed
#    form. A raw 'E' with 0 to 2 text bytes and a NUL ("Ex\0") on a socket
#    that stays open blocked Client.connect for ever. The reader must peek 1
#    byte, and every handshake read must have a deadline (connect_timeout).
# 2. A refused external-table file set @ext_refused. When the server then
#    sent an 'E', the refusal stayed set, and the NEXT statement (which ran
#    and committed on the server) raised the old refusal at its 'Z'. A
#    caller that retries stores the row twice.
#
# Offline: a loopback fake appliance sends the bytes.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'
require 'tmpdir'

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

Z = msg('Z')

# A fake appliance. on_op(opcode, sock) may answer a handshake frame itself
# (return true); after CLIENT_DONE, after_done(sock) sends the auth answer.
# script maps a SQL text to the answer bytes or to a lambda(sock).
class FakeNps
  attr_reader :port, :seen

  def initialize(on_op: nil, after_done: nil, script: {})
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @on_op = on_op
    @after_done = after_done || ->(c) { c.write('R' + [0].pack('N') + Z) }
    @script = script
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
      a = @script.fetch(sql) { msg('C', "#{sql.split.first.upcase}\0") + Z }
      a.respond_to?(:call) ? a.call(c) : c.write(a)
    end
  rescue IOError, SystemCallError, NoMethodError
    nil
  end
end

def connect(fake, **o)
  SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'U', password: 'p', **o)
end

def outcome
  t = Time.now
  r = begin
    [:ok, Timeout.timeout(15) { yield }]
  rescue Exception => e # rubocop:disable Lint/RescueException
    [:err, e]
  end
  r << (Time.now - t)
end

# 1a. A short raw 'E' ("Ex\0") on a socket that stays open: a fast error with
# the text. Before the fix, connect blocked until the 15 s guard.
[["Ex\0", 'x'], ["Exy\0", 'xy']].each do |bytes, text|
  fake = FakeNps.new(on_op: lambda { |op, c|
    next false unless op == 2 # the database frame

    c.write(bytes)
    true
  })
  k, e, secs = outcome { connect(fake, connect_timeout: 10) }
  check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?("failed: #{text} (frame 'E')"),
        "short raw E #{bytes.inspect}: must raise with the text, got #{k} #{e.inspect}")
  check(secs < 3, "short raw E #{bytes.inspect}: must not wait, took #{secs.round(1)} s")
  fake.close
end
puts "ok #271 a short raw 'E' on an open socket fails at once"

# 1b. An 'E' with no text and a server that then sends nothing (the 4-byte
# read cannot complete), and a server that never answers: the handshake
# deadline ends connect.
[["E\0", 'send_database'], ['', 'send_database']].each do |bytes, what|
  fake = FakeNps.new(on_op: lambda { |op, c|
    next false unless op == 2

    c.write(bytes) unless bytes.empty?
    true
  })
  k, e, secs = outcome { connect(fake, connect_timeout: 1) }
  check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('connect_timeout'),
        "silent server after #{bytes.inspect} (#{what}): must raise the deadline error, got #{k} #{e.inspect}")
  check(secs < 4, "silent server after #{bytes.inspect}: must end near the 1 s deadline, took #{secs.round(1)} s")
  fake.close
end
# A silent server after AUTH_OK (Kerberos and password reads use the same path).
fake = FakeNps.new(after_done: ->(c) { c.write('R' + [0].pack('N')) })
k, e, secs = outcome { connect(fake, connect_timeout: 1) }
check(k == :err && e.message.include?('connect_timeout') && secs < 4,
      "silent server after AUTH_OK: must raise the deadline error, got #{k} #{e.inspect} in #{secs.round(1)} s")
fake.close
# An invalid connect_timeout is refused before any I/O.
fake = FakeNps.new
[0, -1, '5'].each do |v|
  k, e, = outcome { connect(fake, connect_timeout: v) }
  check(k == :err && e.message.include?('connect_timeout'), "connect_timeout #{v.inspect}: must be refused, got #{k} #{e.inspect}")
end
k, c, = outcome { connect(fake) }
check(k == :ok, "default connect_timeout: must connect, got #{c.inspect}")
k, c2, = outcome { connect(fake, connect_timeout: nil) }
check(k == :ok, "connect_timeout nil (no deadline): must connect, got #{c2.inspect}")
# After connect, a statement has no handshake deadline (the #188 rules apply).
check(c.instance_variable_get(:@io_deadline).nil?, 'the handshake deadline must end with connect')
c.close
c2.close
fake.close
puts 'ok #271 the handshake reads have a deadline (connect_timeout)'

# 2. A refused unload file, then an 'E' in that unload: the next statement
# reports its own result, not the old refusal.
dir = Dir.mktmpdir('sw271')
outside = '/tmp/sw271_outside_unload.dat'
u = 'u'.b + "\xFF\xFF\xFF\xFF".b + ("\0" * 26) + [outside.bytesize + 1].pack('N') + outside + "\0"
fake = FakeNps.new(script: {
                     'unload' => lambda { |s|
                       s.write(u)
                       s.read(4) # the driver's ack
                       s.write(msg('E', "ERROR:  unload failed on the server\n\0") + Z)
                     },
                     'insert into T values (1)' => msg('C', "INSERT 0 1\0") + Z
                   })
c = connect(fake, local_data_dir: dir)
k, e, = outcome { c.query('unload') }
check(k == :err && e.message.include?('unload failed on the server'),
      "refused unload: the statement must raise the server error, got #{k} #{e.inspect}")
k, e, = outcome { c.do('insert into T values (1)') }
check(k == :ok && e == 1, "refused unload: the next statement must report its own result (1 row), got #{k} #{e.inspect}")
check(!File.exist?(outside), 'refused unload: nothing may be written outside local_data_dir')
c.close
fake.close
puts 'ok #271 a refusal is never reported by the next statement'

if $failures.zero?
  puts 'ALL PASS handshake_exttab_271_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
