#!/usr/bin/env ruby
# Live #257: the keepalive options are on the socket of a real connection,
# and the connection runs a statement. Short statements only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby keepalive_257_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV.fetch('SMARTWIRE_TEST_DB', 'SWTEST')
if hosts.empty? || user.nil? || password.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD'
  exit 2
end

$failures = 0
def check(cond, msg)
  puts "  #{cond ? 'ok  ' : 'FAIL'} #{msg}"
  $failures += 1 unless cond
end

idle = Socket.const_defined?(:TCP_KEEPIDLE) ? :TCP_KEEPIDLE : :TCP_KEEPALIVE
hosts.each_with_index do |host, i|
  puts "== host #{i + 1}"
  [[{}, [60, 15, 4]], [{ tcp_keepalive_idle: 30, tcp_keepalive_interval: 10, tcp_keepalive_count: 3 }, [30, 10, 3]]].each do |opts, want|
    c = SmartWire::Client.connect(host: host, database: db, user: user, password: password, **opts)
    s = c.instance_variable_get(:@s)
    s = s.io if s.respond_to?(:io)
    got = [idle, :TCP_KEEPINTVL, :TCP_KEEPCNT].map { |n| s.getsockopt(Socket::IPPROTO_TCP, Socket.const_get(n)).int }
    check(s.getsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE).bool && got == want, "options #{want.inspect}, got #{got.inspect}")
    check(c.query('select 1').rows == [['1']], 'the connection runs a statement')
    c.close
  end
end
puts $failures.zero? ? 'ALL PASS' : "#{$failures} FAILURE(S)"
exit($failures.zero? ? 0 : 1)
