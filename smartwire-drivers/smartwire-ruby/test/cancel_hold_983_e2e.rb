#!/usr/bin/env ruby
# Live #983: docs/session-settings.md 9.10.1 on a real appliance.
# WARNING: give only NPS 11.2 hosts. NPS 7.2 gets no cancel or timeout test.
# A  In a transaction, Client#cancel comes while the reader takes rows that
#    have arrived. The driver holds the cancel, the 'Z' voids it, and the
#    transaction stays usable (a cancel that reached the idle session would
#    abort it).
# B  Client#cancel with no statement does nothing and returns false.
# C  query_timeout on a statement that runs long: 57014, the transaction is
#    marked failed, ROLLBACK works, the connection stays usable.
# D  Client#cancel from another thread on a statement that runs long: the
#    statement ends with the server's cancel error; the connection stays usable.
# Table I983_H (dropped at the end).
#   SMARTWIRE_TEST_HOSTS="host112" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. ruby cancel_hold_983_e2e.rb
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
mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
LONG = 'SELECT COUNT(*) FROM I983_H A, I983_H B, I983_H C'

hosts.each_with_index do |host, n|
  puts "appliance #{n + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  version = c.catalog.server_version
  if version.first < 11
    puts "  skipped: NPS #{version.join('.')} gets no cancel or timeout test"
    c.close
    next
  end
  begin
    c.do('DROP TABLE I983_H') rescue nil
    c.do('CREATE TABLE I983_H (ID INTEGER) DISTRIBUTE ON (ID)')
    c.do('INSERT INTO I983_H VALUES (1)')
    11.times { c.do('INSERT INTO I983_H SELECT ID + (SELECT MAX(ID) FROM I983_H) FROM I983_H') } # 2048 rows

    # A
    c.begin_transaction
    c.do('INSERT INTO I983_H VALUES (0)')
    asked = nil
    rows = 0
    c.each_row('SELECT ID FROM I983_H ORDER BY ID LIMIT 40') do |_row|
      asked = c.cancel if asked.nil?
      rows += 1
    end
    check(asked == true && rows == 40, "A cancel() in the row block is held, and the stream gives every row (#{rows} rows)")
    sleep 0.7 # a cancel that went out would abort the transaction now
    r = (c.query('SELECT COUNT(*) FROM I983_H WHERE ID = 0').rows rescue $!)
    check(r == [['1']] && !c.transaction_failed?, "A the transaction is not aborted: the held cancel was void (#{r.inspect[0, 80]})")
    r = (c.commit rescue $!)
    check(!r.is_a?(Exception), "A COMMIT works (#{r.inspect[0, 80]})")
    check(c.query('SELECT COUNT(*) FROM I983_H WHERE ID = 0').rows == [['1']], 'A the row of the transaction is stored')

    # B
    check(c.cancel == false, 'B cancel() with no statement returns false')
    check(c.query('SELECT 1').rows == [['1']], 'B the next statement runs')

    # C
    c.begin_transaction
    c.query_timeout = 0.5
    t0 = mono.call
    e = (c.query(LONG) rescue $!)
    took = mono.call - t0
    c.query_timeout = 0
    check(e.is_a?(SmartWire::QueryTimeoutError) && e.sqlstate == '57014' && took < 15, "C query_timeout gives 57014 after #{took.round(2)} s (#{e.class})")
    check(!c.closed? && c.transaction_failed?, 'C the connection is open and the transaction is marked failed')
    e = (c.query('SELECT 1') rescue $!)
    check(e.is_a?(SmartWire::TransactionAbortedError), "C the next statement raises 25P02 (#{e.class})")
    c.rollback
    check(c.query('SELECT 1').rows == [['1']], 'C after ROLLBACK the connection works')

    # D
    t = Thread.new do
      sleep 0.5
      c.cancel
    end
    t0 = mono.call
    e = (c.query(LONG) rescue $!)
    took = mono.call - t0
    check(t.value == true, 'D cancel() from another thread returns true')
    # The server text differs: "Query was cancelled." or, measured on NPS
    # 11.2.1.10 for this statement, "Transaction rolled back by client".
    check(e.is_a?(SmartWire::Error) && !e.is_a?(SmartWire::ConnectionLostError) && took < 15,
          "D the statement ends with the server's cancel error after #{took.round(2)} s (#{e.class}: #{e.message.to_s.strip[0, 50]})")
    check(!c.closed? && c.query('SELECT 1').rows == [['1']], 'D the connection stays usable')
  ensure
    c.rollback rescue nil
    c.do('DROP TABLE I983_H') rescue nil
    c.close
  end
end

puts($failures.zero? ? 'ALL OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
