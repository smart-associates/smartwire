#!/usr/bin/env ruby
# Test for #752: a certificate check (ssl_verify ca/full or ssl_root_cert)
# needs a TLS session. Level 1 is refused before any network I/O, with a
# configuration error and no "on-path attacker" text. Level 0 asks for TLS
# (level 2 on the wire); before, it sent 0 and the server answered 'N'.
# Offline: a loopback fake appliance answers 'N' and records the level asked.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$failures = 0
def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def read_frame(c)
  n = c.read(4).unpack1('N')
  c.read(n - 4)
end

# Returns [error, server result hash].
def session(**opts)
  server = TCPServer.new('127.0.0.1', 0)
  result = { conn: false }
  t = Thread.new do
    c = server.accept
    result[:conn] = true
    [1, 2].each { read_frame(c); c.write('N') }
    result[:level] = read_frame(c)[2, 4].unpack1('N')
    c.write('N')
    begin
      Timeout.timeout(3) { c.read }
    rescue StandardError
      nil
    end
    c.close
  end
  err = nil
  begin
    Timeout.timeout(10) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'D',
                                user: 'u', password: 'p', **opts)
    end
  rescue StandardError => e
    err = e
  end
  t.join(result[:conn] ? 6 : 0.5)
  t.kill
  [err, result]
ensure
  server&.close
end

[{ ssl_verify: 'ca' }, { ssl_verify: 'full' }, { ssl_root_cert: '/tmp/pin752.pem' }].each do |o|
  err, res = session(security_level: 1, **o)
  check(err.is_a?(SmartWire::Error) && err.message.include?('needs TLS, but security_level=1 allows only cleartext') &&
        !err.message.include?('on-path'), "level 1 #{o}: configuration error expected, got #{err.inspect}")
  check(!res[:conn], "level 1 #{o}: the refusal must come before any network I/O")
  puts "ok #752 level 1 + #{o}: refused before any I/O"
  err, res = session(security_level: 0, **o)
  check(res[:level] == 2, "level 0 #{o}: must ask for TLS (level 2), asked #{res[:level].inspect}")
  puts "ok #752 level 0 + #{o}: asks for TLS"
end
# Control: no certificate check keeps level 0 and goes on in cleartext.
_err, res = session(security_level: 0)
check(res[:level] == 0, "control: level 0 stays 0, asked #{res[:level].inspect}")
puts 'ok #752 control: level 0 without a certificate check is unchanged'

exit($failures.zero? ? 0 : 1)
