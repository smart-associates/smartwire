#!/usr/bin/env ruby
# Live test for #488, #466 and #450: SET DATESTYLE is refused and a date
# keeps the ISO text; two unloads (a relative and an absolute name) give the
# rows once; tcp_keepalive 'no' connects. Creates only SW466_RB and drops it.
# Env: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
# SMARTWIRE_TEST_DB (default SWTEST).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'tmpdir'

hosts = (ENV['SMARTWIRE_TEST_HOSTS'] || '').split(',')
if hosts.empty?
  puts 'set SMARTWIRE_TEST_HOSTS'
  exit 2
end
fails = 0
check = lambda do |label, ok, what|
  puts "#{ok ? 'ok  ' : 'FAIL'} #{label} #{what}"
  fails += 1 unless ok
end
hosts.each_with_index do |host, i|
  label = "host#{i + 1}"
  Dir.mktmpdir do |dir|
    c = SmartWire::Client.connect(host: host, database: ENV.fetch('SMARTWIRE_TEST_DB', 'SWTEST'),
                                  user: ENV['SMARTWIRE_TEST_USER'], password: ENV['SMARTWIRE_TEST_PASSWORD'],
                                  local_data_dir: dir, tcp_keepalive: 'no')
    begin
      c.query("SET DATESTYLE TO 'GERMAN'")
      check.call(label, false, 'SET DATESTYLE refused')
    rescue SmartWire::Error => e
      check.call(label, e.message.include?('#488'), 'SET DATESTYLE refused')
    end
    d = c.query("SELECT DATE '2024-03-04'").rows[0][0]
    check.call(label, d == '2024-03-04', "date text after the refusal #{d.inspect}")
    begin
      c.query('DROP TABLE SW466_RB')
    rescue SmartWire::Error
      nil
    end
    c.query('CREATE TABLE SW466_RB (i int, v varchar(20))')
    begin
      ["1,'a'", '2,NULL', "3,'c,d'"].each { |r| c.query("INSERT INTO SW466_RB VALUES (#{r})") }
      ['rel.txt', File.join(dir, 'abs.txt')].each do |name|
        2.times do
          c.query("CREATE EXTERNAL TABLE '#{name}' USING (REMOTESOURCE 'odbc' DELIMITER '|' " \
                  "NULLVALUE 'NULL') AS SELECT * FROM SW466_RB")
        end
        path = File.join(dir, File.basename(name))
        n = File.exist?(path) ? File.readlines(path).size : -1
        check.call(label, n == 3, "two unloads to #{File.basename(name)}: lines=#{n}")
      end
    ensure
      c.query('DROP TABLE SW466_RB')
      c.close
    end
  end
end
exit(fails.zero? ? 0 : 1)
