#!/usr/bin/env ruby
# Test for #179: the driver offers nothing below TLS 1.2 and uses OpenSSL
# security level 1, never 0. A server that offers only TLS 1.0 or only TLS 1.1
# is refused, and the error names the fix (enable_tls_v12 on NPS 7.x). TLS 1.2
# with the static-RSA suite AES256-SHA256 (the NPS 7.2 shape) still connects.
#
# Offline: a loopback fake appliance answers the NPS handshake, then runs an
# OpenSSL server with the given protocol version and cipher.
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
  c.sign(KEY, OpenSSL::Digest.new('SHA256'))
end

def read_frame(c)
  n = c.read(4).unpack1('N')
  c.read(n - 4)
end

# Returns [error, server result hash].
def run_session(version, cipher)
  server = TCPServer.new('127.0.0.1', 0)
  result = {}
  t = Thread.new do
    c = server.accept
    2.times { read_frame(c); c.write('N') }
    read_frame(c); c.write('S') # SSL_NEGOTIATE
    read_frame(c)               # SSL_CONNECT
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = CERT
    ctx.key = KEY
    ctx.min_version = ctx.max_version = version
    ctx.ciphers = "#{cipher}@SECLEVEL=0"
    ssl = OpenSSL::SSL::SSLSocket.new(c, ctx)
    ssl.sync_close = true
    begin
      Timeout.timeout(5) { ssl.accept }
      result[:version] = ssl.ssl_version
      result[:after_tls] = (Timeout.timeout(5) { ssl.readpartial(64) } rescue '')
    rescue StandardError => e
      result[:server_error] = e.message
    end
    ssl.close rescue nil
  end
  err = nil
  old = $stderr
  $stderr = StringIO.new
  begin
    Timeout.timeout(15) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'D',
                                user: 'u', password: 'p', security_level: 2)
    end
  rescue StandardError => e
    err = e
  ensure
    $stderr = old
  end
  t.join(10)
  [err, result]
ensure
  server&.close
end

FIX = 'set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart'

[[OpenSSL::SSL::TLS1_VERSION, 'TLS 1.0'], [OpenSSL::SSL::TLS1_1_VERSION, 'TLS 1.1']].each do |v, name|
  err, res = run_session(v, 'AES256-SHA')
  check(res[:version].nil?, "#{name}: the client must not negotiate #{name}, got #{res[:version].inspect}")
  check(err.is_a?(SmartWire::Error) && err.message.include?(FIX),
        "#{name}: the error must name the fix, got #{err.inspect}")
  puts "ok #179 #{name}-only server refused, the error names the fix"
end

err, res = run_session(OpenSSL::SSL::TLS1_2_VERSION, 'AES256-SHA256')
check(res[:version] == 'TLSv1.2' && res[:after_tls].to_s.bytesize.positive?,
      "TLS 1.2 AES256-SHA256 (NPS 7.2): must connect, got #{res.inspect} #{err.inspect}")
puts 'ok #179 TLS 1.2 with the static-RSA suite AES256-SHA256 still connects'

# Non-TLS bytes after 'S' (a plaintext 'E' frame, a proxy, the wrong port):
# OpenSSL says "wrong version number" or "record layer failure". This is not
# a TLS version problem, so the error must not name enable_tls_v12.
def run_plaintext_answer
  server = TCPServer.new('127.0.0.1', 0)
  t = Thread.new do
    c = server.accept
    2.times { read_frame(c); c.write('N') }
    read_frame(c); c.write('S')
    read_frame(c)
    c.write("EFATAL:  not a TLS server\0" * 4)
    sleep 1
    c.close
  end
  err = nil
  old = $stderr
  $stderr = StringIO.new
  begin
    Timeout.timeout(15) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'D',
                                user: 'u', password: 'p', security_level: 2)
    end
  rescue StandardError => e
    err = e
  ensure
    $stderr = old
  end
  t.join(5)
  err
ensure
  server&.close
end

err = run_plaintext_answer
NON_TLS = 'the server answered with non-TLS bytes after accepting TLS; check the host and port'
check(!err.nil? && !err.message.include?('enable_tls_v12'),
      "non-TLS answer: the error must not name enable_tls_v12, got #{err.inspect}")
check(!err.nil? && err.message.include?(NON_TLS),
      "non-TLS answer: the error must say to check the host and port, got #{err.inspect}")
puts 'ok #179 non-TLS bytes after S: no enable_tls_v12 text, the error names host and port'

exit($failures.zero? ? 0 : 1)
