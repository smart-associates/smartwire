#!/usr/bin/env ruby
# Live #1000: valid UTF-8 data still reads unchanged after the strict UTF-8
# check of NCHAR, NVARCHAR and text rows. Table I1000_N (dropped at the end).
# Both servers refuse to store invalid UTF-8 in NVARCHAR, so the invalid
# path is proven offline (utf8_check_1000_test.rb). Small statements only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby utf8_check_1000_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV['SMARTWIRE_TEST_DB']
if hosts.empty? || user.nil? || password.nil? || db.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB'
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

EURO = '€uro Š ž œ Ÿ'
CAFE = 'café ż €'

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  c = SmartWire::Client.connect(host: host, user: user, password: password, database: db)
  begin
    c.query('DROP TABLE I1000_N IF EXISTS')
    c.query('CREATE TABLE I1000_N (ID INT, N NVARCHAR(20), NC NCHAR(12))')
    c.query("INSERT INTO I1000_N VALUES (1, '#{EURO}', '#{EURO}')")
    c.query("INSERT INTO I1000_N VALUES (2, '#{CAFE}', '#{CAFE}')")
    rows = c.query('SELECT N, NC FROM I1000_N ORDER BY ID').rows
    check(rows == [[EURO, EURO], [CAFE, CAFE.ljust(12)]], "NVARCHAR and NCHAR read unchanged: #{rows.inspect}")
    t = c.query("SELECT '#{EURO}' AS A, '#{CAFE}' AS B").rows[0]
    check(t == [EURO, CAFE], "text row (no FROM) reads unchanged: #{t.inspect}")
    got = []
    c.each_row('SELECT N FROM I1000_N ORDER BY ID') { |r| got << r[0] }
    check(got == [EURO, CAFE], "each_row reads unchanged: #{got.inspect}")
  rescue SmartWire::Error => e
    check(false, "#{e.class}: #{e.message}")
  ensure
    begin
      c.query('DROP TABLE I1000_N IF EXISTS')
    rescue SmartWire::Error => e
      check(false, "drop: #{e.message}")
    end
    c.close
  end
end
puts($failures.zero? ? 'LIVE OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
