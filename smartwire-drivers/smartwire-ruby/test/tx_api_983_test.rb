#!/usr/bin/env ruby
# Test for #983, part 1: the transaction API and notices.
# - begin_transaction, commit, rollback, transaction { } and autocommit,
#   with the failed-transaction state of #237 (25P02 until ROLLBACK; COMMIT
#   of a failed transaction rolls back and raises 40000), as the Python and
#   JDBC drivers (#140).
# - autocommit = false: the driver sends BEGIN before the first statement,
#   and again after each commit or rollback.
# - A decode error (22021) is a client-side read error: it does not fail the
#   transaction (coordinator rule).
# - Notices: Client#notices holds the notices of the last call; on_notice
#   gets each notice as it arrives.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require_relative 'fake_nps_816'

SmartWire::Client.drain_seconds = 4

def notice(text) = msg('N', "NOTICE:  #{text}\n\0")
BAD_UTF8 = "ab\xE9cd".b

def varchar_desc = msg('T', [1].pack('s>') + "V\0" + [1043, -1, -1].pack('l> s> l>') + "\0")

def bad_tuple
  head = [0, 1, 0, 0, 0, 0, 4, 0, 1].pack('l>9')
  field = [SmartWire::Client::SW_VARCHAR, 40, 0, 0, 0, 0, 0, 0, 0].pack('l>9')
  rec = "\0\0\0\0".b + [BAD_UTF8.bytesize + 2].pack('v') + BAD_UTF8
  rec << "\0" if rec.bytesize.odd?
  msg('X', head + field) + msg('Y', [rec.bytesize].pack('l>') + rec)
end

# The fake follows the transaction like NPS: after an error inside a
# transaction it answers *ABORT STATE*, and COMMIT then rolls back.
class TxFake
  attr_reader :fake

  def initialize
    @in_tx = false
    @failed = false
    @fake = FakeNps.new { |sql, c, _f| c.write(answer(sql)) }
  end

  def seen = @fake.seen.reject { |s| s.start_with?('set ') }

  def answer(sql)
    up = sql.strip.upcase
    return done('BEGIN') + ready.tap { @in_tx = true; @failed = false } if up == 'BEGIN'
    return done('ROLLBACK') + ready.tap { @in_tx = false; @failed = false } if up == 'ROLLBACK'
    if up == 'COMMIT'
      was = @failed
      @in_tx = false
      @failed = false
      return was ? notice('transaction is aborted, COMMIT ignored') + done('COMMIT') + ready : done('COMMIT') + ready
    end
    return notice('current transaction is aborted') + done('*ABORT STATE*') + ready if @failed
    case up
    when 'FAIL'
      @failed = true if @in_tx
      server_error('ERROR:  division by zero')
    when 'NOTE' then notice('one') + notice('two') + row_desc + data_row(1) + done + ready
    when 'BAD' then varchar_desc + bad_tuple + done + ready
    else row_desc + data_row(1) + done + ready
    end
  end
end

t = TxFake.new
c = connect(t.fake)

# ---- defaults ---------------------------------------------------------------
check(c.autocommit == true, 'autocommit is true by default')
check(!c.in_transaction? && !c.transaction_failed?, 'no transaction at connect')
before = t.seen.size
c.commit
c.rollback
check(t.seen.size == before, "commit and rollback with no transaction send nothing: #{t.seen.last(2)}")

# ---- begin / commit ---------------------------------------------------------
c.begin_transaction
check(c.in_transaction?, 'begin_transaction opens a transaction')
begin
  c.begin_transaction
  check(false, 'a second begin_transaction must raise')
rescue SmartWire::Error => e
  check(e.message.include?('open'), "second begin: #{e.message}")
end
c.query('SELECT 1')
c.commit
check(!c.in_transaction?, 'commit ends the transaction')
check(t.seen.last(3) == %w[BEGIN SELECT\ 1 COMMIT], "begin, select, commit: #{t.seen.last(3)}")

