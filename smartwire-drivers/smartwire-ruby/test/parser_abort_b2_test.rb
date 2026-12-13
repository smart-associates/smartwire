#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the external-table answer rules of batch B2 (bulk load):
# 1  PARSER ABORT: when the bad rows of a load reach MAXERRORS, the server
#    sends 'x', the log file 'e', then 'E' and 'Z' (live NPS 11.2). The
#    driver reads on to 'Z', raises the server error with its SQLSTATE and
#    keeps the connection. A raise at 'x' closed the socket mid-answer, and
#    a close mid-query restarts NPS 7.2 (#188).
# 2  An 'x' with no 'E' after it: a tag after it never reads as success.
# 3  CANCEL CLEANUP: a timeout during a load. The drain after the cancel
#    reads the frames of the external-table exchange (a log file 'e', 'x',
#    a late load request 'l') to 'Z'; the connection stays open.
# 4  A server log that cannot be written goes to the null device with a
#    WARNING, and the read goes on to the end of the log (#513).
# 6  WINDOWS CONTAINMENT: a \\?\ prefix goes before the resolve and after
#    it, so a '..' inside a verbatim path is normalised before the
#    inside-root check.
# 5  TRANSACTION GUARD: a timeout inside Client#transaction. The driver's
#    own ROLLBACK is sent (the guard is only for caller statements), and the
#    connection stays usable.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'stringio'
require 'tmpdir'
require 'fileutils'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4
LOGDIR = Dir.mktmpdir('rb_b2_x_')
at_exit { FileUtils.rm_rf(LOGDIR) }

def x_frame = 'x'.b + "\0\0\0\0".b + "\0\0\0\0".b

def log_frame(dir, name, kind = 1, body = "log\n")
  d = dir + "\0"
  'e'.b + "\0\0\0\0".b + [d.bytesize].pack('N') + d.b + name.b + "\0" + [kind].pack('N') +
    [body.bytesize].pack('N') + body.b + [0].pack('N')
end

MAXERR = 'ERROR:  External Table : count of bad input rows reached maxerrors limit'
LOAD = "INSERT INTO T SELECT * FROM EXTERNAL '/f' USING (REMOTESOURCE 'odbc')"

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end

def simple(sql, sock)
  case sql
  when /\Abegin\z/i then sock.write(done('BEGIN') + ready)
  when /\Arollback\z/i then sock.write(done('ROLLBACK') + ready)
  when /\Acommit\z/i then sock.write(done('COMMIT') + ready)
  when /\Aselect 7\z/i then sock.write(row_desc + data_row(7) + done + ready)
  else return false
  end
  true
end

# ---- 1 'x', 'e', 'E', 'Z': the server error, the connection stays ----------------
fake = FakeNps.new do |sql, sock, _f|
  next if simple(sql, sock)

  sock.write(x_frame + log_frame(LOGDIR, 'B2X') + msg('E', "#{MAXERR}\n\0") + ready)
end
c = connect(fake)
c.query('begin')
k, e = outcome { c.query(LOAD) }
check(k == :err && e.is_a?(SmartWire::Error) && e.message.include?('maxerrors'),
      "parser abort: the server error reaches the caller, got #{k} #{e.inspect}")
check(!c.closed? && c.transaction_failed?, "parser abort: the connection stays open and the transaction is failed (closed=#{c.closed?})")
check(File.read(File.join(LOGDIR, 'B2X.nzlog')) == "log\n", 'parser abort: the log file of the answer is read and written')
k, = outcome { c.rollback }
check(k == :ok, 'parser abort: ROLLBACK runs')
k, r = outcome { c.query('select 7') }
check(k == :ok && r.rows == [['7']], "parser abort: the next statement runs, got #{k} #{r.inspect}")
check(!fake.main_eof, 'parser abort: the driver never closed the socket')
c.close
fake.close
puts 'ok 1 parser abort: read on to Z, server error, connection kept'

# ---- 2 'x' and no 'E': a tag after it is no success -----------------------------
fake = FakeNps.new do |sql, sock, _f|
  next if simple(sql, sock)

  sock.write(x_frame + done('INSERT 0 2') + ready)
end
c = connect(fake)
k, e = outcome { c.query(LOAD) }
check(k == :err && e.message.include?('parser abort'), "x with no E: the call fails, got #{k} #{e.inspect}")
k, r = outcome { c.query('select 7') }
check(k == :ok && r.rows == [['7']] && !c.closed?, "x with no E: the connection stays usable, got #{k} #{r.inspect}")
c.close
fake.close
puts 'ok 2 an x with no E never reads as success'

# ---- 3 a timeout during a load: the drain reads the external-table frames ------
# 3a: after the cancel the server sends a log frame, 'x', the error and 'Z'.
# 3b: the server asks for the load file after the cancel ('l'): the driver
#     answers with the 12-byte EXTAB_SOCK_ERROR frame, then reads 'x', 'e',
#     'E' and 'Z'.
within(30, '3 a timeout during a load') do
frames = []
fake = FakeNps.new do |sql, sock, f|
  next if simple(sql, sock)

  f.wait_cancel(6)
  if sql.include?('late_l')
    sock.write('l'.b + "\0\0\0\0".b + "\0\0\0\0".b + "/f\0" + [1].pack('N'))
    sock.read(4) # the client version
    sock.write([0].pack('N') + [65_536].pack('N'))
    frames << sock.read(12)
  end
  sock.write(log_frame(LOGDIR, 'B2T') + x_frame + msg('E', "ERROR:  Query was cancelled.\n\0") + ready)
