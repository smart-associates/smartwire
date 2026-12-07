#!/usr/bin/env ruby
# Live #134 phase 2: forward-secrecy warning and require_forward_secrecy.
# For each host: connect at security_level 3 without the option (count the
# warnings, run SELECT 1), then with require_forward_secrecy: true. A host
# that gave the warning must refuse with the option; a host without the
# warning must connect with the option. Light queries only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. [SMARTWIRE_TEST_EXPECT="nofs,fs"] ruby forward_secrecy_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'stringio'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV.fetch('SMARTWIRE_TEST_DB', 'SYSTEM')
expect = ENV['SMARTWIRE_TEST_EXPECT'].to_s.split(',')
if hosts.empty? || user.nil? || password.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD'
  exit 2
end

def capture_stderr
  old = $stderr
  $stderr = StringIO.new
  yield
  $stderr.string
ensure
  $stderr = old
end

failed = 0
hosts.each_with_index do |host, i|
  value = nil
  log = capture_stderr do
    c = SmartWire::Client.connect(host: host, database: db, user: user, password: password,
                                  security_level: 3)
    value = c.query('SELECT 1').rows[0][0]
    c.close
  end
  warnings = log.scan('TLS session without forward secrecy').size
  fs = warnings.zero?
  puts "host #{i + 1}: default -> SELECT 1 = #{value}, forward-secrecy warnings = #{warnings}"
  failed += 1 unless value.to_s == '1' && warnings <= 1
  if expect[i] && expect[i] != (fs ? 'fs' : 'nofs')
    puts "host #{i + 1}: [FAIL] expected #{expect[i]}"
    failed += 1
  end

  begin
    c = SmartWire::Client.connect(host: host, database: db, user: user, password: password,
                                  security_level: 3, require_forward_secrecy: true)
    v = c.query('SELECT 1').rows[0][0]
    c.close
    puts "host #{i + 1}: require_forward_secrecy -> connected, SELECT 1 = #{v}"
    failed += 1 unless fs
  rescue SmartWire::Error => e
    puts "host #{i + 1}: require_forward_secrecy -> refused: #{e.message}"
    failed += 1 if fs || !e.message.include?('forward secrecy')
  end
end
puts(failed.zero? ? 'PASS' : "FAIL (#{failed})")
exit(failed.zero? ? 0 : 1)
