#!/usr/bin/env ruby
# Test for #134 phase 2: a TLS session without forward secrecy (TLS 1.2 with
# RSA key exchange, the NPS 7.2 shape) logs ONE warning per connection, and
# require_forward_secrecy: true refuses it before any authentication byte.
#
# Offline: a loopback fake appliance answers the NPS handshake, then runs an
# OpenSSL server that offers TLS 1.2 with only AES256-SHA256 (RSA key
# exchange) or only ECDHE-RSA-AES256-GCM-SHA384. The fake counts the
# application bytes the client sends after the TLS handshake.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'openssl'
require 'stringio'
require 'timeout'

$failures = 0
def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

KEY = OpenSSL::PKey::RSA.new(2048)
CERT = OpenSSL::X509::Certificate.new.tap do |c|
  c.version = 2
  c.serial = 1
  c.subject = c.issuer = OpenSSL::X509::Name.parse('/CN=fake-nps')
  c.public_key = KEY.public_key
  c.not_before = Time.now - 60
  c.not_after = Time.now + 3600
  ef = OpenSSL::X509::ExtensionFactory.new(c, c)
  c.add_extension(ef.create_extension('keyUsage', 'digitalSignature,keyEncipherment', true))
  c.sign(KEY, OpenSSL::Digest.new('SHA256'))
end

def read_frame(c)
  n = c.read(4).unpack1('N')
  c.read(n - 4).unpack1('n')
end

# Returns [error, captured stderr, server result hash].
def run_session(cipher, **opts)
  server = TCPServer.new('127.0.0.1', 0)
  result = {}
  t = Thread.new do
    c = server.accept
    [1, 2].each { |op| result[:bad] = op unless read_frame(c) == op; c.write('N') }
    # SSL_NEGOTIATE: like an appliance that allows both, answer 'S' only when
    # the client prefers or requires TLS (level 2 or 3).
    n = c.read(4).unpack1('N')
    result[:level] = c.read(n - 4)[2, 4].unpack1('N')
    if result[:level] < 2
      c.write('N')
      result[:after_tls] = ''
      next
    end
    c.write('S')
    read_frame(c)               # SSL_CONNECT
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = CERT
    ctx.key = KEY
    ctx.min_version = ctx.max_version = OpenSSL::SSL::TLS1_2_VERSION
    ctx.ciphers = cipher
    ssl = OpenSSL::SSL::SSLSocket.new(c, ctx)
    ssl.sync_close = true
    ssl.accept
    result[:cipher] = ssl.cipher.first
    got = +''.b
    begin
      Timeout.timeout(5) do
        # Read until the client closes, or until it sent its first frame.
        loop do
          got << ssl.readpartial(4096)
          break if got.bytesize >= 4
        end
      end
    rescue EOFError, IOError, OpenSSL::SSL::SSLError, Errno::ECONNRESET, Timeout::Error
      nil
    end
    result[:after_tls] = got
    ssl.close rescue nil
  end
  err = nil
  old = $stderr
  $stderr = StringIO.new
  begin
    Timeout.timeout(15) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'D',
                                user: 'u', password: 'p', **{ security_level: 2 }.merge(opts))
    end
  rescue StandardError => e
    err = e
  ensure
    log = $stderr.string
    $stderr = old
  end
  t.join(10)
  [err, log, result]
ensure
  server&.close
end

FS_LINE = 'TLS session without forward secrecy'

# 1. RSA key exchange, default: connects past TLS, ONE warning, names protocol and cipher.
err, log, res = run_session('AES256-SHA256')
check(res[:cipher] == 'AES256-SHA256', "rsa: server negotiated #{res[:cipher].inspect}")
check(log.scan(FS_LINE).size == 1, "rsa default: exactly one warning expected, got #{log.inspect}")
check(log.include?('TLSv1.2 AES256-SHA256'), "rsa default: warning must name protocol and cipher: #{log.inspect}")
check(res[:after_tls].to_s.bytesize.positive?, 'rsa default: the driver must go on with the handshake')
check(!(err && err.message.include?('forward secrecy')), "rsa default: must not refuse, got #{err.inspect}")
puts 'ok #134 rsa default: one warning, connection continues'

# 2. RSA key exchange, require_forward_secrecy: refusal, no byte after TLS.
err, log, res = run_session('AES256-SHA256', require_forward_secrecy: true)
check(err.is_a?(SmartWire::Error) && err.message.include?('forward secrecy') &&
      err.message.include?('protocol TLSv1.2, cipher AES256-SHA256'),
      "rsa required: must raise naming protocol and cipher, got #{err.inspect}")
check(res[:after_tls] == '', "rsa required: no byte may follow the TLS handshake, got #{res[:after_tls].inspect}")
puts 'ok #134 rsa require_forward_secrecy: refused, 0 bytes sent after TLS'