# ---- rollback ---------------------------------------------------------------
c.begin_transaction
c.query('SELECT 1')
c.rollback
check(!c.in_transaction? && t.seen.last == 'ROLLBACK', "rollback sends ROLLBACK: #{t.seen.last}")

# ---- the failed state: 25P02 until rollback, commit raises 40000 ------------
c.begin_transaction
begin
  c.query('FAIL')
  check(false, 'FAIL must raise')
rescue SmartWire::Error => e
  check(e.message.include?('division by zero'), "server error: #{e.message}")
end
check(c.transaction_failed?, 'the transaction is failed after the error')
n = t.seen.size
begin
  c.query('SELECT 1')
  check(false, 'a statement in a failed transaction must raise')
rescue SmartWire::TransactionAbortedError => e
  check(e.sqlstate == '25P02', "25P02, got #{e.sqlstate}")
end
check(t.seen.size == n, 'the refused statement was not sent')
begin
  c.commit
  check(false, 'commit of a failed transaction must raise')
rescue SmartWire::TransactionRolledBackError => e
  check(e.sqlstate == '40000', "40000, got #{e.sqlstate}")
end
check(t.seen.last == 'ROLLBACK', "commit of a failed transaction sends ROLLBACK: #{t.seen.last}")
check(!c.in_transaction? && !c.transaction_failed?, 'no transaction after the failed commit')

# ---- transaction { } ---------------------------------------------------------
v = c.transaction { |conn| conn.query('SELECT 1').rows }
check(v == [['1']], "transaction returns the block value: #{v.inspect}")
check(t.seen.last(3) == %w[BEGIN SELECT\ 1 COMMIT], "transaction commits: #{t.seen.last(3)}")
begin
  c.transaction do |conn|
    conn.query('SELECT 1')
    raise ArgumentError, 'boom'
  end
  check(false, 'the block error must propagate')
rescue ArgumentError => e
  check(e.message == 'boom', 'the original error propagates')
end
check(t.seen.last == 'ROLLBACK' && !c.in_transaction?, "an error in the block rolls back: #{t.seen.last}")
# A non-local exit (break) is not a success: roll back.
c.transaction { |conn| conn.query('SELECT 1'); break }
check(t.seen.last == 'ROLLBACK', "a break out of the block rolls back: #{t.seen.last}")
# Nested: refused, nothing sent, the outer transaction stays.
c.transaction do |conn|
  n = t.seen.size
  begin
    conn.transaction { conn.query('SELECT 1') }
    check(false, 'a nested transaction must raise')
  rescue SmartWire::Error => e
    check(e.message.include?('nested') && t.seen.size == n, "nested refused, nothing sent: #{e.message}")
  end
end
check(t.seen.last == 'COMMIT', 'the outer transaction commits')
# A block that rescues a server error and returns: the commit raises 40000.
begin
  c.transaction do |conn|
    begin
      conn.query('FAIL')
    rescue SmartWire::Error
      nil
    end
    :done
  end
  check(false, 'a transaction with a failed statement must not read as committed')
rescue SmartWire::TransactionRolledBackError => e
  check(e.sqlstate == '40000', "40000 at the end of the block: #{e.sqlstate}")
end
check(!c.in_transaction?, 'no transaction after the rolled-back block')

# ---- 22021 does not fail the transaction ------------------------------------
c2 = connect(t.fake, char_varchar_encoding: 'utf8')
c2.transaction do |conn|
  begin
    conn.query('BAD')
    check(false, 'BAD must raise 22021')
  rescue SmartWire::CharDecodeError
    nil
  end
  check(!conn.transaction_failed?, 'a decode error does not fail the transaction')
  check(conn.query('SELECT 1').rows == [['1']], 'the next statement runs after 22021')
end
check(t.seen.last == 'COMMIT', "the commit after a 22021 sends COMMIT: #{t.seen.last}")
c2.close

