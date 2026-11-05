#!/usr/bin/env ruby
# Regression tests for #44 (external-table block_size bounds) and #42
# (Kerberos: strict mutual authentication). Offline: a loopback TCPServer
# plays the appliance, and a fake GSS context replaces the real GSSAPI
# runtime, so no KDC, ticket or appliance is needed.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$failures = 0

def check(cond, msg)
  return if cond
  $failures += 1
  warn "FAILED: #{msg}"
end

def client_for(server, host = 'rogue.example')
  c = SmartWire::Client.send(:new)
  c.instance_variable_set(:@s, TCPSocket.new('127.0.0.1', server.addr[1]))
  c.instance_variable_set(:@host, host)
  c
end

# ---- #44: block_size must be 1..16 MiB --------------------------------------
def load_session(block_size, file)
  server = TCPServer.new('127.0.0.1', 0)
  got = ''.b
  t = Thread.new do
    conn = server.accept
    conn.read(5)
    nil while conn.read(1) != "\0"
    conn.write("l\xFF\xFF\xFF\xFF".b + [0].pack('N') + file.b + "\0" + [1].pack('N'))
    conn.read(4)
    conn.write([1].pack('N') + [block_size].pack('l>'))
    conn.flush
    got << (conn.read(4) || '')
    if got.unpack1('N') == 2
      ml = conn.read(2).unpack1('n'); got << conn.read(ml)
      ol = conn.read(2).unpack1('n'); got << conn.read(ol)
    end
    conn.close
  end
  client = client_for(server)
  err = nil
  begin
    Timeout.timeout(10) { client.query("SELECT 1 FROM EXTERNAL '#{file}'") }
  rescue Timeout::Error
    err = :timeout
  rescue SmartWire::Error => e
    err = e
  end
  t.join(5)
  [err, got, client]
ensure
  server&.close
end

file = "/tmp/sw44_#{Process.pid}.dat"
File.write(file, 'dummy-data')
begin
  [0, -1, 16*1024*1024 + 1].each do |bs|
    err, got, client = load_session(bs, file)
    check(err != :timeout, "block_size #{bs}: the driver must not loop")
    check(err.is_a?(SmartWire::Error) && err.message.include?('invalid block size'),
          "block_size #{bs}: must raise the block size error, got #{err.inspect}")
    check(got.unpack1('N') == 2, "block_size #{bs}: must answer EXTAB_SOCK_ERROR")
    check(got.bytesize > 4 && !got.include?('dummy-data'), "block_size #{bs}: no file data sent")
    check(client.instance_variable_get(:@s).nil?, "block_size #{bs}: connection must be closed")
    puts "ok #44 block_size #{bs} refused"
  end
  # control: a sane block size still sends the data and DONE
  server = TCPServer.new('127.0.0.1', 0)
  frames = ''.b
  t = Thread.new do
    conn = server.accept
    conn.read(5)
    nil while conn.read(1) != "\0"
    conn.write("l\xFF\xFF\xFF\xFF".b + [0].pack('N') + file.b + "\0" + [1].pack('N'))
    conn.read(4)
    conn.write([1, 4096].pack('N N'))
    conn.flush
    frames << conn.read(4 + 4 + 10 + 4)
    conn.close
  end
  client = client_for(server)
  begin
    Timeout.timeout(10) { client.query("SELECT 1 FROM EXTERNAL '#{file}'") }
  rescue StandardError
    nil # the fake server ends the stream; only the frames matter
  end
  t.join(5)
  check(frames.unpack('N N') == [1, 10] && frames.end_with?([3].pack('N')) &&
        frames.include?('dummy-data'), 'control block_size 4096 must send DATA then DONE')
  puts 'ok #44 control block_size 4096 sends data'
  server.close
ensure
  File.unlink(file) if File.exist?(file)
end

# ---- #42: Kerberos strict mutual authentication -----------------------------
# Fake GSS context. `script` is a list of step results or exceptions.
class FakeCtx
  def initialize(script) = @script = script

  def step(_token)
    r = @script.shift
    raise r if r.is_a?(Exception)
    r
  end

  def close; end
end

def with_fake_ctx(script)
  ctx = FakeCtx.new(script)
  SmartWire::Kerberos::Context.define_singleton_method(:new) { |_host| ctx }
  yield
