#!/usr/bin/env ruby
# Live E2E against both appliance generations: connect+auth, typed
# real-table decode (dbos), NULL, injection-safe params, external tables.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

fail = false
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" ruby live_e2e.rb
hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
if hosts.empty?
  puts 'set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances'
  exit 2
end
hosts.each do |host|
  begin
    c = SmartWire::Client.connect(host: host, database: 'DEVELOPMENT',
                                user: 'admin', password: 'password')
    begin c.do('DROP TABLE ruby_e2e_t') rescue SmartWire::Error; end
    c.do('CREATE TABLE ruby_e2e_t (i1 byteint, i8 bigint, f8 double precision, ' \
         'num numeric(12,3), big numeric(30,5), b bool, d date, t time, ts timestamp, ' \
         'ch char(6), vc varchar(20), nvc nvarchar(20), nul int)')
    n = c.do("INSERT INTO ruby_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, " \
             "1234567890123456789.98765, true, '2026-07-22', '13:45:06', " \
             "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)")
    raise "insert count #{n} != 1" unless n == 1

    res = c.query('SELECT * FROM ruby_e2e_t') or raise 'no result'
    r = res.rows[0]
    want = ['7', '9000000000', '2.25', '1234.567', '1234567890123456789.98765',
            'true', '2026-07-22', '13:45:06', '2026-07-22 13:45:06.5',
            'ab    ', 'café €', '数据 €']
    want.each_with_index do |w, i|
      got = r[i] || '<null>'
      raise "col#{i + 1}: want [#{w}] got [#{got}]" unless got == w
    end
    raise 'col13 expected NULL' unless r[12].nil?

    # injection-safe params
    p = c.query_params('SELECT ?::varchar(40) AS a, ?::int AS b',
                       ["o'brien; DROP TABLE x--", 2026])
    raise "param str: #{p.rows[0][0]}" unless p.rows[0][0] == "o'brien; DROP TABLE x--"
    raise 'param int' unless p.rows[0][1] == '2026'

    # external tables round-trip
    f = "/tmp/ruby_exttab_#{host.tr('.', '_')}.dat"
    File.delete(f) if File.exist?(f)
    c.do("CREATE EXTERNAL TABLE '#{f}' USING (REMOTESOURCE 'odbc' DELIMITER '|' " \
         "ENCODING 'internal') AS SELECT i8, nvc FROM ruby_e2e_t")
    begin c.do('DROP TABLE ruby_e2e_dst') rescue SmartWire::Error; end
    c.do('CREATE TABLE ruby_e2e_dst (i8 bigint, nvc nvarchar(20))')
    c.do("INSERT INTO ruby_e2e_dst SELECT * FROM EXTERNAL '#{f}' " \
         "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')")
    back = c.query('SELECT i8, nvc FROM ruby_e2e_dst')
    raise "exttab: #{back.rows[0].inspect}" \
      unless back.rows[0][0] == '9000000000' && back.rows[0][1] == '数据 €'
    File.delete(f)

    c.do('DROP TABLE ruby_e2e_t')
    c.do('DROP TABLE ruby_e2e_dst')
    c.close
    puts "[#{host}] [OK]"
  rescue StandardError => e
    puts "[#{host}] [FAIL] #{e.message}"
    fail = true
  end
end
exit(fail ? 1 : 0)