# ---- autocommit = false -----------------------------------------------------
c.autocommit = false
check(t.seen.last == 'COMMIT', 'setting autocommit sends nothing')
n = t.seen.size
c.query('SELECT 1')
check(t.seen[n..] == ['BEGIN', 'SELECT 1'] && c.in_transaction?, "implicit BEGIN: #{t.seen[n..]}")
c.query('SELECT 1')
check(t.seen.size == n + 3, 'no second BEGIN inside the open transaction')
c.commit
n = t.seen.size
c.each_row('SELECT 1') { |_r| nil }
check(t.seen[n..] == ['BEGIN', 'SELECT 1'], "each_row opens the transaction too: #{t.seen[n..]}")
c.rollback
# A BEGIN, COMMIT or ROLLBACK text gets no extra BEGIN.
n = t.seen.size
c.query('BEGIN')
check(t.seen[n..] == ['BEGIN'], "no implicit BEGIN before BEGIN: #{t.seen[n..]}")
# autocommit = true while a transaction is open commits it (as JDBC).
c.autocommit = true
check(t.seen.last == 'COMMIT' && !c.in_transaction? && c.autocommit, 'autocommit = true commits')
n = t.seen.size
c.query('SELECT 1')
check(t.seen[n..] == ['SELECT 1'], 'autocommit again: no BEGIN')
c.close
c3 = connect(t.fake, autocommit: false)
n = t.seen.size
c3.query('SELECT 1')
check(t.seen[n..] == ['BEGIN', 'SELECT 1'], "connect(autocommit: false): #{t.seen[n..]}")
c3.rollback
c3.close
begin
  connect(t.fake, autocommit: 'no')
  check(false, 'autocommit must be true or false')
rescue SmartWire::Error => e
  check(e.message.include?('autocommit'), e.message)
end

# ---- notices ----------------------------------------------------------------
got = []
c4 = connect(t.fake, on_notice: ->(text) { got << text })
c4.query('NOTE')
check(c4.notices == ['NOTICE:  one', 'NOTICE:  two'], "notices of the call: #{c4.notices.inspect}")
check(got == ['NOTICE:  one', 'NOTICE:  two'], "on_notice got each notice: #{got.inspect}")
c4.query('SELECT 1')
check(c4.notices.empty?, 'the next call clears the notices')
c4.on_notice { |text| raise "handler bug #{text}" }
begin
  r = c4.query('NOTE')
  check(r.rows == [['1']], 'a failing handler does not break the statement')
rescue StandardError => e
  check(false, "a handler error must not break the statement: #{e.class}: #{e.message}")
end
check(c4.query('SELECT 1').rows == [['1']], 'the connection is in step after a handler error')
c4.on_notice(nil)
# The COMMIT-ignored notice reaches the caller too.
c4.begin_transaction
c4.query('FAIL') rescue nil
c4.instance_variable_set(:@tx_failed, false) # let COMMIT go out, as an unseen failure
begin
  c4.commit
  check(false, 'COMMIT ignored must raise')
rescue SmartWire::TransactionRolledBackError
  check(c4.notices.any? { |n| n.include?('COMMIT ignored') }, "commit-ignored notice kept: #{c4.notices.inspect}")
end
# At most 100 notices are kept: the oldest go first.
many = FakeNps.new { |_sql, s, _f| s.write((1..150).map { |i| notice("n#{i}") }.join + row_desc + data_row(1) + done + ready) }
c5 = connect(many)
c5.query('SELECT 1')
check(c5.notices.size == 100 && c5.notices.first == 'NOTICE:  n51', "100 newest notices: #{c5.notices.size} #{c5.notices.first}")
c5.close
many.close

