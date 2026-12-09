#!/usr/bin/env ruby
# Test for #665: a query with no FROM (the text 'D' row path) gives the same
# BOOLEAN and VARBINARY value as the table path: 'true'/'false' and raw bytes.
# NPS sends t/f and the text X'00FF'. Before the fix the driver gave those
# texts as they came. Offline: a loopback fake appliance.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
Thread.new { sleep 60; warn 'FAILED: watchdog'; exit!(1) }

def check(cond, msg)
  puts "  ok   #{msg}" if cond
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

Z = msg('Z')

# One text-row SELECT: cols = [[name, oid]], vals = text of each column.
def select_text(cols, vals)
  t = [cols.size].pack('s>') + cols.map { |n, o| "#{n}\0" + [o, 4, -1].pack('l> s> l>') + "\0" }.join
  bits = 0
  d = ''.b
  vals.each_with_index do |v, i|
    bits |= 0x80 >> i
    d << [4 + v.bytesize].pack('l>') << v.b
  end
  msg('T', t) + msg('D', bits.chr.b + d) + msg('C', "SELECT\0") + Z
end

SCRIPT = {
  'select types' => select_text([['B', 16], ['F', 16], ['VB', 2568], ['HL', 2569], ['E', 2568], ['T', 25]],
                                ['t', 'f', "X'00FF'", "X'0102'", "X''", 't']),
  'select bad' => select_text([['VB', 2568]], ['00FF']),
  'select odd' => select_text([['VB', 2568]], ["X'0'"])
}.freeze

server = TCPServer.new('127.0.0.1', 0)
port = server.addr[1]
Thread.new do
  loop do
    c = server.accept
    Thread.new do
      buf = c.read(4)
      loop do
        n = buf.unpack1('N')
        payload = c.read(n - 4).to_s
        break if payload.unpack1('n') == 1000

        c.write('N')
        buf = c.read(4)
      end
      c.write('R' + [0].pack('N') + msg('K', [7, 9].pack('l>l>')) + Z)
      loop do
        break if c.read(1).nil?

        c.read(4)
        sql = +''.b
        while (ch = c.read(1)) != "\0"
          Thread.exit if ch.nil?
          sql << ch
        end
        if sql.start_with?('set ')
          c.write(msg('C', "SET VARIABLE\0") + Z)
          next
        end
        c.write(SCRIPT.fetch(sql) { msg('C', "SELECT\0") + Z })
      end
    rescue IOError, SystemCallError
      nil
    end
  end
end

c = SmartWire::Client.connect(host: '127.0.0.1', port: port, database: 'D', user: 'u', password: 'p')
res = c.query('select types')
r = res.columns.map(&:name).zip(res.rows.first).to_h
check(r['B'] == 'true', "BOOLEAN t is 'true' (got #{r['B'].inspect})")
check(r['F'] == 'false', "BOOLEAN f is 'false' (got #{r['F'].inspect})")
check(r['VB'] == "\x00\xFF".b, "VARBINARY X'00FF' is the bytes 00 ff (got #{r['VB'].inspect})")
check(r['VB'].encoding == Encoding::BINARY, 'VARBINARY is a binary string')
check(r['HL'] == "\x01\x02".b, "hex literal X'0102' is the bytes 01 02 (got #{r['HL'].inspect})")
check(r['E'] == ''.b, "VARBINARY X'' is the empty string (got #{r['E'].inspect})")
check(r['T'] == 't', "a text column 't' is unchanged (got #{r['T'].inspect})")
# A driver error mid-statement closes the connection, so each case connects anew.
%w[bad odd].each do |k|
  c = SmartWire::Client.connect(host: '127.0.0.1', port: port, database: 'D', user: 'u', password: 'p')
  begin
    c.query("select #{k}")
    check(false, "malformed VARBINARY text (#{k}) raises")
  rescue SmartWire::Error => e
    check(e.message.include?("X'..'"), "malformed VARBINARY text (#{k}) raises: #{e.message}")
  end
  c.close rescue nil
end

exit 1 if $failures.positive?
puts 'OK: #665 no-FROM BOOLEAN and VARBINARY match the table path'
