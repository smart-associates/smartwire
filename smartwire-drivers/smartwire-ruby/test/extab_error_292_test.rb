#!/usr/bin/env ruby
# Test for #292: the EXTAB_ERROR frame of a failed local-file load.
# NPS reads exactly 8 bytes after the int32 EXTAB_ERROR status. The old frame
# (status + message + file name) was longer: the server read byte 13 as a new
# command, sent "FATAL 1:  Socket command type g unknown" and ended the
# session, and the driver closed the connection. The driver must send the
# 12-byte frame, read 'x', the log exchange 'e', 'E' and 'Z', keep the
# connection, and raise the local reason with the server text. A server that
# never answers gets two cancels (half and full deadline), then a close.
#
# Offline: a loopback fake appliance reads the frame as the real server does
# (live NPS 11.2 and 7.2, raw probes in issue #292).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'openssl'
require 'timeout'
require 'tmpdir'
require 'fileutils'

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
  attr_reader :port, :seen, :cancels

  def initialize(script, tls: false)
    @script = script
    @tls = tls
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @seen = []
    @cancels = 0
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
        @cancels += 1
        Thread.new { c.read(8); c.close }
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  end

  def tls_accept(sock)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=rb292')
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = cert
    ctx.key = key
    OpenSSL::SSL::SSLSocket.new(sock, ctx).tap(&:accept)
  end

  def main_conn(c, head)
    buf = head
    loop do
      n = buf.unpack1('N')
      payload = buf[4..] + c.read(n - buf.bytesize)
      buf = ''.b
      op = payload.unpack1('n')
      break if op == 1000

      if @tls && op == 11 # SSL_NEGOTIATE: offer TLS
        c.write('S')
      elsif @tls && op == 12 # SSL_CONNECT: the TLS handshake follows at once
        c = tls_accept(c)
      else
        c.write('N')
      end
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
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil
  end
end

def connect(fake, **o) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p', **o)

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end

LOGDIR = Dir.mktmpdir('rb292_')
at_exit { FileUtils.rm_rf(LOGDIR) }
FRAME_12 = ["000000020002455200024f52"].pack('H*')
ROLLED_BACK = 'Transaction rolled back by client'
$frames = []
$strays = []

# The server side of a load: 'l' request, then read the frame of the client.
# answer :normal = 'x', 'e', 'E', 'Z' as live NPS; :silent = nothing.
# A byte after the 12 bytes is a stray command: FATAL and the session ends.
def load_lambda(client_path, answer = :normal)
  lambda do |c|
    c.write('l'.b + "\0\0\0\0".b + "\0\0\0\0".b + client_path.b + "\0" + [1].pack('N'))
    c.read(4) # client version
    c.write([0].pack('N') + [65_536].pack('N'))
    frame = c.read(12)
    $frames << frame
    if IO.select([c], nil, nil, 0.4) # anything after the 12 bytes
      $strays << c.read(1)
      c.write(msg('E', "FATAL 1:  Socket command type #{$strays.last} unknown\0") + Z)
      c.close
      next
    end
    next if answer == :silent

    c.write('x'.b + "\0\0\0\0".b + "\0\0\0\0".b)
    log = 'nz.log'
    c.write('e'.b + "\0\0\0\0".b + [LOGDIR.bytesize + 1].pack('N') + LOGDIR.b + "\0" + log + "\0" + [1].pack('N') + [0].pack('N'))
    c.write(msg('E', "#{ROLLED_BACK}\0") + Z)
  end
end

Z_OK = rows('A', '42') + Z
# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
missing_dir = Dir.mktmpdir('sw292')
at_exit { FileUtils.rm_rf(missing_dir) }
missing = File.join(missing_dir, 'data.csv')
sql_missing = "insert into T select * from external '#{missing}' using (remotesource 'ruby')"
sql_policy = "insert into T select * from external '/etc/passwd' using (remotesource 'ruby')"
sql_silent = "insert into T select * from external '#{missing}' using (remotesource 'silent')"
script = {
  sql_missing => load_lambda(missing),
  sql_policy => load_lambda('/etc/passwd'),
  sql_silent => load_lambda(missing, :silent),
  'select 42' => Z_OK
}

# 1. A missing file: the 12-byte frame, the local reason with the server
# text, and the connection stays open for the next statement.
fake = FakeNps.new(script)
c = connect(fake)
k, e = outcome { c.query(sql_missing) }
check($frames == [FRAME_12], "missing file: the client must send exactly the 12-byte frame, got #{$frames.inspect}")
check($strays.empty?, "missing file: a stray byte reached the server: #{$strays.inspect}")
check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('external table load failed') &&
      e.message.include?(missing) && e.message.include?("server: #{ROLLED_BACK}") &&
      !e.message.include?('connection is closed'),
      "missing file: the error must carry the local reason and the server text, got #{k} #{e.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "missing file: the connection must stay usable, got #{k} #{r.inspect}")
c.close
fake.close
puts 'ok #292 a missing file: 12-byte frame, local reason + server text, connection kept'

