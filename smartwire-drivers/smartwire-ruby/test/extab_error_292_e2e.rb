#!/usr/bin/env ruby
# Live #292: a failed local-file load keeps the session. Short statements
# only. It creates the table SW292_T in the test database and drops it at the
# end. Cases: missing (a file that does not exist; run it on NPS 7.2 too),
# refused (local_data_dir refuses the path), good (a real file loads after a
# failure on the same session).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_292_CASES=missing,refused,good ruby extab_error_292_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'timeout'
require 'tmpdir'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV.fetch('SMARTWIRE_TEST_DB', 'SWTEST')
cases = ENV.fetch('SMARTWIRE_TEST_292_CASES', 'missing,refused,good').split(',').map(&:strip)
if hosts.empty? || user.nil? || password.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD'
  exit 2
end

$failures = 0
def check(cond, msg)
  puts "  #{cond ? 'ok  ' : 'FAIL'} #{msg}"
  $failures += 1 unless cond
end

def outcome
  [:ok, Timeout.timeout(60) { yield }]
rescue SmartWire::Error, Timeout::Error => e
  [:err, e]
end

def load_sql(path, logdir)
  "INSERT INTO SW292_T SELECT * FROM EXTERNAL '#{path}' (a INTEGER) USING " \
    "(REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '#{logdir}')"
end

hosts.each_with_index do |host, hi|
  puts "== host #{hi + 1}"
  Dir.mktmpdir('rb292_') do |dir|
    opts = { host: host, database: db, user: user, password: password, connect_timeout: 20 }
    c = SmartWire::Client.connect(**opts)
    begin
      c.query('drop table SW292_T') rescue nil
      c.query('create table SW292_T (a int)')
      if cases.include?('missing')
        k, e = outcome { c.query(load_sql(File.join(dir, 'nofile.csv'), dir)) }
        check(k == :err && e.message.include?('external table load failed') && e.message.include?('server:'),
              "missing: local reason and server text, got #{k} #{e.class}: #{e.message[0, 160].gsub(dir, '<dir>')}")
        k, r = outcome { c.query('select 1') }
        check(k == :ok && r.rows == [['1']], "missing: the same session runs the next query, got #{k} #{r.class}")
      end
      if cases.include?('refused')
        c2 = SmartWire::Client.connect(**opts, local_data_dir: dir)
        k, e = outcome { c2.query(load_sql('/etc/hostname', dir)) }
        check(k == :err && e.message.include?('local_data_dir') && e.message.include?('server:'),
              "refused: local reason and server text, got #{k} #{e.class}")
        k, r = outcome { c2.query('select 1') }
        check(k == :ok && r.rows == [['1']], "refused: the same session runs the next query, got #{k} #{r.class}")
        c2.close
      end
      if cases.include?('good')
        file = File.join(dir, 'good.csv')
        File.write(file, "1\n2\n3\n")
        k, r = outcome { c.query(load_sql(file, dir)) }
        n = c.query('select count(*) from SW292_T').rows[0][0].to_i
        check(k == :ok && n == 3, "good: a real file loads on the same session after the failures, got #{k} count #{n}")
      end
    ensure
      c.query('drop table SW292_T') rescue nil
      c.close
    end
  end
end
puts $failures.zero? ? 'ALL PASS' : "#{$failures} FAILURE(S)"
exit($failures.zero? ? 0 : 1)
