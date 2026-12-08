#!/usr/bin/env ruby
# Live #252, #282, #271 and #273 against real appliances. Short statements
# only. It creates the table SW252_RB_T in the test database and drops it at
# the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby commit_handshake_252_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'timeout'
require 'tmpdir'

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
rescue StandardError, Timeout::Error => e
  [:err, e]
end

def state(e) = e.respond_to?(:sqlstate) ? e.sqlstate : nil

def count(c) = c.query('select count(*) from SW252_RB_T').rows[0][0].to_i

# Make the driver forget that the transaction failed, so that the COMMIT
# reaches the server (a server-side abort that the driver did not see).
def hide_failure(c) = c.instance_variable_set(:@tx_failed, false)

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  conn = ->(**o) { SmartWire::Client.connect(host: host, user: user, password: password, database: db, **o) }
  c = conn.call(connect_timeout: 15)
  c2 = conn.call
  begin
    outcome { c.query('drop table SW252_RB_T') }
    c.query('create table SW252_RB_T (a int)')

    # #282: the real notice. NPS answers the COMMIT of an aborted
    # transaction with the notice and the tag COMMIT.
    c.query('begin')
    c.query('insert into SW252_RB_T values (1)')
    k, = outcome { c.query('select * from SW252_RB_NOSUCH') }
    check(k == :err, '#282 the failing statement raises')
    hide_failure(c)
    k, e = outcome { c.query('commit') }
    check(k == :err && state(e) == '40000' && e.message =~ /COMMIT ignored/i,
          "#282 COMMIT in an aborted transaction raises 40000 with the notice (#{e.inspect})")
    check(!c.instance_variable_get(:@in_tx), '#282 the transaction state is not open after the 40000')
    check(count(c) == 0 && count(c2) == 0, '#282 the row is not stored (both sessions)')

    # #282: COMMIT as the 2nd statement of a text.
    c.query('begin')
    c.query('insert into SW252_RB_T values (2)')
    outcome { c.query('select * from SW252_RB_NOSUCH') }
    hide_failure(c)
    k, e = outcome { c.query_multi('select 1 as a; commit') }
    check(k == :err && state(e) == '40000', "#282 COMMIT as the 2nd statement raises 40000 (#{e.inspect})")
    check(count(c) == 0, '#282 the row of the 2nd case is not stored')
    k, r = outcome { c.query('select 42 as a') }
    check(k == :ok && r.rows == [['42']], "#282 the session is usable after the 40000 (#{r.inspect})")

    # #252: a good COMMIT still passes, also in a text; no false 40000.
    c.query('begin')
    c.query('insert into SW252_RB_T values (3)')
    k, e = outcome { c.query('commit') }
    check(k == :ok, "#252 a good COMMIT passes (#{e.inspect})")
    k, e = outcome { c.query_multi('begin; insert into SW252_RB_T values (4); commit work') }
    check(k == :ok && e.size == 3, "#252 a good COMMIT WORK in a text passes (#{e.inspect})")
    check(count(c2) == 2, '#252 rows 3 and 4 are committed (second session)')
    # NPS nests comments: this text is a ROLLBACK. The driver must not read
    # the COMMIT in the comment.
    c.query('begin')
    c.query('insert into SW252_RB_T values (5)')
    k, e = outcome { c.query_multi('/* a /* b */ commit; */ rollback') }
    check(k == :ok && e.size == 1 && e[0].tag == 'ROLLBACK', "#252 a COMMIT in a nested comment is no COMMIT (#{e.inspect})")
    k, e = outcome { c.query_multi("select 'x; commit' as a; rollback") }
    check(k == :ok && e.size == 2, "#252 a COMMIT in a literal is no COMMIT (#{e.inspect})")
    check(count(c) == 2, '#252 row 5 is rolled back')
    k, e = outcome { c.query('end') }
    check(k == :err && state(e).nil? && e.message.include?('found "END"'), "#252 NPS refuses END as a syntax error (#{e.inspect})")

    # #271: a refused unload, then the next statement reports its own result.
    Dir.mktmpdir('sw252') do |dir|
      cx = conn.call(local_data_dir: dir)
      outside = "/tmp/sw252_rb_outside_#{Process.pid}.dat"
      k, e = outcome do
        cx.query("CREATE EXTERNAL TABLE '#{outside}' USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT 1 AS a")
      end
      check(k == :err && e.message.include?('outside the configured local_data_dir'),
            "#271 the unload outside local_data_dir is refused (#{e.inspect})")
      check(!File.exist?(outside), '#271 nothing is written outside local_data_dir')
      k, e = outcome { cx.do('insert into SW252_RB_T values (6)') }
      check(k == :ok && e == 1, "#271 the next statement reports its own result (#{e.inspect})")
      cx.close
    end

    # #271: the handshake deadline does not break a real login (TLS too).
    [0, 2, 3].each do |lvl|
      k, e = outcome { conn.call(security_level: lvl, connect_timeout: 10).close }
      check(k == :ok, "#271 connect with connect_timeout 10 at security_level #{lvl} (#{k == :ok ? 'connected' : e.inspect})")
    end

    # #273: a wrong database name gives the server reason.
    k, e = outcome { SmartWire::Client.connect(host: host, user: user, password: password, database: 'SW252_NOSUCH_DB') }
    check(k == :err && e.message.include?('Database "SW252_NOSUCH_DB" does not exist'),
          "#273 a wrong database gives the server reason (#{e.message})")
    k, e = outcome { SmartWire::Client.connect(host: host, user: user, password: 'wrong-password', database: db) }
    check(k == :err && e.message =~ /password authentication failed/i, "#273 a wrong password gives the server reason (#{e.message})")
  ensure
    outcome { c.query('rollback') }
    outcome { c.query('drop table SW252_RB_T') }
    c.close
    c2.close
  end
end

if $failures.zero?
  puts 'ALL PASS commit_handshake_252_e2e'
else
  puts "#{$failures} FAILURE(S)"
  exit 1
end
