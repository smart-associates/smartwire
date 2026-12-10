# Regression test (#519): with local_data_dir set, the server's load log
# (default directory /tmp, outside local_data_dir) must not fail a load
# that the server has committed. The driver writes the log with the same
# base name inside local_data_dir, or skips it with a warning.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'stringio'
require 'tmpdir'

fails = 0
check = ->(cond, msg) { cond ? puts("  ok   #{msg}") : (fails += 1; warn "FAILED #{msg}") }
stream = lambda do |dir, name, kind, body|
  d = dir + "\0"
  [d.bytesize].pack('N') + d + name + "\0" + [kind].pack('N') + [body.bytesize].pack('N') + body + [0].pack('N')
end
run = lambda do |local, payload|
  c = SmartWire::Client.allocate
  c.instance_variable_set(:@local_data_dir, local)
  c.instance_variable_set(:@ext_refused, nil)
  io = StringIO.new(payload.b)
  c.instance_variable_set(:@s, io)
  c.send(:ext_receive_log_file)
  [c.instance_variable_get(:@ext_refused), io.eof?]
end

Dir.mktmpdir('sw519_') do |dir|
  # 1. Log directory outside local_data_dir: written inside it, no refusal.
  refused, eof = run.(dir, stream.('/tmp', 'SW519_T.SWTEST', 1, "log text\n"))
  check.(refused.nil?, "log outside local_data_dir does not fail the load (#{refused.inspect})")
  check.(eof, 'the log stream is read to its end')
  check.(File.read(File.join(dir, 'SW519_T.SWTEST.nzlog')) == "log text\n", 'log written inside local_data_dir')
  check.(!File.exist?('/tmp/SW519_T.SWTEST.nzlog'), 'nothing written in /tmp')

  # 2. Log that cannot be written (a symlink at the target): skipped, no refusal.
  File.symlink('/etc/hostname', File.join(dir, 'SW519_S.SWTEST.nzbad'))
  old = $stderr; $stderr = StringIO.new
  begin
    refused, eof = run.(dir, stream.('/tmp', 'SW519_S.SWTEST', 2, "bad\n"))
    err = $stderr.string
  ensure
    $stderr = old
  end
  check.(refused.nil? && eof, "unwritable log is skipped, not a load failure (#{refused.inspect})")
  # #656: the symlink name exists, so the log goes to a fresh name, never through the link.
  check.(err.include?('WARNING') && err.include?('SW519_S.SWTEST.nzbad.2') &&
         File.read(File.join(dir, 'SW519_S.SWTEST.nzbad.2')) == "bad\n",
         "a warning names the fresh log name (#{err.inspect})")
end

# 3. A refusal recorded before the log (a refused data file) stays.
Dir.mktmpdir('sw519_') do |dir|
  c = SmartWire::Client.allocate
  c.instance_variable_set(:@local_data_dir, dir)
  c.instance_variable_set(:@ext_refused, 'earlier refusal')
  c.instance_variable_set(:@s, StringIO.new(stream.('/tmp', 'X', 1, 'x').b))
  c.send(:ext_receive_log_file)
  check.(c.instance_variable_get(:@ext_refused) == 'earlier refusal', 'an earlier refusal is kept')
end

exit 1 if fails > 0
puts 'OK: #519 load log with local_data_dir'
