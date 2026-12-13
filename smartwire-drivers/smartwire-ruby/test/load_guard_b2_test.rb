#!/usr/bin/env ruby
# frozen_string_literal: true

# Test for the guards of the bulk load (batch B2). Each guard fires here,
# and each case checks that the dangerous action did not happen.
# 1  During the INSERT the driver serves only the helper's own file: a
#    request for another file gets the EXTAB_SOCK_ERROR frame, no byte of
#    that file goes out, and the load fails and rolls back.
# 2  An unload during the load is refused: nothing is written.
# 3  A server log outside the work directory is refused: nothing is
#    written there, and the load fails.
# 4  The work directory has mode 0700 and the file 0600; with
#    local_data_dir the directory is inside it.
# 5  LOCAL_DATA_DIR LOGS OFF LINUX: with no descriptor walk (Windows,
#    macOS) the log of the load still goes into the work directory, so one
#    bad row with max_errors 0 gives the bad-rows error that names it.
# 6  A failed delete of the work directory is a WARNING.
# 7  CANCEL CLEANUP: a timeout mid-INSERT; the server then sends a log
#    frame and the error. The work directory stays until the drain ends,
#    then goes; the connection stays open; the table does not stay.
# 8  Client#cancel from another thread mid-INSERT: the same.
# 9  LOG PRIVACY: INFO has the counts, DEBUG the server reason; no WARNING
#    and no exception text holds a value of a row.
# 10 A pool lease loads through its Client and refuses after the checkin.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'tmpdir'
require 'stringio'
require 'logger'
require_relative 'fake_load_b2'

ENV['TMPDIR'] = Dir.mktmpdir('rb_b2_guard_')
at_exit { FileUtils.rm_rf(ENV['TMPDIR']) }
SmartWire::Client.drain_seconds = 4
S = 'ADMIN'

def work_dirs(root = Dir.tmpdir) = Dir.glob(File.join(root, 'smartwire-load-*'))

def raised(klass, part = nil)
  yield
  nil
rescue Exception => e # rubocop:disable Lint/RescueException
  e.is_a?(klass) && (part.nil? || e.message.include?(part)) ? e : (warn("  (got #{e.class}: #{e.message})") && nil)
end

def stderr_of
  old = $stderr
  $stderr = StringIO.new
  yield
  $stderr.string
ensure
  $stderr = old
end

def file_of(sql) = sql[/EXTERNAL '([^']*)'/, 1]
def logdir_of(sql) = sql[/LOGDIR '([^']*)'/, 1]

SECRET = File.join(Dir.mktmpdir('rb_b2_secret_'), 'secret.txt')
File.write(SECRET, "TOP-SECRET\n")

# ---- 1 only the helper's own file ------------------------------------------------
fake = FakeLoad.new
fake.insert_hook = lambda do |_sql, sock, f|
  data = f.read_file(sock, SECRET)
  f.files << data if data
  sock.write(f.x_frame + msg('E', "ERROR:  Transaction rolled back by client\n\0") + ready)
  true
end
c = connect_load(fake)
e = raised(SmartWire::Error, 'the load helper sent the file') { c.load_rows('icx_rb_b2_g1', [[1]], columns: ['a']) }
check(e && e.message.include?(SECRET), "1: a request for another file is refused (#{e&.message.inspect})")
check(fake.files.empty? && fake.frames == [SmartWire::Client::EXT_LOAD_ERROR_FRAME], '1: no byte of the other file went out, only the error frame')
check(!fake.tables.key?("#{S}.ICX_RB_B2_G1") && !c.closed? && c.query('select 7').rows == [['7']], '1: the load rolled back, the connection works')
# The same with local_data_dir set: the other file is inside the root, and still refused.
Dir.mktmpdir('rb_b2_root_') do |root|
  inside = File.join(root, 'other.txt')
  File.write(inside, "x\n")
  fake.frames.clear
  fake.insert_hook = lambda do |_sql, sock, f|
    data = f.read_file(sock, inside)
    f.files << data if data
    sock.write(f.x_frame + msg('E', "ERROR:  Transaction rolled back by client\n\0") + ready)
    true
  end
  c2 = connect_load(fake, local_data_dir: root)
  e = raised(SmartWire::Error, 'the load helper sent the file') { c2.load_rows('icx_rb_b2_g1', [[1]], columns: ['a']) }
  check(e && fake.files.empty?, '1: with local_data_dir, another file inside the root is refused too')
  c2.close
