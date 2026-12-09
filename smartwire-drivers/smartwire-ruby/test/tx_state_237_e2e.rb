#!/usr/bin/env ruby
# Live #237: transaction state, empty SQL and multi-statement SQL against a
# real appliance. Short statements only. It creates the table SW237_RB_T and
# the procedure SW237_RB_SPIN in the test database and drops them at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby tx_state_237_e2e.rb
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

SPIN = <<~SQL
  CREATE OR REPLACE PROCEDURE SW237_RB_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
  BEGIN_PROC
  DECLARE
    n ALIAS FOR $1;
    i INTEGER;
  BEGIN
    i := 0;
    WHILE i < n LOOP
      i := i + 1;
    END LOOP;
    RETURN i;
  END;
  END_PROC
SQL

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

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  conn = -> { SmartWire::Client.connect(host: host, user: user, password: password, database: db) }
  c = conn.call
  c2 = conn.call
  begin
    outcome { c.query('drop table SW237_RB_T') }
    c.query('create table SW237_RB_T (a int, b varchar(5))')

    # 1. The issue's steps: the row is not stored, and nothing reads as success.
    c.query('begin')
    k, = outcome { c.query('select * from SW237_RB_NOSUCH') }
    check(k == :err, 'select of a missing table raises')
    k, e = outcome { c.query("insert into SW237_RB_T values (1,'a')") }
    check(k == :err && state(e) == '25P02', "INSERT after the error raises 25P02 (#{e.inspect})")
    k, e = outcome { c.query('select 99 as a') }
    check(k == :err && state(e) == '25P02', "SELECT after the error raises 25P02 (#{e.inspect})")
    k, e = outcome { c.query('commit') }
    check(k == :err && state(e) == '40000', "COMMIT raises 40000 (#{e.inspect})")
    check(c.query('select count(*) from SW237_RB_T').rows == [['0']], 'same session: the table is empty')
    check(c2.query('select count(*) from SW237_RB_T').rows == [['0']], 'second session: the table is empty')

    # 2. A good transaction still commits (no false failure).
    c.query('begin')
    c.query("insert into SW237_RB_T values (2,'b')")
    k, e = outcome { c.query('commit') }
    check(k == :ok, "a good COMMIT passes (#{e.inspect})")
    check(c2.query('select count(*) from SW237_RB_T').rows == [['1']], 'second session sees the committed row')
    c.query('begin')
    outcome { c.query('select 1/0') }
    k, e = outcome { c.query('rollback') }
    check(k == :ok, "ROLLBACK of a failed transaction passes (#{e.inspect})")
    check(c.query('select 5 as a').rows == [['5']], 'after ROLLBACK the session works')

    # 3. Empty SQL is refused and the connection stays in step.
    k, e = outcome { c.query('') }
    check(k == :err && e.message.include?('empty SQL'), "empty SQL raises (#{e.inspect})")
    k, e = outcome { c.query("  \n ") }
    check(k == :err && e.message.include?('empty SQL'), "blank SQL raises (#{e.inspect})")
    check(c.query('select 1 as a').rows == [['1']], 'select 1 after the empty SQL gives 1')
    check(c.query('select 2 as a').rows == [['2']], 'select 2 gives 2')
    k, r = outcome { c.query('-- only a comment') }
    check(k == :ok && r.nil?, "comment-only SQL gives nil (#{r.inspect})")
    check(c.query('select 3 as a').rows == [['3']], 'select 3 gives 3')

    # 4. Multi-statement SQL.
    rs = c.query_multi('select 1 as a; select 2 as b')
    check(rs.map { |x| [x.columns.map(&:name), x.rows] } == [[['A'], [['1']]], [['B'], [['2']]]],
          "query_multi gives both results in order (#{rs.map(&:rows).inspect})")
    k, e = outcome { c.query('select 1 as a; select 2 as b') }
    check(k == :err && e.results&.map(&:rows) == [[['1']], [['2']]], 'query with two row sets raises with both results (#487)')
    rs = c.query_multi("insert into SW237_RB_T values (3,'c'); select count(*) from SW237_RB_T")
    check(rs.size == 2 && rs[0].update_count == 1 && rs[1].rows == [['2']],
          "query_multi: INSERT count 1, then the count 2 (#{rs.map(&:tag).inspect})")
    k, e = outcome { c.query_multi('select 1 as a; select 1/0; select 3 as c') }
    check(k == :err && e.message.include?('Divide by 0') && e.results&.size == 1 && e.results[0].rows == [['1']],
          "a middle error raises with the earlier result (#{e.inspect})")
    check(c.query('select 4 as a').rows == [['4']], 'the connection stays in step')

    # 5. A timeout cancels a statement inside a transaction: the transaction
    # is failed, and nothing reads as committed (#188 drain, no close).
    c.query(SPIN)
    c.query('begin')
    c.query("insert into SW237_RB_T values (9,'z')")
    k, e = outcome { Timeout.timeout(1) { c.query('call SW237_RB_SPIN(100000)') } }
    check(k == :err && e.is_a?(Timeout::Error), "the timeout reaches the caller (#{e.inspect})")
    k, e = outcome { c.query('select 7 as a') }
    check(k == :err && state(e) == '25P02', "after the cancel the next statement raises 25P02 (#{e.inspect})")
    k, e = outcome { c.query('commit') }
    check(k == :err && state(e) == '40000', "COMMIT after the cancel raises 40000 (#{e.inspect})")
    check(c2.query('select count(*) from SW237_RB_T where a = 9').rows == [['0']], 'the cancelled transaction stored nothing')
    check(c.query('select 8 as a').rows == [['8']], 'the session works after the refused COMMIT')
  ensure
    outcome { c.query('drop table SW237_RB_T') }
    outcome { c.query('drop procedure SW237_RB_SPIN(INTEGER)') }
    c.close
    c2.close
  end
end

if $failures.zero?
  puts 'ALL PASS tx_state_237_e2e'
else
  puts "#{$failures} FAILURE(S)"
  exit 1
end
