#!/usr/bin/env ruby
# Live #716: statement 3 of a text fails. The error names it and says whether
# statements 1-2 are committed (autocommit) or not (transaction). A second
# session counts the rows. NPS rejects multi-row VALUES: one INSERT each.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   [SMARTWIRE_TEST_DB=SWTEST] ruby batch_counts_716_e2e.rb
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

SQL = "insert into SW716_ruby values ('a'); insert into SW716_ruby values ('b'); " \
      "insert into SW716_ruby values ('toolong'); insert into SW716_ruby values ('d')"
hosts.each_with_index do |host, i|
  puts "== host #{i + 1}"
  a = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  b = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  begin
    begin
      a.query('drop table SW716_ruby')
    rescue SmartWire::Error
      nil
    end
    a.query('create table SW716_ruby (s varchar(3))')
    cnt = -> { b.query('select count(*) c from SW716_ruby').rows[0][0].to_i }
    [false, true].each do |tx|
      a.query('truncate table SW716_ruby')
      a.query('begin') if tx
      e = begin
        a.query_multi(SQL)
        nil
      rescue SmartWire::Error => x
        x
      end
      m = e&.message.to_s
      puts "  message: #{m}"
      check(e && e.results&.size == 2, 'two results kept')
      check(m.include?('statement 3 failed') && m.include?('(2 rows)'), 'message names statement 3 and 2 rows')
      if tx
        check(m.include?('not committed') && cnt.call.zero?, 'transaction: not committed, 0 visible')
        a.query('rollback')
      else
        check(m.include?('are committed') && cnt.call == 2, 'autocommit: committed, 2 visible')
      end
    end
  ensure
    begin
      a.query('rollback')
    rescue SmartWire::Error
      nil
    end
    begin
      a.query('drop table SW716_ruby')
    rescue SmartWire::Error
      nil
    end
    a.close
    b.close
  end
end
exit($failures.zero? ? 0 : 1)