end
c.close
fake.close
puts 'ok 1 only the helper file is served'

# ---- 2 no unload during the load -------------------------------------------------
Dir.mktmpdir('rb_b2_unl_') do |dir|
  target = File.join(dir, 'unload.txt')
  fake = FakeLoad.new
  fake.insert_hook = lambda do |sql, sock, f|
    f.read_file(sock, file_of(sql))
    sock.write('u'.b + "\0\0\0\0".b + ("\0" * 26).b + [target.bytesize + 1].pack('N') + target.b + "\0")
    sock.read(4) # the ack
    sock.write('U'.b + "\0\0\0\0".b + "\0\0\0\0".b + [1, 6].pack('NN') + 'leaked' + [3].pack('N'))
    sock.write(done('INSERT 0 1') + ready)
    true
  end
  c = connect_load(fake)
  e = raised(SmartWire::Error, 'unload refused') { c.load_rows('icx_rb_b2_g2', [[1]], columns: ['a']) }
  check(e && !File.exist?(target), "2: an unload during the load is refused and writes nothing (#{e&.message.inspect})")
  check(!fake.tables.key?("#{S}.ICX_RB_B2_G2") && c.query('select 7').rows == [['7']], '2: the load rolled back, the connection works')
  c.close
  fake.close
end
puts 'ok 2 no unload during the load'

# ---- 3 logs only into the work directory ------------------------------------------
Dir.mktmpdir('rb_b2_logout_') do |dir|
  fake = FakeLoad.new
  name = 'OUT'
  fake.insert_hook = lambda do |sql, sock, f|
    f.read_file(sock, file_of(sql))
    sock.write(f.log_frame(dir, name, "log\n") + done('INSERT 0 1') + ready)
    true
  end
  c = connect_load(fake)
  e = raised(SmartWire::Error, 'outside the work directory') { c.load_rows('icx_rb_b2_g3', [[1]], columns: ['a']) }
  check(e && Dir.children(dir).empty?, "3: a log outside the work directory is refused and not written (#{e&.message.inspect})")
  check(!fake.tables.key?("#{S}.ICX_RB_B2_G3"), '3: the load rolled back')
  # A log name that leaves the work directory.
  fake.insert_hook = lambda do |sql, sock, f|
    f.read_file(sock, file_of(sql))
    sock.write(f.log_frame(logdir_of(sql), "../#{File.basename(dir)}/ESC", "log\n") + done('INSERT 0 1') + ready)
    true
  end
  e = raised(SmartWire::Error, 'outside the work directory') { c.load_rows('icx_rb_b2_g3', [[1]], columns: ['a']) }
  check(e && Dir.children(dir).empty?, '3: a log name with .. is refused')
  c.close
  fake.close
end
puts 'ok 3 logs only into the work directory'

# ---- 4 modes and local_data_dir ------------------------------------------------------
Dir.mktmpdir('rb_b2_ldd_') do |root|
  modes = nil
  fake = FakeLoad.new
  fake.insert_hook = lambda do |sql, sock, f|
    path = file_of(sql)
    modes = [File.stat(File.dirname(path)).mode & 0o777, File.stat(path).mode & 0o777, File.dirname(File.dirname(path))]
    false # the normal answer follows
  end
  c = connect_load(fake, local_data_dir: root)
  r = c.load_rows('icx_rb_b2_g4', [[1]], columns: ['a'])
  if Gem.win_platform?
    # Windows has no POSIX mode bits: Ruby derives 0755 and 0644 from the
    # file attributes. The ACL of the parent folder protects the files there.
    check(r.inserted == 1 && modes, "4: Windows: the load ran in a work directory (#{modes.inspect}); no POSIX mode to check")
  else
    check(r.inserted == 1 && modes && modes[0] == 0o700 && modes[1] == 0o600, "4: the directory is 0700, the file 0600 (#{modes.inspect})")
  end
  check(modes[2] == File.realpath(root) && work_dirs(root).empty?, '4: the work directory is inside local_data_dir, and is gone after')
  c.close
  fake.close
