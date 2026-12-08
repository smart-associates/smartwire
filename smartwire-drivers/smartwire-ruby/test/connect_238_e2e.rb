#!/usr/bin/env ruby
# Live #238: the connect path refuses a bad security_level at once and gives
# the server reason for a wrong database and a wrong password. No objects.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby connect_238_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'timeout'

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
  if cond
    puts "  ok   #{msg}"
  else
    $failures += 1
    puts "  FAIL #{msg}"
  end
end

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  try = lambda do |**o|
    t = Time.now
    e = begin
      Timeout.timeout(15) do
        SmartWire::Client.connect(host: host, user: user, password: password, database: db, **o).close
      end
      nil
    rescue StandardError, Timeout::Error => x
      x
    end
    [e, Time.now - t]
  end
  [4, 9, -1].each do |lvl|
    e, secs = try.call(security_level: lvl)
    check(e.is_a?(SmartWire::Error) && e.message.include?('security_level') && secs < 1,
          "security_level #{lvl}: refused in #{secs.round(2)} s (#{e&.message})")
  end
  e, = try.call(database: 'SW238_NOSUCH')
  check(e.is_a?(SmartWire::Error) && e.message.include?('SW238_NOSUCH') && e.message.include?('does not exist'),
        "wrong database: the server reason is shown (#{e&.message})")
  e, = try.call(password: "#{password}-wrong")
  check(e.is_a?(SmartWire::Error) && e.message.include?('Password authentication failed'),
        "wrong password: the server reason is shown (#{e&.message})")
  [0, 3].each do |lvl|
    e, = try.call(security_level: lvl)
    check(e.nil?, "security_level #{lvl}: connects (#{e&.message})")
  end
end

if $failures.zero?
  puts 'ALL PASS connect_238_e2e'
else
  puts "#{$failures} FAILURE(S)"
  exit 1
end
