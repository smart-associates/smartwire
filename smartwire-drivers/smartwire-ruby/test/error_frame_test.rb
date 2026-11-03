#!/usr/bin/env ruby
# Regression test for the "auth error swallowed to a frame letter" defect.
#
# expect_n (and the other handshake/auth "unexpected frame" sites sharing
# read_error_body with it — version negotiation, secure_session, the
# initial auth-response check, the GSS continuation loop) used to report
# only the wire frame letter on 'E' — e.g. "GSS auth: expected 'R'
# continuation, got 0x45" — throwing away the appliance's own ErrorResponse
# text. Live case: an appliance refusing auth for a user pinned to AUTH
# LOCAL said exactly why, and the driver discarded it, costing four rounds
# of guessing before the real cause was found by hand.
#
# Follows this project's existing plain-script E2E convention (no test
# framework dependency). Uses a real loopback TCPServer so the actual
# byte-reading code (read_byte/read_n/read_body) is exercised against a
# synthetic ErrorResponse frame — no appliance needed. `SmartWire::Client.new`
# and `#expect_n` are private, reached the same way `.connect` reaches
# `#do_connect` internally: via `.send`.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'

failures = 0

def check(cond, msg)
  return if cond
  warn "FAILED: #{msg}"
  yield
end

def write_error_body(sock, msg)
  body = msg.b
  sock.write([body.bytesize].pack('N'))
  sock.write(body)
  sock.flush
end

# ---- Test 1: expect_n surfaces the server's own wording -------------------
begin
  server = TCPServer.new('127.0.0.1', 0)
  port = server.addr[1]
  server_msg = "authentication method 'GSSAPI' not permitted for user; " \
               'account is pinned to AUTH LOCAL'

  server_thread = Thread.new do
    conn = server.accept
    conn.write('E')
    write_error_body(conn, server_msg)
    sleep 0.3 # keep the socket open past the client's read
    conn.close
  end

  client_sock = TCPSocket.new('127.0.0.1', port)
  client = SmartWire::Client.send(:new)
  client.instance_variable_set(:@s, client_sock)

  begin
    client.send(:expect_n, 'USER')
    failures += 1
    warn 'FAILED: expect_n should have raised on frame E'
  rescue SmartWire::Error => e
    msg = e.message
    unless msg.include?('AUTH LOCAL')
      failures += 1
      warn "FAILED: message must contain the server's own wording: #{msg}"
    end
    unless msg.include?('authentication failed')
      failures += 1
      warn "FAILED: message must say authentication failed: #{msg}"
    end
    unless msg.include?("'E'")
      failures += 1
      warn "FAILED: frame letter kept as secondary context: #{msg}"
    end
    puts "ok test1_expect_n_surfaces_server_message: #{msg}"
  end
ensure
  server_thread&.join
  server&.close
end

# ---- Test 2: a genuinely different unexpected byte still reports the
#      frame letter (this fix must not swallow that case). -----------------
begin
  server = TCPServer.new('127.0.0.1', 0)
  port = server.addr[1]

  server_thread = Thread.new do
    conn = server.accept
    conn.write('Z') # neither 'N' nor 'E' — no message body
    conn.flush
    sleep 0.3
    conn.close
  end

  client_sock = TCPSocket.new('127.0.0.1', port)
  client = SmartWire::Client.send(:new)
  client.instance_variable_set(:@s, client_sock)

  begin
    client.send(:expect_n, 'USER')
    failures += 1
    warn 'FAILED: expect_n should have raised on frame Z'
  rescue SmartWire::Error => e
    msg = e.message
    unless msg.include?("expected N")
      failures += 1
      warn "FAILED: non-error frame must keep the old frame-letter report: #{msg}"
    end
    puts "ok test2_non_error_frame_falls_back_to_letter_report: #{msg}"
  end
ensure
  server_thread&.join
  server&.close
end

# ---- Test 3 (#29): a client-side load of a file that does not exist must
#      answer the server with EXTAB_SOCK_ERROR (not DONE, not silence), report
#      the file error, and leave the connection closed. The fake server sends
#      the 'l' message, reads the frame the driver writes, then closes the
#      socket as NPS does. -------------------------------------------------
begin
  missing = "/tmp/sw29_missing_#{Process.pid}.dat"
  server = TCPServer.new('127.0.0.1', 0)
  port = server.addr[1]
  got = ''.b

  server_thread = Thread.new do
    conn = server.accept
    conn.read(5)                       # 'P' + marker
    nil while conn.read(1) != "\0"     # query text, NUL
    conn.write("l\xFF\xFF\xFF\xFF".b + [0].pack('N') + missing.b + "\0" + [1].pack('N'))
    conn.flush
    conn.read(4)                       # client version
    conn.write([1, 65_536].pack('N N')) # format, block size
    conn.flush
    got << conn.read(4)
    ml = conn.read(2); got << ml; got << conn.read(ml.unpack1('n'))
    ol = conn.read(2); got << ol; got << conn.read(ol.unpack1('n'))
    conn.close # NPS ends the session after the ERROR
  end

  client = SmartWire::Client.send(:new)
  client.instance_variable_set(:@s, TCPSocket.new('127.0.0.1', port))
  begin
    client.query("SELECT 1 FROM EXTERNAL '#{missing}'")
    failures += 1
    warn 'FAILED: test3: query must raise the file error'
  rescue SmartWire::Error => e
    msg = e.message
    unless msg.include?('No such file or directory')
      failures += 1
      warn "FAILED: test3: error must carry the OS error text: #{msg}"
    end
    unless msg.include?(missing)
      failures += 1
      warn "FAILED: test3: error must name the file: #{msg}"
    end
    puts "ok test3_load_error: #{msg}"
  end
  server_thread.join

  status, ml = got.unpack('N n')
  fmsg = got[6, ml]
  ol = got[6 + ml, 2].unpack1('n')
  fobj = got[8 + ml, ol]
  checks = {
    'frame starts with EXTAB_SOCK_ERROR (2)' => status == 2,
    'no bytes after the frame (no DONE)' => got.bytesize == 8 + ml + ol,
    "frame message has the OS error text: #{fmsg}" => fmsg.include?('No such file or directory'),
    "frame object is the file name: #{fobj}" => fobj == missing,
    'connection is marked closed' => client.instance_variable_get(:@s).nil?
  }
  checks.each do |label, ok|
    next if ok
    failures += 1
    warn "FAILED: test3: #{label}"
  end

  begin
    client.query('SELECT 1')
    failures += 1
    warn 'FAILED: test3: the next query must fail at once'
  rescue SmartWire::Error => e
    unless e.message.include?('connection is closed')
      failures += 1
      warn "FAILED: test3: next query fails with the closed error: #{e.message}"
    end
    puts "ok test3_next_call: #{e.message}"
  end
ensure
  server_thread&.join
  server&.close
end

if failures > 0
  warn "#{failures} check(s) failed"
  exit 1
end
puts 'ALL OK'