end
puts 'ok 4 modes and local_data_dir'

# ---- 5 local_data_dir with no descriptor walk: the log still counts -------------
Dir.mktmpdir('rb_b2_nowalk_') do |root|
  fake = FakeLoad.new
  c = connect_load(fake, local_data_dir: root)
  c.define_singleton_method(:ext_walk_open) { |*_a| nil }
  c.define_singleton_method(:ext_fd_real_path) { |*_a| nil }
  e = raised(SmartWire::BadRowsError) { c.load_rows('icx_rb_b2_g5', [[1, 'x'], [2, 'BAD']], columns: %w[k v]) }
  check(e && e.bad_rows.size == 1 && e.message.include?('row 2 (column V'),
        "5: with no secure walk the bad-rows error still names the row (#{e&.message.inspect})")
  check(work_dirs(root).empty?, '5: no work directory is left')
  c.close
  fake.close
end
puts 'ok 5 LOCAL_DATA_DIR LOGS OFF LINUX'

# ---- 6 a failed delete of the work directory is a WARNING -----------------------
fake = FakeLoad.new
c = connect_load(fake)
module FileUtils
  class << self
    alias_method :b2_remove_entry, :remove_entry
    def remove_entry(path, *a)
      raise Errno::EACCES, path if $b2_fail_remove

      b2_remove_entry(path, *a)
    end
  end
end
$b2_fail_remove = true
out = stderr_of { c.load_rows('icx_rb_b2_g6', [[1]], columns: ['a']) }
$b2_fail_remove = false
left = work_dirs
check(out.include?('WARNING') && out.include?('cannot remove the temporary directory') && left.size == 1,
      "6: a failed delete is a WARNING (#{out.inspect})")
left.each { |d| FileUtils.rm_rf(d) }
c.close
fake.close
puts 'ok 6 a failed delete is a WARNING'

# ---- 7 a timeout mid-INSERT: the drain, then the cleanup --------------------------
within(30, '7 a timeout mid-INSERT') do
fake = FakeLoad.new
seen_dir = nil
fake.insert_hook = lambda do |sql, sock, f|
  f.read_file(sock, file_of(sql))
  f.nps.wait_cancel(6)
  seen_dir = Dir.exist?(logdir_of(sql)) # the work directory is still there during the drain
  sock.write(f.log_frame(logdir_of(sql), 'LOAD', "log\n") + msg('E', "ERROR:  Query was cancelled.\n\0") + ready)
  true
end
c = connect_load(fake)
c.query_timeout = 0.5
e = raised(SmartWire::QueryTimeoutError) { c.load_rows('icx_rb_b2_g7', [[1]], columns: ['a']) }
check(e && e.sqlstate == '57014', "7: the timeout raises 57014 (#{e.inspect})")
check(seen_dir == true && work_dirs.empty?, '7: the work directory stays during the drain and is gone after it')
check(!c.closed? && !fake.tables.key?("#{S}.ICX_RB_B2_G7"), '7: the connection is open and the table does not stay')
c.query_timeout = 0
check(c.query('select 7').rows == [['7']] && !fake.nps.main_eof, '7: the connection works; the socket never closed')
c.close
fake.close
end
puts 'ok 7 CANCEL CLEANUP after a timeout'

# ---- 8 Client#cancel mid-INSERT ------------------------------------------------------
within(30, '8 Client#cancel mid-INSERT') do
fake = FakeLoad.new
log_seen = nil
fake.insert_hook = lambda do |sql, sock, f|
  f.read_file(sock, file_of(sql))
  f.nps.wait_cancel(6)
  sock.write(f.log_frame(logdir_of(sql), 'LOAD', "log\n"))
  sleep 0.2
  log_seen = File.exist?(File.join(logdir_of(sql), 'LOAD.nzlog'))
  sock.write(msg('E', "ERROR:  Query was cancelled.\n\0") + ready)
  true
