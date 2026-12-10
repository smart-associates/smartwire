#!/usr/bin/env ruby
# Test for #748: connect refuses a port outside 1..65535 before any network
# I/O, with SmartWire::Error. A listener on 4464 proves that 70000 does not
# wrap to 4464. Offline.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'

$failures = 0
def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

# A loopback listener that counts connections. Port 4464 is where 70000 wraps.
def listener(port)
  srv = TCPServer.new('127.0.0.1', port)
  count = 0
  t = Thread.new { loop { srv.accept.close; count += 1 } rescue nil }
  [srv, t, -> { count }]
rescue Errno::EADDRINUSE
  nil
end

l = listener(4464)
[70_000, 65_536, 0, -1, nil, '5480', 4464.0].each do |port|
  begin
    SmartWire::Client.connect(host: '127.0.0.1', database: 'X', user: 'u', password: 'p', port: port)
    check(false, "port #{port.inspect}: no error")
  rescue SmartWire::Error => e
    check(e.message.include?('port must be an Integer from 1 to 65535'), "port #{port.inspect}: text: #{e.message}")
  rescue StandardError => e
    check(false, "port #{port.inspect}: raised #{e.class}, not SmartWire::Error")
  end
end
sleep 0.3
check(l[2].call.zero?, "the listener on 4464 saw #{l[2].call} connection(s)") if l
l[0].close if l

# A valid port still gets past the check (refused by the closed port, not by it).
begin
  s = TCPServer.new('127.0.0.1', 0); p0 = s.addr[1]; s.close
  SmartWire::Client.connect(host: '127.0.0.1', database: 'X', user: 'u', password: 'p', port: p0)
rescue SmartWire::Error => e
  check(!e.message.include?('port must be'), "valid port refused: #{e.message}")
rescue StandardError
  nil
end

if $failures.zero?
  puts 'OK'
else
  exit 1
end
