#!/usr/bin/env ruby
# Regression test for #63: a cleartext 'N' answer to SSL_NEGOTIATE is fatal
# when the caller asked for certificate verification (ssl_verify ca/full or
# ssl_root_cert), at every security_level. Offline: a loopback TCPServer
# plays an on-path attacker that answers 'N' to every handshake frame.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'
require 'tmpdir'
require 'fileutils'
# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
MISSING_DIR = Dir.mktmpdir('sw63')
at_exit { FileUtils.rm_rf(MISSING_DIR) }
MISSING_PEM = File.join(MISSING_DIR, 'ca.pem')

$failures = 0
def check(cond, msg)
  return if cond
  $failures += 1
  warn "FAILED: #{msg}"
end

# Returns [error, frame sent after SSL_NEGOTIATE or nil].
def strip_session(**opts)
  server = TCPServer.new('127.0.0.1', 0)
  after = nil
  t = Thread.new do
    c = server.accept
    3.times do
      n = c.read(4).unpack1('N'); c.read(n - 4); c.write('N')
    end
    h = c.read(4)
    after = h && c.read(h.unpack1('N') - 4)
    c.close
  end
  err = nil
  begin
    Timeout.timeout(10) do
      SmartWire::Client.connect(host: '127.0.0.1', port: server.addr[1], database: 'D',
                                user: 'u', password: 'p', **opts)
    end
  rescue StandardError => e
    err = e
  end
  t.join(5)
  [err, after]
ensure
  server&.close
end

[{ security_level: 2, ssl_verify: 'ca' },
 { security_level: 2, ssl_verify: ' FULL ' },
 { security_level: 0, ssl_root_cert: MISSING_PEM },
 { security_level: 2, ssl_verify: 'none', ssl_root_cert: MISSING_PEM }].each do |o|
  err, after = strip_session(**o)
  check(err.is_a?(SmartWire::Error) && err.message.include?('certificate verification was requested'),
        "#{o}: must refuse 'N', got #{err.inspect}")
  check(after.nil?, "#{o}: no frame may follow the stripped 'N', got #{after.inspect}")
  puts "ok #63 'N' refused #{o}"
end

# control: no verification requested, level 2 still continues in cleartext
err, after = strip_session(security_level: 2, ssl_verify: 'none')
check(after && after.start_with?("\x00\x03u".b), "control: USER frame expected, got #{after.inspect} #{err.inspect}")
puts 'ok #63 control: level 2 without verification still continues'

# #56: a DBOS field size above 64 KiB is refused at descriptor parse
def desc(fs)
  [0, 0, 0, 0, 0, 0, 0, 0, 1].pack('l>9') + [21, fs, 0, 0, 0, 0, 0, 0, 0].pack('l>9')
end
[65_537, 2_147_483_647, -1].each do |fs|
  err = begin; SmartWire::DbosDesc.parse(desc(fs)); nil; rescue SmartWire::Error => e; e; end
  check(err && err.message.include?('field size'), "field size #{fs}: must raise, got #{err.inspect}")
end
d = SmartWire::DbosDesc.parse(desc(65_536))
check(d.instance_variable_get(:@num_fields) == 1, 'control: 65536 parses')
puts 'ok #56 Ruby field size bounded'

# #72: the varying index is bounded and every step must move forward
require 'timeout'
def vdesc(idx) = [0, 0, 0, 0, 0, 0, 2, 0, 1].pack('l>9') + [16, 10, 0, idx, 0, 0, 0, 0, 0].pack('l>9')
rec0 = "\0\0\0\0"
{ 2_147_483_647 => 'varying index', -1 => 'varying index', 1 => 'varying field length 0' }.each do |idx, want|
  err = begin
    Timeout.timeout(5) { SmartWire::DbosDesc.parse(vdesc(idx)).field_pos(rec0, 0) }; nil
  rescue SmartWire::Error, Timeout::Error => e; e; end
  check(err.is_a?(SmartWire::Error) && err.message.include?(want), "#72 idx #{idx}: want '#{want}', got #{err.inspect}")
end
check(SmartWire::DbosDesc.parse(vdesc(1)).field_pos("\0\0\x04\0ab", 0) == 6, '#72 control: one 4-byte field walks to 6')
puts 'ok #72 Ruby varying walk bounded'

exit($failures.zero? ? 0 : 1)
