#!/usr/bin/env ruby
# Regression test for #115: the 'l' and 'e' external-table handlers read a
# server-sent NUL-terminated file name. Without a cap a hostile server makes
# the client buffer bytes until EOF or memory exhaustion. The driver must
# refuse at MAX_EXT_NAME bytes and close the connection.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'stringio'

cap = SmartWire::Client::MAX_EXT_NAME
# The reader takes up to READ_AHEAD bytes past the cap in one read (decode speed
# pass); the payload is 8 caps long, so a missing cap still reads far more.
fail_count = 0
{ ext_load_file: ("\0" * 4), ext_receive_log_file: [2].pack('N') + "/\0" }.each do |meth, head|
  payload = head + ('A' * (cap * 8))
  c = SmartWire::Client.allocate
  io = StringIO.new(payload.b)
  c.instance_variable_set(:@s, io)
  begin
    c.send(meth)
    warn "FAILED: #{meth} returned"; fail_count += 1
  rescue SmartWire::Error => e
    used = io.pos
    if e.message.include?('longer than') && used <= head.bytesize + cap + SmartWire::Client::READ_AHEAD && c.instance_variable_get(:@s).nil?
      puts "ok #{meth}: refused after #{used} bytes, connection closed"
    else
      warn "FAILED: #{meth}: #{e.message} after #{used} bytes"; fail_count += 1
    end
  end
end
# A name just below the cap still passes the reader.
c = SmartWire::Client.allocate
c.instance_variable_set(:@s, StringIO.new(('B' * (cap - 1) + "\0").b))
n = c.send(:read_ext_cname)
if n.bytesize == cap - 1 then puts 'ok: name of MAX_EXT_NAME-1 bytes accepted'
else warn 'FAILED: boundary'; fail_count += 1 end
exit(fail_count.zero? ? 0 : 1)