# ---- (#1026 M2) a NUL byte in the SQL text: refused, nothing sent -------------------
# NPS reads the simple-query text up to the first NUL and runs the bytes
# after it as a NEW message: "x\0P....DROP TABLE v\0" was two statements.
# Every path (query, query_multi, do, each_row, and the implicit BEGIN of
# autocommit false) must refuse it before any byte goes out.
evil = "SELECT 1\0P\xFF\xFF\xFF\xFFDROP TABLE VICTIM".b
c4.query('SELECT 1')
[[:query], [:query_multi], [:do], [:each_row]].each do |m,|
  [true, false].each do |ac|
    c4.autocommit = ac
    n = t.seen.size
    begin
      m == :each_row ? c4.each_row(evil) { nil } : c4.public_send(m, evil)
      check(false, "#{m} with a NUL byte must raise")
    rescue SmartWire::Error => e
      check(e.message.include?('NUL'), "#{m}: #{e.message}")
    end
    check(t.seen.size == n, "#{m} (autocommit #{ac}): nothing was sent: #{t.seen[n..].inspect}")
    check(!c4.in_transaction?, "#{m} (autocommit #{ac}): no BEGIN went out")
  end
end
c4.autocommit = true
check(!t.seen.any? { |s| s.include?('VICTIM') }, 'the bytes after the NUL never reached the server')
check(c4.query('SELECT 1').rows == [['1']], 'the connection is in step after the refusal')

# ---- (#1026 M4) an interrupt inside the on_notice handler ----------------------------
# Ctrl-C (Thread#raise Interrupt) or Timeout.timeout while the handler runs.
# add_notice catches only StandardError, so the exception left the read of
# the answer, and the driver closed the socket while the statement still
# ran on the server (NPS 7.2 restarts). Now the driver cancels, reads the
# answer to 'Z', then raises the exception: the connection stays usable.
SmartWire::Client.drain_seconds = 3
nfake = FakeNps.new do |sql, sock, _f|
  if sql == 'STEP'
    sock.write(notice('step 1')); sock.flush
    sleep 1.0 # the statement still runs on the server
  end
  sock.write(row_desc + data_row(1) + done + ready)
end
cn = connect(nfake, on_notice: ->(_t) { sleep 0.3 }) # a handler that blocks briefly (a log write)
main = Thread.current
Thread.new { sleep 0.1; main.raise(Interrupt) }
err = begin; cn.query('STEP'); nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Interrupt), "Interrupt in the handler reaches the caller: #{err.inspect}")
check(!cn.closed? && !nfake.main_eof, 'Interrupt in the handler: the socket stayed open')
check(nfake.cancels.size == 1, "Interrupt in the handler: one cancel: #{nfake.cancels.size}")
check(!cn.closed? && cn.query('SELECT 1').rows == [['1']], 'Interrupt in the handler: the connection is in step')
err = begin; Timeout.timeout(0.15) { cn.query('STEP') }; nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Timeout::Error), "Timeout in the handler reaches the caller: #{err.inspect}")
check(!cn.closed? && !nfake.main_eof, 'Timeout in the handler: the socket stayed open')
check(!cn.closed? && cn.query('SELECT 1').rows == [['1']], 'Timeout in the handler: the connection is in step')
cn.close
# A handler that raises a non-StandardError itself, also for a notice that
# arrives DURING the drain: the drain keeps the exception and reads on.
twice = FakeNps.new do |_sql, sock, _f|
  sock.write(notice('one')); sock.flush
  sleep 0.3
  sock.write(notice('two')); sock.flush
  sleep 0.3
  sock.write(row_desc + data_row(1) + done + ready)
end
calls = 0
cn = connect(twice, on_notice: ->(_t) { calls += 1; raise Interrupt })
err = begin; cn.query('X'); nil; rescue Exception => e; e; end # rubocop:disable Lint/RescueException
check(err.is_a?(Interrupt) && calls == 2, "the handler's Interrupt reaches the caller after both notices: #{err.inspect} #{calls}")
check(!cn.closed? && !twice.main_eof, 'a handler raise during the drain: the socket stayed open')
cn.on_notice(nil)
check(!cn.closed? && cn.query('SELECT 1').rows == [['1']], 'a handler raise during the drain: the connection is in step')
cn.close
twice.close
nfake.close
SmartWire::Client.drain_seconds = 4

c4.close
t.fake.close
finish!