# 2. A policy refusal (local_data_dir): the same, and the path of the client
# file system stays off the wire (only "ER" and "OR" go out).
$frames.clear
Dir.mktmpdir do |dir|
  fake = FakeNps.new(script)
  c = connect(fake, local_data_dir: dir)
  k, e = outcome { c.query(sql_policy) }
  check($frames == [FRAME_12], "policy: the client must send exactly the 12-byte frame, got #{$frames.inspect}")
  check(k == :err && e.message.include?('external table load failed') && e.message.include?("server: #{ROLLED_BACK}"),
        "policy: the error must carry the local reason and the server text, got #{k} #{e.inspect}")
  k, r = outcome { c.query('select 42') }
  check(k == :ok && r.rows == [['42']], "policy: the connection must stay usable and the old reason must be gone, got #{k} #{r.inspect}")
  c.close
  fake.close
end
check($strays.empty?, "policy: a stray byte reached the server: #{$strays.inspect}")
puts 'ok #292 a policy refusal: 12-byte frame, connection kept, no stale reason'

# 3. The server never answers after the frame: a cancel at half and at the
# full deadline, then the close, and an error that says why.
SmartWire::Client.drain_seconds = 2
$frames.clear
fake = FakeNps.new(script)
c = connect(fake)
t = Time.now
k, e = outcome { Timeout.timeout(15) { c.query(sql_silent) } }
secs = Time.now - t
check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('did not end the statement') &&
      e.message.include?('external table load failed'),
      "silent server: the guard must end the statement with a clear error, got #{k} #{e.inspect}")
check(secs.between?(1.5, 6), "silent server: the guard must act at the drain deadline, took #{secs.round(1)} s")
check(fake.cancels == 2, "silent server: two cancels (half and full deadline), got #{fake.cancels}")
k, e = outcome { c.query('select 42') }
check(k == :err && e.message.include?('connection is closed'),
      "silent server: the connection must be closed after the guard, got #{k} #{e.inspect}")
fake.close
puts 'ok #292 a silent server gets two cancels, then the close'

# 4. A failed load inside BEGIN. The server answers 'E' "Transaction rolled
# back by client", but the driver cannot know that no transaction is left
# (NPS sends no transaction status), so it keeps the safe state: open and
# failed. The next plain statement raises 25P02, ROLLBACK clears the state,
# and then a plain statement runs. (Live NPS 11.2: the row inserted after
# BEGIN is gone, count 0.)
SmartWire::Client.drain_seconds = 3
$frames.clear
fake = FakeNps.new(script)
c = connect(fake)
c.query('begin')
k, e = outcome { c.query(sql_missing) }
check(k == :err && e.message.include?("server: #{ROLLED_BACK}"), "begin: the load must fail with the server text, got #{k} #{e.inspect}")
check($frames == [FRAME_12], "begin: the client must send the 12-byte frame, got #{$frames.inspect}")
check(c.instance_variable_get(:@in_tx) == true && c.instance_variable_get(:@tx_failed) == true,
      "begin: after 'E' and 'Z' the state must be open and failed, got in_tx=#{c.instance_variable_get(:@in_tx).inspect} " \
      "failed=#{c.instance_variable_get(:@tx_failed).inspect}")
k, e = outcome { c.query('select 42') }
check(k == :err && e.is_a?(SmartWire::TransactionAbortedError), "begin: a plain statement must raise 25P02, got #{k} #{e.inspect}")
k, r = outcome { c.query('rollback') }
check(k == :ok && c.instance_variable_get(:@in_tx) == false && c.instance_variable_get(:@tx_failed) == false,
      "begin: ROLLBACK must succeed and clear the state, got #{k} #{r.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "begin: a plain statement runs after the ROLLBACK, got #{k} #{r.inspect}")
c.close
fake.close
puts 'ok #292 a failed load inside BEGIN: open and failed, ROLLBACK clears it'

# 5. The silent-server guard under TLS: closing the TLS socket (its TCP
# socket, @s.io) from the guard thread must wake the blocked reader.
SmartWire::Client.drain_seconds = 2
$frames.clear
fake = FakeNps.new(script, tls: true)
c = connect(fake, security_level: 3)
check(c.instance_variable_get(:@s).respond_to?(:io), 'tls: the connection must run over TLS')
t = Time.now
k, e = outcome { Timeout.timeout(15) { c.query(sql_silent) } }
secs = Time.now - t
check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('did not end the statement'),
      "tls: the guard must wake the reader with the clear error, got #{k} #{e.inspect}")
check(secs.between?(1.5, 6), "tls: the guard must act at the drain deadline, took #{secs.round(1)} s")
check(fake.cancels == 2, "tls: two cancels, got #{fake.cancels}")
k, e = outcome { c.query('select 42') }
check(k == :err && e.message.include?('connection is closed'), "tls: the connection must be closed, got #{k} #{e.inspect}")
fake.close
puts 'ok #292 the guard close wakes a TLS reader'

if $failures.zero?
  puts 'ALL PASS extab_error_292_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
