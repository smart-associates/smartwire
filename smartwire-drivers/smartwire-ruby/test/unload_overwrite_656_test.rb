#!/usr/bin/env ruby
# Offline test for #656: an unload must not replace an existing client file
# unless unload_overwrite is set. A server-named log file is created
# exclusively and never follows a symlink. With and without local_data_dir.
# A loopback TCPServer plays the appliance.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'stringio'
require 'timeout'
require 'tmpdir'

$failures = 0
def check(cond, msg)
  if cond
    puts "ok #{msg}"
  else
    $failures += 1
    warn "FAILED: #{msg}"
  end
end

READY = "Z\xFF\xFF\xFF\xFF".b + [0].pack('N')

def unload(dir, path, payload, overwrite, timestamp = false)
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
  c.unload_overwrite = overwrite
  c.unload_timestamp = timestamp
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

def log_stream(dir, name, body)
  d = dir + "\0"
  [d.bytesize].pack('N') + d + name + "\0" + [1].pack('N') + [body.bytesize].pack('N') + body + [0].pack('N')
end

def receive_log(local, payload)
  c = SmartWire::Client.allocate
  c.instance_variable_set(:@local_data_dir, local)
  c.instance_variable_set(:@ext_refused, nil)
  c.instance_variable_set(:@s, StringIO.new(payload.b))
  old = $stderr
  $stderr = StringIO.new
  begin
    c.send(:ext_receive_log_file)
    [c.instance_variable_get(:@ext_refused), $stderr.string]
  ensure
    $stderr = old
  end
end

Dir.mktmpdir('sw656_') do |dir|
  [dir, nil].each do |root|
    tag = root ? 'local_data_dir set' : 'no local_data_dir'
    target = File.join(dir, 'keep.txt')
    File.binwrite(target, "PRECIOUS\n")
    e = unload(root, target, "ROW\n", false)
    check(e && e.message.include?(target) && e.message.include?('unload_overwrite'),
          "#{tag}: existing file refused (#{e&.message})")
    check(File.binread(target) == "PRECIOUS\n", "#{tag}: the existing file keeps its content")
    e = unload(root, target, "ROW\n", true)
    check(e.nil? && File.binread(target) == "ROW\n", "#{tag}: unload_overwrite = true replaces (#{e&.message})")
    # With unload_overwrite on, a symlink is still refused.
    File.binwrite(target, "BEHIND\n")
    lnk = File.join(dir, 'lnk')
    File.symlink(target, lnk)
    e = unload(root, lnk, "EVIL\n", true)
    check(e && File.binread(target) == "BEHIND\n", "#{tag}: unload_overwrite = true refuses a symlink (#{e&.message})")
    File.delete(lnk)
    fresh = File.join(dir, "new#{root ? 1 : 0}.txt")
    e = unload(root, fresh, "NEW\n", false)
    check(e.nil? && File.binread(fresh) == "NEW\n", "#{tag}: a new file is created (#{e&.message})")
    File.delete(target)

    # Log files: an existing file and a symlink are left alone, the load stays a success.
    victim = File.join(dir, 'victim.txt')
    File.binwrite(victim, 'KEEP')
    File.binwrite(File.join(dir, 'LE.nzlog'), 'OLDLOG')
    File.symlink(victim, File.join(dir, 'LS.nzlog'))
    # The log goes to a fresh name (.2), and a WARNING names it.
    refused, err = receive_log(root, log_stream(dir, 'LE', 'EVIL'))
    fresh_le = File.join(dir, 'LE.nzlog.2')
    check(refused.nil? && err.include?(fresh_le) && File.binread(File.join(dir, 'LE.nzlog')) == 'OLDLOG' &&
          File.exist?(fresh_le) && File.binread(fresh_le) == 'EVIL',
          "#{tag}: an existing log file is kept, the log goes to LE.nzlog.2")
    refused, err = receive_log(root, log_stream(dir, 'LS', 'EVIL'))
    fresh_ls = File.join(dir, 'LS.nzlog.2')
    check(refused.nil? && File.binread(victim) == 'KEEP' && err.include?(fresh_ls) &&
          File.exist?(fresh_ls) && File.binread(fresh_ls) == 'EVIL',
          "#{tag}: a log symlink is not followed, the log goes to LS.nzlog.2")
    %w[LE.nzlog LE.nzlog.2 LS.nzlog LS.nzlog.2 victim.txt].each { |f| File.delete(File.join(dir, f)) }
  end
end

# unload_timestamp: a taken name goes to NAME.YYYYMMDD-HHMMSS, then .2;
# overwrite wins when both are on.
Dir.mktmpdir('sw656ts_') do |dir|
  [dir, nil].each do |root|
    tag = root ? 'local_data_dir set' : 'no local_data_dir'
    t = File.join(dir, 't.csv')
    File.binwrite(t, "OLD\n")
    e1 = unload(root, t, "A\n", false, true)
    e2 = unload(root, t, "B\n", false, true)
    stamped = Dir.children(dir).grep(/\At\.csv\.\d{8}-\d{6}(\.2)?\z/)
    check(e1.nil? && e2.nil? && File.binread(t) == "OLD\n" && stamped.size == 2,
          "#{tag}: timestamp gives two stamped files, the taken file is kept (#{stamped.inspect} #{e1&.message} #{e2&.message})")
    e = unload(root, t, "OW\n", true, true)
    check(e.nil? && File.binread(t) == "OW\n", "#{tag}: overwrite and timestamp together: overwrite wins")
    Dir.children(dir).each { |f| File.delete(File.join(dir, f)) }
  end
end

# A FIFO at a log name counts as taken: the log goes to NAME.2, with a
# reader and without one; the FIFO gets no byte.
Dir.mktmpdir('sw656fl_') do |dir|
  [dir, nil].each do |root|
    [false, true].each do |reader|
      fifo = File.join(dir, 'FL.nzlog')
      File.mkfifo(fifo)
      rd = reader ? File.open(fifo, File::RDONLY | File::NONBLOCK) : nil
      refused, = receive_log(root, log_stream(dir, 'FL', 'LOGTXT'))
      two = File.join(dir, 'FL.nzlog.2')
      in_pipe = rd ? (rd.read_nonblock(16, exception: false)) : nil
      check(refused.nil? && File.exist?(two) && File.binread(two) == 'LOGTXT' && !in_pipe.is_a?(String),
            "FIFO at the log name (root=#{!root.nil?}, reader=#{reader}): the log went to .2")
      rd&.close
      File.delete(fifo)
      File.delete(two) if File.exist?(two)
    end
  end
end

# A FIFO with no reader: refused at once, never a hang.
Dir.mktmpdir('sw656f_') do |dir|
  [dir, nil].each do |root|
    [false, true].each do |ow|
      fifo = File.join(dir, "noreader#{root ? 1 : 0}#{ow ? 1 : 0}")
      File.mkfifo(fifo)
      e = Timeout.timeout(8) { unload(root, fifo, "ROW\n", ow) }
      check(e && e.message.include?('no reader'),
            "FIFO with no reader refused (root=#{!root.nil?}, overwrite=#{ow}) (#{e&.message})")
      File.delete(fifo)
    end
  end
end

exit 1 if $failures.positive?
puts 'unload_overwrite_656_test: all passed'