end
c = connect(fake)
c.query_timeout = 0.5
k, e = outcome { c.query(LOAD) }
check(k == :err && e.is_a?(SmartWire::QueryTimeoutError) && e.sqlstate == '57014',
      "3a: the timeout raises 57014, got #{k} #{e.inspect}")
check(!c.closed?, '3a: the drain read the log frame and x: the connection stays open')
check(!File.exist?(File.join(LOGDIR, 'B2T.nzlog')), '3a: the drain writes no client file')
c.query_timeout = 0
k, r = outcome { c.query('select 7') }
check(k == :ok && r.rows == [['7']], "3a: the next statement runs, got #{k} #{r.inspect}")
fake.forget_cancels
c.query_timeout = 0.5
k, e = outcome { c.query("#{LOAD} -- late_l") }
check(k == :err && e.is_a?(SmartWire::QueryTimeoutError), "3b: the timeout raises, got #{k} #{e.inspect}")
check(frames == [SmartWire::Client::EXT_LOAD_ERROR_FRAME], "3b: the late load request gets the 12-byte frame, got #{frames.inspect}")
check(!c.closed?, '3b: the connection stays open')
c.query_timeout = 0
k, r = outcome { c.query('select 7') }
check(k == :ok && r.rows == [['7']], "3b: the next statement runs, got #{k} #{r.inspect}")
check(!fake.main_eof, '3: the driver never closed the socket')
c.close
fake.close
end
puts 'ok 3 a timeout during a load: the drain reads the external-table frames to Z'

# ---- 4 a log that cannot be written: null device, WARNING, read to the end -----
class FullDisk
  def write(_data) = raise(Errno::ENOSPC, 'test')
  def close = nil
end
stream = lambda do |dir, name, chunks|
  d = dir + "\0"
  [d.bytesize].pack('N') + d + name + "\0" + [1].pack('N') +
    chunks.map { |b| [b.bytesize].pack('N') + b }.join + [0].pack('N') + 'NEXT'
end
cl = SmartWire::Client.allocate
cl.instance_variable_set(:@ext_refused, nil)
io = StringIO.new(stream.call(LOGDIR, 'B2F', %W[one\n two\n three\n]).b)
cl.instance_variable_set(:@s, io)
cl.define_singleton_method(:ext_open_log) { |_path| FullDisk.new }
old = $stderr
$stderr = StringIO.new
begin
  k, e = outcome { cl.send(:ext_receive_log_file) }
  err = $stderr.string
ensure
  $stderr = old
end
check(k == :ok, "4: a log write error is no error, got #{k} #{e.inspect}")
# The driver reads ahead: the rest is in its buffer and in the stream.
rest = cl.instance_variable_get(:@rbuf).to_s.byteslice(cl.instance_variable_get(:@rpos).to_i..).to_s + io.read.to_s
check(rest == 'NEXT', "4: the log stream is read to its end and no further (rest #{rest.inspect})")
check(err.include?('WARNING') && err.include?('B2F.nzlog') && err.include?('dropped'), "4: a WARNING names the log (#{err.inspect})")
check(cl.instance_variable_get(:@ext_refused).nil?, '4: no refusal is kept')
puts 'ok 4 a log that cannot be written goes to the null device'

# ---- 5 a timeout inside Client#transaction: the driver's own ROLLBACK -----------
within(30, '5 a timeout inside Client#transaction') do
fake = FakeNps.new do |sql, sock, f|
  next if simple(sql, sock)

  f.wait_cancel(6)
  sock.write(msg('E', "ERROR:  Query was cancelled.\n\0") + ready)
end
c = connect(fake)
c.query_timeout = 0.5
k, e = outcome { c.transaction { |t| t.query('insert into t values (1)') } }
check(k == :err && e.is_a?(SmartWire::QueryTimeoutError), "5: the timeout goes to the caller, got #{k} #{e.inspect}")
check(fake.seen.map(&:downcase).include?('rollback'), "5: the driver sent its own ROLLBACK (#{fake.seen.inspect})")
check(!c.in_transaction? && !c.closed?, '5: no transaction is left and the connection is open')
c.query_timeout = 0
k, r = outcome { c.query('select 7') }
check(k == :ok && r.rows == [['7']], "5: the connection stays usable, got #{k} #{r.inspect}")
c.close
fake.close
end
puts 'ok 5 a timeout inside transaction: ROLLBACK goes out, connection usable'

# ---- 6 a verbatim prefix goes before and after the resolve ----------------------
VP = '\\\\?\\'
check(SmartWire.plain_path("#{VP}C:\\x") == 'C:\\x' && SmartWire.plain_path("#{VP}UNC\\srv\\s") == '\\\\srv\\s',
      '6: plain_path drops the verbatim prefix')
