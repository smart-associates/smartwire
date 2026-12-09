#!/usr/bin/env ruby
# Live #635: c.do of a multi-statement text gives the total row count.
# It creates the table SW635_RB_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby rowcount_total_635_e2e.rb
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
fails = 0
hosts.each_with_index do |h, i|
  c = SmartWire::Client.connect(host: h, database: db, user: user, password: password)
  begin
    c.do('DROP TABLE SW635_RB_T IF EXISTS')
    c.do('CREATE TABLE SW635_RB_T (id INT, v INT) DISTRIBUTE ON (id)')
    got = c.do('INSERT INTO SW635_RB_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; ' \
               'UPDATE SW635_RB_T SET v=9 WHERE id<3; SELECT 1')
    ddl = c.do('CREATE TABLE SW635_RB_T2 (a INT)')
    ok = got == 5 && ddl.zero?
    fails += 1 unless ok
    puts "#{ok ? 'ok  ' : 'FAIL'} host#{i + 1}: total #{got} (want 5), ddl #{ddl} (want 0)"
  ensure
    c.do('DROP TABLE SW635_RB_T2 IF EXISTS') rescue nil
    c.do('DROP TABLE SW635_RB_T IF EXISTS') rescue nil
    c.close rescue nil
  end
end
exit(fails.zero? ? 0 : 1)
