#!/usr/bin/env ruby
# Live #665: no-FROM BOOLEAN and VARBINARY equal the table path. Creates
# SW665_RB_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby text_row_types_665_e2e.rb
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
    c.do('DROP TABLE SW665_RB_T IF EXISTS')
    c.do('CREATE TABLE SW665_RB_T (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM')
    c.do("INSERT INTO SW665_RB_T VALUES (true, hex_to_binary('00ff')::varbinary(8))")
    t = c.query('SELECT b, vb FROM SW665_RB_T').rows.first
    n = c.query("SELECT true, hex_to_binary('00ff')::varbinary(8)").rows.first
    ok = t == n && n[0] == 'true' && n[1] == "\x00\xFF".b
    fails += 1 unless ok
    puts "#{ok ? 'ok  ' : 'FAIL'} host#{i + 1}: table=#{t.inspect} nofrom=#{n.inspect}"
  ensure
    c.do('DROP TABLE SW665_RB_T IF EXISTS') rescue nil
    c.close rescue nil
  end
end
exit(fails.zero? ? 0 : 1)
