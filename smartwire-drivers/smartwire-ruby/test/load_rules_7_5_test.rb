#!/usr/bin/env ruby
# frozen_string_literal: true

# Contract 7.5 rules 14, 16 and 18 for the Ruby bulk load (rule 8 and rule 19
# have tests in load_guard_b2_test.rb and parser_abort_b2_test.rb).
# 14 DRAIN TYPES: a die-style timeout (Timeout.timeout), then 'e', 'x', 'Z'.
# 16 DRAIN AFTER E: the frames E, e, Z and E, x (non-zero field), Z drain to
#    Z, and the connection stays usable. Before the fix the call hung.
# 18 FAILED LOAD IN CALLER TX: a load that the driver fails after the INSERT
#    may have run marks the open transaction failed: COMMIT throws, ROLLBACK
#    works.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'tmpdir'
require 'timeout'
require_relative 'fake_load_b2'

ENV['TMPDIR'] = Dir.mktmpdir('rb_75_')
at_exit { FileUtils.rm_rf(ENV['TMPDIR']) }
SmartWire::Client.drain_seconds = 4

def file_of(sql) = sql[/EXTERNAL '([^']*)'/, 1]

def stderr_quiet
  old = $stderr
  $stderr = StringIO.new
  yield
ensure
  $stderr = old
end

# ---- 16 drain after E ---------------------------------------------------------
Dir.mktmpdir('rb_75_log_') do |dir|
  [['e', ->(f) { f.log_frame(dir, 'R16', "log\n") }],
   ['x', ->(f) { 'x'.b + "\0\0\0\0".b + [7].pack('N') }]].each do |name, frame|
    fake = FakeLoad.new
    fake.insert_hook = lambda do |_sql, sock, f|
      sock.write(msg('E', "ERROR:  boom\n\0") + frame.call(f) + ready)
      true
    end
    c = connect_load(fake)
    k = nil
    within(20, "16 #{name}") do
      k, e = outcome { c.query('INSERT INTO T VALUES (1)') }
      check(k == :err && e.message.include?('boom'), "16: the server error reaches the caller after '#{name}' (#{e.inspect})")
    end
    k, r = outcome { c.query('select 7') }
    check(k == :ok && r.rows == [['7']] && !c.closed?, "16: the connection stays usable after E and '#{name}' (#{r.inspect})")
    c.close
    fake.close
  end
end
puts 'ok 16 the drain after E reads e and x'

# ---- 14 a die-style timeout, then e, x, Z -----------------------------------------
Dir.mktmpdir('rb_75_log14_') do |dir|
  fake = FakeLoad.new
  fake.insert_hook = lambda do |_sql, sock, f|
    sleep 1.0
    sock.write(f.log_frame(dir, 'R14', "log\n") + f.x_frame + msg('E', "ERROR:  Query was cancelled.\n\0") + ready)
    true
  end
  c = connect_load(fake)
  err = begin
    Timeout.timeout(0.4) { c.query('INSERT INTO T VALUES (1)') }
    nil
  rescue Exception => e # rubocop:disable Lint/RescueException
    e
  end
  check(err.is_a?(Timeout::Error), "14: the caller gets its Timeout::Error (#{err.inspect})")
  k, r = outcome { c.query('select 7') }
  check(k == :ok && r.rows == [['7']] && !c.closed?, "14: the connection stays usable (#{r.inspect})")
  c.close
  fake.close
end
puts 'ok 14 a die-style timeout drains e, x, Z'

# ---- 18 a failed load in the caller's transaction -----------------------------------
cases = {
  'count above the rows sent' => lambda { |sql, sock, f|
    f.read_file(sock, file_of(sql))
    sock.write(done('INSERT 0 9') + ready)
    true
  },
  'file never read' => lambda { |_sql, sock, _f|
    sock.write(done('INSERT 0 1') + ready)
    true
  },
  'log outside the work directory' => lambda { |sql, sock, f|
    f.read_file(sock, file_of(sql))
    sock.write(f.log_frame(Dir.tmpdir, 'OUT18', "log\n") + done('INSERT 0 1') + ready)
    true
  }
}
cases.each do |name, hook|
  fake = FakeLoad.new
  fake.insert_hook = hook
  c = connect_load(fake)
  c.query('begin')
  k, e = outcome { stderr_quiet { c.load_rows('icx_rb_75_18', [[1]], columns: ['a']) } }
  check(k == :err && e.is_a?(SmartWire::Error), "18 #{name}: the load fails (#{k} #{e.inspect})")
  check(c.transaction_failed?, "18 #{name}: the driver marked the transaction failed")
  k, e = outcome { c.query('commit') }
  check(k == :err && %w[25P02 40000].include?(e.sqlstate.to_s), "18 #{name}: COMMIT throws (#{k} #{e.inspect})")
  k, = outcome { c.rollback }
  check(k == :ok && !c.in_transaction?, "18 #{name}: ROLLBACK works")
  c.close
  fake.close
end
puts 'ok 18 a failed load marks the caller transaction failed'