# 3. ECDHE: no warning; with the option the driver still goes on.
[{}, { require_forward_secrecy: true }].each do |o|
  err, log, res = run_session('ECDHE-RSA-AES256-GCM-SHA384', **o)
  check(res[:cipher] == 'ECDHE-RSA-AES256-GCM-SHA384', "ecdhe: server negotiated #{res[:cipher].inspect}")
  check(!log.include?(FS_LINE), "ecdhe #{o}: no warning expected, got #{log.inspect}")
  check(res[:after_tls].to_s.bytesize.positive?, "ecdhe #{o}: the driver must go on (#{err.inspect})")
  puts "ok #134 ecdhe #{o}: no warning, connection continues"
end

# 4. The pure rule.
check(SmartWire.forward_secret?('TLSv1.3', 'TLS_AES_256_GCM_SHA384'), 'TLS 1.3 is forward secret')
check(SmartWire.forward_secret?('TLSv1.2', 'DHE-RSA-AES256-GCM-SHA384'), 'DHE is forward secret')
check(!SmartWire.forward_secret?('TLSv1.2', 'AES128-GCM-SHA256'), 'RSA kx is not forward secret')
puts 'ok #134 forward_secret? rule'

# 5. Cleartext (amendments 1 and 2): the option needs a TLS session. A fake
# server answers 'N' (no TLS) to SSL_NEGOTIATE and records the level asked.
# Returns [error, server result hash].
def decline_session(**opts)
  server = TCPServer.new('127.0.0.1', 0)
  result = { conn: false }
  t = Thread.new do
    c = server.accept
    result[:conn] = true
    [1, 2].each { read_frame(c); c.write('N') }
    n = c.read(4).unpack1('N')
    body = c.read(n - 4)
    result[:level] = body[2, 4].unpack1('N')
    c.write('N')
    # Read to EOF: a refusal must close the socket and send no login byte.
    # Read until EOF, or until the client sent its next frame (>= 4 bytes).
    got = +''.b
    result[:after] = begin
      Timeout.timeout(5) do
        loop do
          got << c.readpartial(4096)
          break got if got.bytesize >= 4
        end
      end
    rescue EOFError, IOError, SystemCallError
      got
    rescue Timeout::Error
      :no_eof
    end
    c.close
  end
  err = nil
  old = $stderr
  $stderr = StringIO.new
  begin
    Timeout.timeout(10) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'D',
                                user: 'u', password: 'p', **opts)
    end
  rescue StandardError => e
    err = e
  ensure
    $stderr = old
  end
  t.join(result[:conn] ? 8 : 1)
  t.kill
  [err, result]
ensure
  server&.close
end

CLEAR = 'require_forward_secrecy needs a TLS session, but the server declined TLS ' \
        '(or the security level allows cleartext); the connection was closed before authentication.'
[0, 2].each do |level|
  err, res = decline_session(security_level: level, require_forward_secrecy: true)
  check(err.is_a?(SmartWire::Error) && err.message == CLEAR, "cleartext level #{level}: refusal expected, got #{err.inspect}")
  check(res[:after] == '', "cleartext level #{level}: no login byte and EOF expected, got #{res[:after].inspect}")
  check(res[:level] == 2, "cleartext level #{level}: the option must ask for TLS (level 2), asked #{res[:level].inspect}")
  puts "ok #134 cleartext level #{level} + require_forward_secrecy: refused, EOF before any login byte"
end
err, res = decline_session(security_level: 1, require_forward_secrecy: true)
check(err.is_a?(SmartWire::Error) && err.message == CLEAR, "level 1: refusal expected, got #{err.inspect}")
check(!res[:conn], 'level 1: the refusal must come before any network I/O')
puts 'ok #134 level 1 (only unsecured) + require_forward_secrecy: refused before any I/O'
err, res = decline_session(security_level: 0)
check(res[:after].is_a?(String) && res[:after].bytesize.positive? && res[:level].zero?,
      "cleartext without the option: unchanged (level 0, login goes on), got #{res.inspect} #{err.inspect}")
puts 'ok #134 cleartext without the option: unchanged'
# A server that offers TLS: the default level plus the option connects over TLS.
err, log, res = run_session('ECDHE-RSA-AES256-GCM-SHA384', security_level: 0, require_forward_secrecy: true)
check(res[:cipher] == 'ECDHE-RSA-AES256-GCM-SHA384' && res[:after_tls].to_s.bytesize.positive?,
      "level 0 + option, TLS offered: must connect over TLS, got #{res.inspect} #{err.inspect}")
puts 'ok #134 level 0 + require_forward_secrecy, TLS offered: connects over TLS'

exit($failures.zero? ? 0 : 1)
