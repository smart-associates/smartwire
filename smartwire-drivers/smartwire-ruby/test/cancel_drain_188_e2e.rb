#!/usr/bin/env ruby
# Live #188: a timeout and Client#cancel during a running NZPLSQL loop
# procedure. The driver must cancel and drain, not close; the next statement
# then returns its own answer. Light load only: the procedure only counts
# (no table data). It creates one procedure with the prefix SWRB188_ and
# drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. [SMARTWIRE_TEST_SPIN=200000] [SMARTWIRE_TEST_SECURITY_LEVEL=3] ruby cancel_drain_188_e2e.rb
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'timeout'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV.fetch('SMARTWIRE_TEST_DB', 'SWTEST')
spin = Integer(ENV.fetch('SMARTWIRE_TEST_SPIN', '200000'))
level = Integer(ENV.fetch('SMARTWIRE_TEST_SECURITY_LEVEL', '0'))
if hosts.empty? || user.nil? || password.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD'
  exit 2
end

PROC = <<~SQL
  CREATE OR REPLACE PROCEDURE SWRB188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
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
CANCEL_TEXTS = ['Query was cancelled', 'Current transaction block is aborted'].freeze

passed = failed = 0
check = lambda do |ok, label|
  if ok then passed += 1; puts "  ok #{label}"
  else failed += 1; puts "  FAIL #{label}"
  end
end
mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

hosts.each_with_index do |host, i|
  puts "host #{i + 1}:"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password,
                                security_level: level)
  c.query(PROC)
  begin
    t0 = mono.call
    c.query("CALL SWRB188_SPIN(#{spin})")
    puts "  uncancelled CALL took #{(mono.call - t0).round(1)} s"

    t0 = mono.call
    err = begin; Timeout.timeout(1) { c.query("CALL SWRB188_SPIN(#{spin})") }; nil
    rescue Timeout::Error => e; e
    end
    check.call(err.is_a?(Timeout::Error), "timeout after 1 s raised Timeout::Error (#{(mono.call - t0).round(1)} s)")
    check.call(c.query('SELECT 42').rows == [['42']], 'after the timeout, SELECT 42 = 42 on the same connection')

    th = Thread.new { sleep 1; c.cancel }
    err = begin; c.query("CALL SWRB188_SPIN(#{spin})"); nil; rescue SmartWire::Error => e; e; end
    check.call(th.value == true, 'cancel() returned true')
    check.call(err && CANCEL_TEXTS.any? { |t| err.message.include?(t) },
               "cancel(): statement ended with the server error (#{err&.message.to_s.strip[0, 80]})")
    check.call(c.query('SELECT 42').rows == [['42']], 'after cancel(), SELECT 42 = 42')
  ensure
    c.query('DROP PROCEDURE SWRB188_SPIN(INTEGER)')
    left = c.query("SELECT objname FROM _v_object_data WHERE objname LIKE 'SWRB188%'").rows
    check.call(left.empty?, "cleanup: no SWRB188 objects left (#{left.size})")
    c.close
  end
end
puts "#{passed} passed, #{failed} failed"
exit(failed.zero? ? 0 : 1)
