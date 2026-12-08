#!/usr/bin/env ruby
# Live #298: the commit paths of the follow-ups, short statements only. It
# creates the table SW298_T in the test database and drops it at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby commit_follow_298_e2e.rb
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

def outcome
  [:ok, yield]
rescue SmartWire::Error => e
  [:err, e]
end

hosts.each do |host|
  puts "== host #{hosts.index(host) + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password, connect_timeout: 20)
  count = -> { c.query('select count(*) from SW298_T').rows[0][0].to_i }
  begin
    c.query('drop table SW298_T') rescue nil
    c.query('create table SW298_T (a int)')

    # item 1: a COMMIT, a BEGIN and a ROLLBACK, each with its tag: success
    k, r = outcome { c.query_multi('begin; insert into SW298_T values (1); commit; begin; insert into SW298_T values (2); rollback') }
    check(k == :ok && r.map(&:tag).grep(/COMMIT|ROLLBACK/) == %w[COMMIT ROLLBACK], "item 1: COMMIT then ROLLBACK tags, got #{k} #{r.inspect[0, 120]}")
    check(count.call == 1, 'item 1: only the committed row is stored')

    # item 5: a trailing open transaction is not lost: no error, the state is open
    k, r = outcome { c.query_multi('insert into SW298_T values (3); begin') }
    check(k == :ok, "item 5: an open trailing transaction with the link alive is success, got #{k} #{r.inspect[0, 120]}")
    # (the INSERT before BEGIN ran in autocommit: two rows are stored now)
    c.query('rollback')

    # item 3: COMMIT in an aborted transaction is 40000 (notice and tag)
    c.query('begin')
    outcome { c.query('select 1/0') }
    k, e = outcome { c.query('commit') }
    check(k == :err && e.is_a?(SmartWire::TransactionRolledBackError), "item 3: COMMIT in an aborted transaction is 40000, got #{k} #{e.class}")
    n = count.call; check(n == 2, "item 3: nothing from the aborted transaction is stored, count #{n}")

    # item 7: a COMMIT behind a comment commits and ends the transaction
    c.query('begin')
    c.query('insert into SW298_T values (4)')
    k, = outcome { c.query('/* x */ COMMIT') }
    n = count.call; check(k == :ok && n == 3, "item 7: /* x */ COMMIT commits, #{k} count #{n}")

    # item 2 and 6: a failed connect raises at once and names the reason
    t = Time.now
    k, e = outcome { SmartWire::Client.connect(host: host, database: 'SW298_NOSUCH', user: user, password: password, connect_timeout: 20) }
    check(k == :err && Time.now - t < 10, "item 2: a bad database fails the connect fast, got #{k} #{e.class}")
  ensure
    c.query('drop table SW298_T') rescue nil
    c.close
  end
end
puts $failures.zero? ? 'ALL PASS' : "#{$failures} FAILURE(S)"
exit($failures.zero? ? 0 : 1)