end
c = connect_load(fake)
th = Thread.new { sleep 0.5; c.cancel }
e = raised(SmartWire::Error, 'cancelled') { c.load_rows('icx_rb_b2_g8', [[1]], columns: ['a']) }
th.join
check(e && e.sqlstate == '57014' && log_seen == true, "8: the cancel error, the log went into the work directory (#{e.inspect})")
check(work_dirs.empty? && !c.closed? && c.query('select 7').rows == [['7']], '8: no work directory is left, the connection works')
c.close
fake.close
end
puts 'ok 8 CANCEL CLEANUP after Client#cancel'

# ---- 9 log privacy ---------------------------------------------------------------------
fake = FakeLoad.new
c = connect_load(fake)
log = StringIO.new
SmartWire.logger = Logger.new(log)
SmartWire.logger.level = Logger::DEBUG
out = stderr_of { c.load_rows('icx_rb_b2_g9', [[1, 'secret-1'], [2, 'BAD'], [3, 'secret-3']], columns: %w[k v], max_errors: 1) }
e = nil
out2 = stderr_of { e = raised(SmartWire::BadRowsError) { c.load_rows('icx_rb_b2_g9', [[4, 'BAD']]) } }
SmartWire.logger = nil
text = log.string
check(text.include?('3 rows sent, 2 inserted, 1 rejected') && text.include?('INFO'), '9: INFO has the counts')
check(text.include?('DEBUG') && text.include?('bad value, "BAD"'), '9: DEBUG has the server reason')
check(!text.match?(/INFO.*BAD/) && !out.include?('"BAD"') && !out.include?('bad value') && !out.include?('secret'),
      "9: no WARNING or INFO line holds a value (#{out.inspect})")
check(e && !e.message.include?('bad value') && !e.message.include?('"BAD"') && !out2.include?('bad value'),
      "9: the exception text holds no server reason (#{e&.message.inspect})")
# SERVER REASON CLASS v2: a letters-only value inside the server reason
# ('Bad numeric value Smith in column 3') reaches no WARNING line and no
# exception text; it stays in bad_rows.
fake.log_body_hook = ->(body) { body.gsub('bad value, "BAD"[|]', 'Bad numeric value Smith in column 3') }
r = nil
out3 = stderr_of { r = c.load_rows('icx_rb_b2_g9', [[5, 'x'], [6, 'BAD']], columns: %w[k v], max_errors: 1) }
check(r && r.rejected == 1 && r.bad_rows.first[:reason].include?('Smith'), "9: Smith is in bad_rows (#{r&.bad_rows.inspect})")
check(out3.include?('WARNING') && !out3.include?('Smith'), "9: the WARNING line holds no Smith (#{out3.inspect})")
e = nil
out4 = stderr_of { e = raised(SmartWire::BadRowsError) { c.load_rows('icx_rb_b2_g9', [[7, 'BAD']]) } }
check(e && !e.message.include?('Smith') && !out4.include?('Smith') && e.bad_rows.first[:reason].include?('Smith'),
      "9: the exception text holds no Smith (#{e&.message.inspect})")
c.close
fake.close
puts 'ok 9 log privacy'

# ---- 10 a pool lease --------------------------------------------------------------------
fake = FakeLoad.new
pool = SmartWire::Pool.new(size: 1, host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')
r = pool.with { |l| l.load_rows('icx_rb_b2_g10', [[1]], columns: ['a']) }
check(r.inserted == 1, '10: a lease loads')
lease = pool.checkout
pool.checkin(lease)
n = fake.statements.size
check(raised(SmartWire::Error, 'checked in') { lease.load_rows('icx_rb_b2_g10', [[1]]) } && fake.statements.size == n,
      '10: a checked-in lease refuses the load and sends nothing')
check(raised(SmartWire::Error, 'checked in') { SmartWire::Load.load_rows(lease, 'icx_rb_b2_g10', [[1]]) }, '10: also through SmartWire::Load')
pool.close
fake.close
puts 'ok 10 pool lease'

check(work_dirs.empty?, "no work directory is left (#{work_dirs.inspect})")
finish!
