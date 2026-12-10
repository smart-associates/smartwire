#!/usr/bin/env ruby
# Test for #786: NPS sends auth code 2 (or 7) for a Kerberos user and for a
# user name that does not exist. The error text must name both causes and
# must not hold the password. A loopback fake appliance sends the code.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
Thread.new { sleep 60; warn 'FAILED: watchdog: the test did not end in 60 s'; exit!(1) }

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def fake_server(code)
  server = TCPServer.new('127.0.0.1', 0)
  Thread.new do
    c = server.accept
    loop do
      n = c.read(4).unpack1('N')
      op = c.read(n - 4).unpack1('n')
      break if op == 1000 # CLIENT_DONE: no ack

      c.write('N')
    end
    c.write('R' + [code].pack('N'))
    sleep 0.5
    c.close
  rescue IOError, SystemCallError, NoMethodError
    nil
  end
  server
end

[2, 7].each do |code|
  server = fake_server(code)
  text = begin
    Timeout.timeout(10) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'SWTEST',
                                user: 'NOUSER786', password: 'secretpw786')
    end
    'no error'
  rescue SmartWire::Error => e
    e.message
  end
  server.close
  check(text.include?('check the user name, or connect with Kerberos'), "code #{code} names both causes: #{text}")
  check(text.include?("'NOUSER786'") && text.include?("code #{code}"), "code #{code} names the user and the code: #{text}")
  check(!text.include?('secretpw786'), "code #{code}: no password in the text")
end

if $failures.zero?
  puts 'ok: auth_code2_786_test'
else
  warn "#{$failures} failure(s)"
  exit 1
end