ensure
  SmartWire::Kerberos::Context.singleton_class.send(:remove_method, :new)
end

MUTUAL = SmartWire::Kerberos::GSS_C_MUTUAL_FLAG

# GSS (code 7): the server answers the first token with `tail`.
def gss_run(script, tail)
  server = TCPServer.new('127.0.0.1', 0)
  t = Thread.new do
    conn = server.accept
    n = conn.read(4).unpack1('N')
    conn.read(n - 4)
    tail.call(conn)
    conn.close
  end
  client = client_for(server)
  err = nil
  with_fake_ctx(script) do
    begin
      Timeout.timeout(10) { client.send(:kerberos_gss) }
    rescue SmartWire::Error, Timeout::Error => e
      err = e
    end
  end
  t.join(5)
  err
ensure
  server&.close
end

ok_tail = ->(conn) { conn.write('R' + [0].pack('N')) }
err = gss_run([['tok', false, 0]], ok_tail)
check(err.is_a?(SmartWire::Error) && err.message.include?('mutual'),
      "GSS: AUTH_OK with an incomplete context must be fatal, got #{err.inspect}")
err = gss_run([['tok', true, 0]], ok_tail)
check(err.is_a?(SmartWire::Error) && err.message.include?('mutual'),
      "GSS: AUTH_OK without the mutual flag must be fatal, got #{err.inspect}")
err = gss_run([['tok', true, MUTUAL]], ok_tail)
check(err.nil?, "GSS: AUTH_OK after a complete mutual context must pass, got #{err.inspect}")
# the server continues once, the second leg completes with the mutual flag
cont_tail = lambda do |conn|
  conn.write('R' + [8].pack('N') + [3].pack('N') + 'rep')
  n = conn.read(4).unpack1('N')
  conn.read(n - 4)
  conn.write('R' + [0].pack('N'))
end
err = gss_run([['tok', false, 0], ['fin', true, MUTUAL]], cont_tail)
check(err.nil?, "GSS: continue leg then AUTH_OK must pass, got #{err.inspect}")
err = gss_run([['tok', false, 0], ['fin', true, 0]], cont_tail)
check(err.is_a?(SmartWire::Error), "GSS: final leg without mutual flag must be fatal, got #{err.inspect}")
puts 'ok #42 GSS strict checks'

# sendauth (code 2)
def lp(conn, s) = conn.write([s.bytesize].pack('N') + s)

def sendauth_run(script)
  server = TCPServer.new('127.0.0.1', 0)
  t = Thread.new do
    conn = server.accept
    2.times do
      n = conn.read(4).unpack1('N')
      conn.read(n)
    end
    conn.write("\0")
    n = conn.read(4).unpack1('N')
    conn.read(n)
    conn.write([0].pack('N'))
    lp(conn, "\x6f".b + 'forged-ap-rep')
    conn.close
  end
  client = client_for(server)
  err = nil
  with_fake_ctx(script) do
    begin
      Timeout.timeout(10) { client.send(:kerberos_sendauth) }
    rescue SmartWire::Error, Timeout::Error => e
      err = e
    end
  end
  t.join(5)
  err
ensure
  server&.close
end

ap_req_token = SmartWire::Kerberos.wrap_gss("\x6e".b + 'ap-req')
err = sendauth_run([[ap_req_token, false, 0], SmartWire::Kerberos::Error.new('bad AP-REP')])
check(err.is_a?(SmartWire::Error) && err.message.include?('not authenticated'),
      "sendauth: a failed AP-REP verification must be fatal, got #{err.inspect}")
err = sendauth_run([[ap_req_token, false, 0], [nil, true, 0]])
check(err.is_a?(SmartWire::Error) && err.message.include?('mutual'),
      "sendauth: a context without the mutual flag must be fatal, got #{err.inspect}")
err = sendauth_run([[ap_req_token, false, 0], [nil, true, MUTUAL]])
check(err.nil?, "sendauth: a verified mutual AP-REP must pass, got #{err.inspect}")
puts 'ok #42 sendauth strict checks'

if $failures > 0
  warn "#{$failures} check(s) failed"
  exit 1
end
puts 'ALL OK'
