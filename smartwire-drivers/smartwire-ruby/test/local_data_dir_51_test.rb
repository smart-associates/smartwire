#!/usr/bin/env ruby
# Regression tests for #51: local_data_dir must refuse a symlink or a hard link
# at the final path component, and must check the OPENED file. Offline: a
# loopback TCPServer plays the appliance and a temp directory plays
# local_data_dir.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'
require 'tmpdir'
require 'fileutils'

$failures = 0

def check(cond, msg)
  return if cond
  $failures += 1
  warn "FAILED: #{msg}"
end

def client_for(server, dir)
  c = SmartWire::Client.send(:new)
  c.instance_variable_set(:@s, TCPSocket.new('127.0.0.1', server.addr[1]))
  c.instance_variable_set(:@host, 'rogue.example')
  c.instance_variable_set(:@local_data_dir, dir)
  c.unload_overwrite = true # #656: so the #51 guards fire, not the exists check
  c
end

READY = "Z\xFF\xFF\xFF\xFF".b + [0].pack('N')

# Run one statement against a fake appliance. `script` gets the connection.
# Returns [error-or-nil, hash the script filled].
def session(dir, &script)
  server = TCPServer.new('127.0.0.1', 0)
  seen = {}
  t = Thread.new do
    conn = server.accept
    conn.read(5)
    nil while conn.read(1) != "\0"
    script.call(conn, seen)
    conn.close
  end
  client = client_for(server, dir)
  err = nil
  begin
    Timeout.timeout(10) { client.query('SELECT 1') }
  rescue SmartWire::Error, Timeout::Error => e
    err = e
  end
  t.join(5)
  [err, seen]
ensure
  server&.close
end

def unload(dir, path, payload = 'PAYLOAD')
  session(dir) do |conn, _seen|
    conn.write("u\xFF\xFF\xFF\xFF".b + ("\0" * 26) + [path.bytesize + 1].pack('N') + path.b + "\0")
    conn.read(4) # ack
    conn.write("U\xFF\xFF\xFF\xFF".b + ("\0" * 4) + [1, payload.bytesize].pack('N N') + payload +
               [3].pack('N'))
    conn.write(READY)
    conn.flush
    conn.read(1) # wait for the client to close
  end
end

def load(dir, path)
  session(dir) do |conn, seen|
    conn.write("l\xFF\xFF\xFF\xFF".b + [0].pack('N') + path.b + "\0" + [1].pack('N'))
    conn.read(4)
    conn.write([1, 4096].pack('N N'))
    conn.flush
    status = conn.read(4).unpack1('N')
    seen[:status] = status
    seen[:data] = ''.b
    if status == 1
      seen[:data] << conn.read(conn.read(4).unpack1('N'))
      conn.read(4) # DONE
      conn.write(READY)
      conn.flush
    elsif status == 2
      seen[:msg] = conn.read(conn.read(2).unpack1('n'))
      seen[:obj] = conn.read(conn.read(2).unpack1('n'))
      # (#292) The client keeps the connection now; the fake ends the session.
    end
  end
end