Dir.mktmpdir('rb_b2_vp_') do |dir|
  root = File.realpath(dir)
  Dir.mkdir(File.join(root, 'in'))
  rp = begin
    SmartWire.real_plain("#{VP}#{root}/in/../in")
  rescue SystemCallError => e
    e
  end
  check(rp == File.join(root, 'in'), "6: real_plain resolves the .. of a verbatim path (#{rp.inspect})")
  cl = SmartWire::Client.allocate
  cl.instance_variable_set(:@local_data_dir, "#{VP}#{root}")
  cl.instance_variable_set(:@ext_refused, nil)
  got = cl.send(:checked_ext_path, "#{VP}#{root}/in/../in/f.txt")
  check(got == File.join(root, 'in', 'f.txt'), "6: a verbatim path inside the root is checked in its plain form (#{got.inspect})")
  got = cl.send(:checked_ext_path, "#{VP}#{root}/in/../../x.txt")
  check(got.nil? && cl.instance_variable_get(:@ext_refused).to_s.include?('outside'),
        "6: a '..' out of the root inside a verbatim path is refused (#{got.inspect})")
end
puts 'ok 6 a verbatim prefix goes before and after the resolve'

# ---- 7 a platform with File::NONBLOCK but no fcntl (Windows) ---------------------
# Ruby on Windows defines File::NONBLOCK but not Fcntl::F_GETFL. The Windows
# run of B2 found that every unload and every log write raised NameError
# there. A child Ruby removes the two Fcntl constants before it loads the
# driver, then opens a write target through the unload path.
Dir.mktmpdir('rb_b2_nofcntl_') do |dir|
  target = File.join(dir, 'out.txt')
  code = <<~RUBY
    require 'fcntl'
    Fcntl.send(:remove_const, :F_GETFL) if Fcntl.const_defined?(:F_GETFL)
    Fcntl.send(:remove_const, :F_SETFL) if Fcntl.const_defined?(:F_SETFL)
    $LOAD_PATH.unshift #{File.expand_path('../lib', __dir__).inspect}
    require 'smartwire'
    f = SmartWire::Client.allocate.send(:ext_open_new, #{target.inspect}, false, false)
    f.write('x')
    f.close
    print File.read(#{target.inspect})
  RUBY
  out = IO.popen([RbConfig.ruby, '-e', code], err: %i[child out], &:read)
  check($?.success? && out == 'x', "7: a write target opens with no Fcntl::F_GETFL (#{out.lines.first.to_s.chomp})")
end
puts 'ok 7 a platform with NONBLOCK but no fcntl writes its files'

# ---- 8 Windows: an open handle has dev 0, the name has the drive number ----------
# The Windows run of B2 showed: File#stat of an open file gives dev 0, and
# File.lstat of its name gives the drive number; the ino (file index) is the
# same. A dev compare refused every local_data_dir file on Windows, and the
# #862 cleanup kept the file of a failed unload. Only a Windows handle dev 0
# may differ; the ino must always be equal.
St = Struct.new(:dev, :ino) do
  def symlink? = false
end
Lnk = Struct.new(:dev, :ino) do
  def symlink? = true
end
cl8 = SmartWire::Client.allocate
win = lambda do |on|
  Gem.singleton_class.send(:define_method, :win_platform?) { on }
end
orig_win = Gem.method(:win_platform?)
begin
  win.call(true)
  check(cl8.send(:ext_same_file?, St.new(0, 42), St.new(2, 42)), '8: Windows: handle dev 0 and name dev 2 with one ino is the same file')
  check(!cl8.send(:ext_same_file?, St.new(0, 42), St.new(2, 43)), '8: Windows: another ino is another file')
  check(!cl8.send(:ext_same_file?, St.new(3, 42), St.new(2, 42)), '8: Windows: a handle dev that is not 0 must be equal')
  check(!cl8.send(:ext_same_file?, St.new(0, 0), St.new(2, 0)), '8: Windows: inode 0 on both sides with handle dev 0 is no proof: false')
  # pre and post both come from lstat of the name: their dev must be equal.
  check(cl8.send(:ext_unchanged?, St.new(0, 42), St.new(2, 42), St.new(2, 42)), '8: Windows: handle dev 0, pre and post dev 2: unchanged')
  check(!cl8.send(:ext_unchanged?, St.new(0, 42), St.new(2, 42), St.new(3, 42)), '8: Windows: pre dev 3, post dev 2: changed')
  check(!cl8.send(:ext_unchanged?, St.new(0, 42), Lnk.new(2, 42), nil), '8: a symbolic link after the open: changed')
  win.call(false)
  check(!cl8.send(:ext_same_file?, St.new(0, 42), St.new(2, 42)), '8: not Windows: dev 0 and dev 2 are two files')
  check(cl8.send(:ext_same_file?, St.new(2, 42), St.new(2, 42)), '8: not Windows: equal dev and ino is the same file')
ensure
  Gem.singleton_class.send(:define_method, :win_platform?, &orig_win)
end
puts 'ok 8 Windows: an open handle with dev 0 is the same file as its name'

finish!
