#!/usr/bin/env ruby
# Offline test for #862: a failed unload removes the file that the statement
# created by an exclusive create, so the same unload can run again. The name
# is removed only when it still points at the created file. A success keeps
# the file; overwrite mode never removes. With and without local_data_dir.
# A loopback TCPServer plays the appliance.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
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

def frame(type, body = ''.b) = type.b + "\xFF\xFF\xFF\xFF".b + body

# One unload statement. fail = the server ends it with an error 'E'.
def unload(dir, path, payload, overwrite, fail, tag: nil)
  server = TCPServer.new('127.0.0.1', 0)
  t = Thread.new do
    conn = server.accept
    conn.read(5)
    nil while conn.read(1) != "\0"
    conn.write(frame('u', ("\0" * 26) + [path.bytesize + 1].pack('N') + path.b + "\0"))
    conn.read(4)
    conn.write(frame('U', ("\0" * 4) + [1, payload.bytesize].pack('N N') + payload + [3].pack('N')))
    conn.write(frame('C', [tag.bytesize + 1].pack('N') + tag + "\0")) if tag
    if fail
      text = "ERROR: a value holds the delimiter\0"
      conn.write(frame('E', [text.bytesize].pack('N') + text))
    end
    conn.write(frame('Z', [0].pack('N')))
    conn.flush
    conn.read(1)
    conn.close
  end
  c = SmartWire::Client.send(:new)
  c.instance_variable_set(:@s, TCPSocket.new('127.0.0.1', server.addr[1]))
  c.instance_variable_set(:@host, 'fake.example')
  c.instance_variable_set(:@local_data_dir, dir)
  c.unload_overwrite = overwrite
  err = nil
  begin
    Timeout.timeout(10) { c.query('SELECT 1') }
  rescue SmartWire::Error, Timeout::Error => e
    err = e
  end
  t.join(5)
  [err, c]
ensure
  server&.close
end

Dir.mktmpdir('sw862_') do |dir|
  dir = File.realpath(dir)
  [dir, nil].each do |root|
    tag = root ? 'local_data_dir set' : 'no local_data_dir'
    target = File.join(dir, "out#{root ? 1 : 0}.csv")
    err, = unload(root, target, "a,b\n", false, true)
    check(err && err.message.include?('delimiter') && !err.message.include?('could not remove'),
          "#{tag}: the server error stays the error (#{err&.message})")
    check(!File.exist?(target), "#{tag}: the failed unload removed its file")
    err, = unload(root, target, "a,b\n", false, false)
    check(err.nil? && File.binread(target) == "a,b\n", "#{tag}: the same unload works now and keeps the file (#{err&.message})")
    File.delete(target)

    # a swapped name: the cleanup keeps the other file
    c = SmartWire::Client.allocate
    File.binwrite(target, 'partial')
    File.open(target) { |h| c.send(:ext_unl_record, h, target) }
    File.rename(target, "#{target}.orig") # not a delete: a freed inode can be reused for the new file
    File.binwrite(target, 'someone else')
    note = c.send(:ext_unl_cleanup)
    check(note.nil? && File.binread(target) == 'someone else', "#{tag}: a swapped name is not removed")
    File.delete(target)

    # two statements: the first unloads fine and its tag arrives, the second fails
    err, = unload(root, target, "a,b\n", false, true, tag: 'INSERT 0 1')
    check(err && File.exist?(target), "#{tag}: an error of a later statement keeps the earlier unload")
    File.delete(target) if File.exist?(target)

    # the parent directory is swapped after the open: the removal goes to the old directory
    sub = File.join(dir, "sub#{root ? 1 : 0}")
    Dir.mkdir(sub)
    c = SmartWire::Client.allocate
    File.binwrite(File.join(sub, 'out.csv'), 'partial')
    File.open(File.join(sub, 'out.csv')) { |h| c.send(:ext_unl_record, h, File.join(sub, 'out.csv')) }
    File.rename(sub, "#{sub}_moved")
    Dir.mkdir(sub)
    File.binwrite(File.join(sub, 'out.csv'), 'someone else')
    c.send(:ext_unl_cleanup)
    check(File.binread(File.join(sub, 'out.csv')) == 'someone else' && !File.exist?(File.join("#{sub}_moved", 'out.csv')),
          "#{tag}: a swapped parent directory: the old file goes, the new file stays")

    # overwrite mode: a failed unload keeps the file
    File.binwrite(target, "old\n")
    err, = unload(root, target, "n\n", true, true)
    check(err && File.exist?(target), "#{tag}: with unload_overwrite a failed unload keeps the file")
    File.delete(target)
  end
end

if $failures.zero?
  puts 'ok: unload_cleanup_862_test'
else
  warn "#{$failures} failure(s)"
  exit 1
end
