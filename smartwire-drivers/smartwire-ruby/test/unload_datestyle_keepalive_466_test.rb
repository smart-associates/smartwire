#!/usr/bin/env ruby
# Offline tests for #466 (an unload replaces the file; a relative name
# resolves against local_data_dir), #488 (SET DATESTYLE is refused before the
# send) and #450 (tcp_keepalive values). A loopback TCPServer plays the
# appliance.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'
require 'tmpdir'

$failures = 0

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

READY = "Z\xFF\xFF\xFF\xFF".b + [0].pack('N')

def unload(dir, path, payload, overwrite: true)
  server = TCPServer.new('127.0.0.1', 0)
  t = Thread.new do
    conn = server.accept
    conn.read(5)
    nil while conn.read(1) != "\0"
    conn.write("u\xFF\xFF\xFF\xFF".b + ("\0" * 26) + [path.bytesize + 1].pack('N') + path.b + "\0")
    conn.read(4)
    conn.write("U\xFF\xFF\xFF\xFF".b + ("\0" * 4) + [1, payload.bytesize].pack('N N') + payload + [3].pack('N'))
    conn.write(READY)
    conn.flush
    conn.read(1)
    conn.close
  end
  c = SmartWire::Client.send(:new)
  c.instance_variable_set(:@s, TCPSocket.new('127.0.0.1', server.addr[1]))
  c.instance_variable_set(:@host, 'fake.example')
  c.instance_variable_set(:@local_data_dir, dir)
  c.unload_overwrite = overwrite # #656: the #466 replace needs the option
  err = nil
  begin
    Timeout.timeout(10) { c.query('SELECT 1') }
  rescue SmartWire::Error, Timeout::Error => e
    err = e
  end
  t.join(5)
  err
ensure
  server&.close
end

# #466: two unloads give the rows once, with and without local_data_dir.
Dir.mktmpdir do |dir|
  [dir, nil].each do |root|
    target = File.join(dir, 'out.txt')
    File.binwrite(target, "OLD-ROW\n" * 5)
    2.times { |i| e = unload(root, target, "ROW\n"); check(e.nil?, "unload #{i} root=#{root.inspect}: #{e}") }
    check(File.binread(target) == "ROW\n", "root=#{root.inspect}: file #{File.binread(target).inspect}")
  end
  e = unload(dir, 'rel466.txt', "REL\n")
  check(e.nil?, "relative unload refused: #{e}")
  check(File.exist?(File.join(dir, 'rel466.txt')) && File.binread(File.join(dir, 'rel466.txt')) == "REL\n",
        'relative unload is not in local_data_dir')
  check(!File.exist?('rel466.txt'), 'relative unload went to the working directory')
  File.delete('rel466.txt') if File.exist?('rel466.txt')
end

# #488: detection and refusal before any byte is sent.
["SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'", '  /* c */ Set  DateStyle = ISO',
 'select 1; SET DATESTYLE TO SQL', "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german"].each do |q|
  check(SmartWire.sets_datestyle?(q), "not detected: #{q}")
end
["select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1", "SET TIME ZONE 'UTC'",
 'select datestyle from t', 'select 1 as "x;set datestyle"', 'SHOW DATESTYLE'].each do |q|
  check(!SmartWire.sets_datestyle?(q), "false refusal: #{q}")
end
check(SmartWire.statement_heads('select 1; commit') == %w[SELECT COMMIT], 'statement_heads changed')
a, b = UNIXSocket.pair
c = SmartWire::Client.send(:new)
c.instance_variable_set(:@s, a)
%i[query query_multi].each do |m|
  begin
    c.public_send(m, "SET DATESTYLE TO 'GERMAN'")
    check(false, "#{m}: SET DATESTYLE not refused")
  rescue SmartWire::Error => e
    check(e.message.include?('DATESTYLE') && e.message.include?('#488'), "#{m}: #{e.message}")
  end
end
check(b.read_nonblock(100, exception: false) == :wait_readable, 'bytes were sent to the server')

# #450: accepted words reach the network (a closed port); others are refused first.
port = TCPServer.new('127.0.0.1', 0).tap(&:close).addr[1] rescue 1
['no', 'NO', 'off', 'false', '0', ' On ', 'yes', 'TRUE', '1', true, false].each do |v|
  SmartWire::Client.connect(host: '127.0.0.1', port: port, database: 'd', user: 'u', password: 'p', tcp_keepalive: v,
                    connect_timeout: 2)
rescue StandardError => e
  check(!e.message.include?('tcp_keepalive'), "#{v.inspect} refused: #{e.message}")
end
['maybe', '2', '', nil, 1].each do |v|
  SmartWire::Client.connect(host: '127.0.0.1', port: port, database: 'd', user: 'u', password: 'p', tcp_keepalive: v)
  check(false, "#{v.inspect} accepted")
rescue SmartWire::Error => e
  check(e.message.include?('tcp_keepalive'), "#{v.inspect}: #{e.message}")
end

if $failures.zero?
  puts 'unload_datestyle_keepalive_466_test: all passed'
else
  warn "#{$failures} failure(s)"
  exit 1
end
