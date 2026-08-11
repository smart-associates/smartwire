#!/usr/bin/env ruby
# Live proof of external-table path containment (GH #5), both generations.
#
# Negative-paired: an allowed unload must still work, and a path outside the
# allowlist must be REFUSED with nothing written. The traversal and
# sibling-sharing-the-prefix cases are explicit, because a naive string-prefix
# check passes both.
#
#   SMARTWIRE_TEST_HOSTS="a,b" ruby test/exttab_contain_e2e.rb
$LOAD_PATH.unshift(File.join(__dir__, '..', 'lib'))
require 'smartwire'
require 'fileutils'

failures = 0
hosts = (ENV['SMARTWIRE_TEST_HOSTS'] || '').split(',')
if hosts.empty?
  puts 'set SMARTWIRE_TEST_HOSTS'
  exit 2
end

hosts.each do |host|
  tag = host.tr('.', '_')
  allowed = "/tmp/sw_allowed_#{Process.pid}_#{tag}"
  sibling = "#{allowed}evil"         # shares the prefix, is NOT inside
  FileUtils.mkdir_p([allowed, sibling])
  inside = File.join(allowed, 'unload.dat')

  c = SmartWire::Client.connect(host: host, database: 'DEVELOPMENT', user: 'admin',
                                password: 'password', local_data_dir: allowed)
  begin
    c.query('DROP TABLE rb_contain_t')
  rescue StandardError
    nil
  end
  c.query('CREATE TABLE rb_contain_t (i int, v varchar(10))')
  c.query("INSERT INTO rb_contain_t VALUES (1, 'a')")

  unload = lambda do |p|
    "CREATE EXTERNAL TABLE '#{p}' USING (REMOTESOURCE 'odbc' DELIMITER '|' " \
      'ENCODING \'internal\') AS SELECT i, v FROM rb_contain_t'
  end

  begin
    c.query(unload.call(inside))
    if File.exist?(inside) && File.size(inside) > 0
      puts "[#{host}] [OK] unload inside local_data_dir -> written normally"
    else
      puts "[#{host}] [FAIL] unload inside -> no data written"; failures += 1
    end
  rescue StandardError => e
    puts "[#{host}] [FAIL] unload inside -> #{e.message}"; failures += 1
  end

  [['outside local_data_dir', "/tmp/sw_escape_#{Process.pid}.dat"],
   ['sibling sharing the prefix', File.join(sibling, 'unload.dat')],
   ['..-traversal', File.join(allowed, '..', "sw_trav_#{Process.pid}.dat")]].each do |label, path|
    File.unlink(path) if File.exist?(path)
    begin
      c.query(unload.call(path))
      puts "[#{host}] [FAIL] #{label} -> the unload was ALLOWED"; failures += 1
    rescue SmartWire::Error => e
      if e.message.include?('outside the configured local_data_dir')
        if File.exist?(path)
          puts "[#{host}] [FAIL] #{label} -> refused but file created"; failures += 1
        else
          puts "[#{host}] [OK] #{label} -> refused, nothing written"
        end
      else
        puts "[#{host}] [FAIL] #{label} -> wrong error: #{e.message}"; failures += 1
      end
    end
  end

  # the connection must still be in sync after refusals
  begin
    res = c.query('SELECT 1')
    if res.rows[0][0].to_s == '1'
      puts "[#{host}] [OK] connection still in sync after refusals"
    else
      puts "[#{host}] [FAIL] connection desynced"; failures += 1
    end
  rescue StandardError => e
    puts "[#{host}] [FAIL] connection unusable after refusals -> #{e.message}"; failures += 1
  end

  begin
    c.query('DROP TABLE rb_contain_t')
  rescue StandardError
    nil
  end
  c.close
  FileUtils.rm_rf([allowed, sibling])
end

puts(failures.zero? ? "\nall checks passed" : "\n#{failures} CHECK(S) FAILED")
exit(failures.zero? ? 0 : 1)
