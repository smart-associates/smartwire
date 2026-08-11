#!/usr/bin/env ruby
# Live TLS: security_level 2 (prefer) and 3 (require) on both generations.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
fail = false
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" ruby tls_e2e.rb
hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
if hosts.empty?
  puts 'set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances'
  exit 2
end
hosts.each do |host|
  [2, 3].each do |lvl|
    begin
      c = SmartWire::Client.connect(host: host, database: 'DEVELOPMENT',
                                  user: 'admin', password: 'password',
                                  security_level: lvl)
      r = c.query('SELECT 1')
      c.close
      puts "[#{host}] security_level=#{lvl} -> SELECT 1 = #{r.rows[0][0]}"
    rescue StandardError => e
      puts "[#{host}] security_level=#{lvl} -> [FAIL] #{e.message}"
      fail = true
    end
  end
end
exit(fail ? 1 : 0)