Dir.mktmpdir('sw51') do |base|
  root = File.join(base, 'root')
  outside = File.join(base, 'outside')
  FileUtils.mkdir_p([root, outside])
  root = File.realpath(root)
  secret = File.join(outside, 'secret.txt')
  File.write(secret, 'SECRET')

  # ---- controls: a plain file and a FIFO inside the root still work ----------
  plain = File.join(root, 'plain.dat')
  err, = unload(root, plain)
  check(err.nil? && File.read(plain) == 'PAYLOAD', "unload to a plain file inside root must work, got #{err.inspect}")
  puts 'ok #51 control: unload to a plain file'

  File.write(File.join(root, 'in.dat'), 'HELLO')
  err, seen = load(root, File.join(root, 'in.dat'))
  check(err.nil? && seen[:status] == 1 && seen[:data] == 'HELLO',
        "load of a plain file inside root must work, got #{err.inspect} #{seen.inspect}")
  puts 'ok #51 control: load of a plain file'

  fifo = File.join(root, 'out.fifo')
  File.mkfifo(fifo)
  reader = Thread.new { File.open(fifo, 'rb') { |f| f.read } }
  err, = unload(root, fifo)
  got = reader.value
  check(err.nil? && got == 'PAYLOAD', "unload to a FIFO inside root must work, got #{err.inspect} #{got.inspect}")
  puts 'ok #51 control: unload to a FIFO'

  # ---- symlink at the final component, pointing outside ----------------------
  link = File.join(root, 'link.dat')
  File.symlink(secret, link)
  err, seen = load(root, link)
  check(err.is_a?(SmartWire::Error) && seen[:status] == 2 && seen[:data].empty?,
        "load through a final symlink must send an EXTAB error frame and no data, got #{err.inspect} #{seen.inspect}")
  puts 'ok #51 load: final symlink refused'

  err, = unload(root, link)
  check(err.is_a?(SmartWire::Error) && err.message.include?('symbolic link'),
        "unload through a final symlink must fail the statement, got #{err.inspect}")
  check(File.read(secret) == 'SECRET', 'unload through a final symlink must not write the target')
  puts 'ok #51 unload: final symlink refused'

  # a dangling symlink must not be created through
  dangling = File.join(root, 'dangling.dat')
  victim = File.join(outside, 'victim.txt')
  File.symlink(victim, dangling)
  err, = unload(root, dangling)
  check(err.is_a?(SmartWire::Error) && !File.exist?(victim),
        "unload through a dangling symlink must not create the target, got #{err.inspect}")
  puts 'ok #51 unload: dangling symlink refused'

  # ---- hard link to a file outside -------------------------------------------
  hard = File.join(root, 'hard.dat')
  begin
    File.link(secret, hard)
  rescue SystemCallError => e
    warn "SKIP hard link tests: #{e.message}"
    hard = nil
  end
  if hard
    err, seen = load(root, hard)
    check(err.is_a?(SmartWire::Error) && seen[:status] == 2 && seen[:data].empty?,
          "load of a hard link must send an EXTAB error frame and no data, got #{err.inspect} #{seen.inspect}")
    puts 'ok #51 load: hard link refused'

    err, = unload(root, hard)
    check(err.is_a?(SmartWire::Error) && err.message.include?('link count'),
          "unload to a hard link must fail the statement, got #{err.inspect}")
    check(File.read(secret) == 'SECRET', 'unload to a hard link must not write the outside file')
    puts 'ok #51 unload: hard link refused'
  end

  # ---- the wire frame of a refused load: fixed message, the server's file name ----
  # (#292) The frame is the fixed 12 bytes: the strings are "ER" and "OR". No
  # message, no file name and no detail go on the wire.
  policy = 'ER'
  refused = [['final symlink', link], ['outside the root', secret],
             ['..-traversal', File.join(root, '..', 'outside', 'secret.txt')],
             ['missing parent', File.join(root, 'nodir', 'x.dat')]]
  refused << ['hard link', hard] if hard
  refused.each do |label, path|
    err, seen = load(root, path)
    check(err.is_a?(SmartWire::Error) && seen[:status] == 2 && seen[:msg] == policy && seen[:obj] == 'OR',
          "#{label}: the refused load must send the fixed EXTAB_ERROR frame (ER, OR), got #{seen.inspect}")
    check(!seen[:msg].to_s.include?(root) && !seen[:msg].to_s.include?('No such file') &&
          !seen[:msg].to_s.include?('Too many'), "#{label}: no detail on the wire")
    check(err.message.include?('refused'), "#{label}: the local error keeps the detail, got #{err.message}")
  end
  puts 'ok #51 refused load sends the exact policy frame'

  # ---- unset local_data_dir: behaviour unchanged ------------------------------
  err, seen = load(nil, link)
  check(err.nil? && seen[:status] == 1 && seen[:data] == 'SECRET',
        "with local_data_dir unset a symlink must still be followed, got #{err.inspect}")
  puts 'ok #51 unset local_data_dir: unchanged'
end

# ---- no no-follow flag on the platform: the lstat/fstat fallback must refuse --
SmartWire::Client.class_eval do
  alias_method :orig_nofollow, :ext_nofollow_flag
  define_method(:ext_nofollow_flag) { 0 }
end
Dir.mktmpdir('sw51fb') do |base|
  root = File.join(base, 'root')
  FileUtils.mkdir_p([root, File.join(base, 'outside')])
  root = File.realpath(root)
  secret = File.join(base, 'outside', 's.txt')
  File.write(secret, 'SECRET')
  link = File.join(root, 'l.dat')
  File.symlink(secret, link)
  err, seen = load(root, link)
  check(err.is_a?(SmartWire::Error) && seen[:status] == 2 && seen[:data].empty?,
        "fallback: load through a symlink must be refused, got #{err.inspect} #{seen.inspect}")
  err, = unload(root, link)
  check(err.is_a?(SmartWire::Error) && err.message.include?('symbolic link') && File.read(secret) == 'SECRET',
        "fallback: unload through a symlink must be refused, got #{err.inspect}")
  File.write(File.join(root, 'ok.dat'), 'HELLO')
  err, seen = load(root, File.join(root, 'ok.dat'))
  check(err.nil? && seen[:data] == 'HELLO', "fallback: a plain file must still load, got #{err.inspect}")
  err, = unload(root, File.join(root, 'new.dat'))
  check(err.nil? && File.read(File.join(root, 'new.dat')) == 'PAYLOAD', "fallback: a new file must still unload, got #{err.inspect}")
  puts 'ok #51 fallback without O_NOFOLLOW refuses a symlink'
end

if $failures > 0
  warn "#{$failures} check(s) failed"
  exit 1
end
puts 'ALL OK'
