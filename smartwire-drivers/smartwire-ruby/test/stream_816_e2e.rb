#!/usr/bin/env ruby
# Live #816 / #817 for the Ruby driver. Light load: small SWTEST tables with
# the prefix T816B_, dropped at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   [SMARTWIRE_TEST_DB=SWTEST] [SMARTWIRE_TEST_BIG=1] ruby stream_816_e2e.rb
# SMARTWIRE_TEST_BIG=1 adds the 1M-row memory check and the timeout checks
# (run it on NPS 11.2 only). SMARTWIRE_TEST_MODE=stream|query with BIG reads
# the 1M rows once and prints VmHWM (one process per mode).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

hosts = ENV['SMARTWIRE_TEST_HOSTS'].to_s.split(',')
user = ENV['SMARTWIRE_TEST_USER']
password = ENV['SMARTWIRE_TEST_PASSWORD']
db = ENV.fetch('SMARTWIRE_TEST_DB', 'SWTEST')
big = ENV['SMARTWIRE_TEST_BIG'] == '1'
if hosts.empty? || user.nil? || password.nil?
  puts 'set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD'
  exit 2
end
$failures = 0
def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end
def hwm_mb = File.read('/proc/self/status')[/VmHWM:\s+(\d+)/, 1].to_i / 1024.0
MILLION = 'SELECT a.x * 1000 + b.x FROM T816B_N a CROSS JOIN T816B_N b'

hosts.each_with_index do |host, hi|
  tag = "host #{hi + 1}"
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  mode = ENV['SMARTWIRE_TEST_MODE']
  if mode
    n = 0
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if mode == 'stream'
      c.each_row(MILLION) { |_| n += 1 }
    else
      n = c.query(MILLION).rows.size
    end
    secs = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    puts "#{tag} mode=#{mode} rows=#{n} VmHWM=#{hwm_mb.round(1)} MB time=#{secs.round(1)} s"
    c.close
    next
  end
  begin
    %w[T816B_D T816B_N].each { |t| c.query("DROP TABLE #{t} IF EXISTS") }
    c.query('CREATE TABLE T816B_D (x INT) DISTRIBUTE ON RANDOM')
    c.query((0..9).map { |i| "INSERT INTO T816B_D VALUES (#{i})" }.join('; '))
    c.query('CREATE TABLE T816B_N AS SELECT a.x * 100 + b.x * 10 + d.x AS x FROM T816B_D a, T816B_D b, T816B_D d')

    # 1. break after 10 rows, then a new query.
    k = 0
    c.each_row('SELECT x FROM T816B_N ORDER BY x') { |_| break if (k += 1) == 10 }
    r = c.query('SELECT COUNT(*) FROM T816B_N')
    check(k == 10 && r.rows == [['1000']], "#{tag}: break then count: #{k} #{r&.rows.inspect}")
    puts "ok #{tag}: break after 10 rows, next query count = #{r.rows[0][0]}"

    # 2. RowStream: 10 x next, close, new query.
    s = c.each_row('SELECT x FROM T816B_N ORDER BY x')
    got = 10.times.map { s.next[0].to_i }
    s.close
    r = c.query('SELECT 7')
    check(got == (0..9).to_a && r.rows == [['7']], "#{tag}: RowStream close: #{got.inspect} #{r&.rows.inspect}")
    puts "ok #{tag}: RowStream next x10 then close, next query = 7"

    # 2b. A stopped RowStream: the next query drains it; then a RowStream
    # closed from another thread.
    s = c.each_row('SELECT x FROM T816B_N ORDER BY x')
    10.times { s.next }
    r = c.query('SELECT 9')
    e = begin; s.next; nil; rescue StopIteration, SmartWire::Error => x; x; end
    check(r.rows == [['9']] && e.is_a?(SmartWire::Error), "#{tag}: superseded: #{r&.rows.inspect} #{e.inspect}")
    s = c.each_row('SELECT x FROM T816B_N ORDER BY x')
    s.next
    e = Thread.new { begin; s.close; nil; rescue Exception => x; x; end }.value # rubocop:disable Lint/RescueException
    r = c.query('SELECT 6')
    check(e.nil? && r.rows == [['6']], "#{tag}: close from another thread: #{e.inspect} #{r&.rows.inspect}")
    puts "ok #{tag}: stopped RowStream drained by the next query; RowStream#close from another thread"

    # 3. Inside a transaction: break drains (no cancel); the transaction lives.
    c.query('BEGIN')
    c.query('INSERT INTO T816B_D VALUES (99)')
    k = 0
    c.each_row('SELECT x FROM T816B_N') { |_| break if (k += 1) == 10 }
    r = c.query('SELECT COUNT(*) FROM T816B_D WHERE x = 99')
    c.query('ROLLBACK')
    r2 = c.query('SELECT COUNT(*) FROM T816B_D WHERE x = 99')
    check(r.rows == [['1']] && r2.rows == [['0']], "#{tag}: tx: #{r.rows.inspect} #{r2.rows.inspect}")
    puts "ok #{tag}: break in a transaction: the transaction stays open (insert seen), ROLLBACK works"

    # 4. #817: SQLSTATE of a server error, text unchanged.
    e = begin; c.query('SELECT * FROM T816B_NOPE'); nil; rescue SmartWire::Error => x; x; end
    check(e&.sqlstate == '42P01' && e.message.include?('does not exist'), "#{tag}: 42P01: #{e&.sqlstate.inspect} #{e&.message}")
    puts "ok #{tag}: missing table gives sqlstate #{e&.sqlstate} with text: #{e&.message}"
    e = begin; c.query('SELECT 1/0'); nil; rescue SmartWire::Error => x; x; end
    check(e&.sqlstate == '22012', "#{tag}: 22012: #{e&.sqlstate.inspect} #{e&.message}")
    puts "ok #{tag}: divide by zero gives sqlstate #{e&.sqlstate} with text: #{e&.message}"

    if big
      # 5. Slow consumer, short timeout: every row.
      k = 0
      c.each_row('SELECT x FROM T816B_N', timeout: 1) { |_| k += 1; sleep 0.003 }
      check(k == 1000, "#{tag}: slow consumer read #{k}")
      puts "ok #{tag}: slow consumer (3 s of block time, timeout 1 s) read #{k} rows"
      # 6. A real server wait longer than the timeout: 57014, then usable.
      e = begin
        c.each_row('SELECT COUNT(*) FROM T816B_N a, T816B_N b, T816B_N d, T816B_D e', timeout: 0.5) { |_| nil }
        nil
      rescue SmartWire::Error => x
        x
      end
      r = c.query('SELECT 8')
      check(e.is_a?(SmartWire::QueryTimeoutError) && e.sqlstate == '57014' && r.rows == [['8']],
            "#{tag}: stall: #{e.inspect} #{r&.rows.inspect}")
      puts "ok #{tag}: server wait over the timeout gives #{e.class} #{e&.sqlstate}; next query = 8"
      # 7. 1M rows: count, streamed in this process.
      n = 0
      c.each_row(MILLION) { |_| n += 1 }
      check(n == 1_000_000, "#{tag}: 1M rows: #{n}")
      puts "ok #{tag}: 1M rows streamed, VmHWM so far #{hwm_mb.round(1)} MB"
    end
  ensure
    %w[T816B_D T816B_N].each { |t| (c.query("DROP TABLE #{t} IF EXISTS") rescue nil) } unless big && ENV['SMARTWIRE_TEST_KEEP']
    c.close
  end
end
puts($failures.zero? ? 'ALL OK' : "#{$failures} FAILED")
exit($failures.zero? ? 0 : 1)
