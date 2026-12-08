#!/usr/bin/env ruby
# Test for #252: the answer to a COMMIT sent as SQL text.
# 1. The server answers COMMIT with the tag ROLLBACK (a server-side abort
#    that the driver did not see). The driver reported success. It must
#    raise TransactionRolledBackError (SQLSTATE 40000).
# 2. The connection is lost before the COMMIT tag arrives. The server may
#    have committed: the driver must raise CommitOutcomeUnknownError
#    (SQLSTATE 08007), never "rolled back" and never success.
# 3. A COMMIT tag that arrived before the loss means committed.
# 4. The statement scan must never invent a 40000 or an 08007: literals,
#    nested comments and procedure bodies do not split statements.
#
# Offline: a loopback fake appliance answers each query by script.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$stderr.sync = true
$failures = 0
Thread.new { sleep 120; warn 'FAILED: watchdog: the test did not end in 120 s'; exit!(1) }
SmartWire::Client.drain_seconds = 3

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

def tag(t) = msg('C', "#{t}\0")

def rows(col, *vals)
  msg('T', [1].pack('s>') + "#{col}\0" + [23, 4, -1].pack('l> s> l>') + "\0") +
    vals.map { |v| msg('D', "\x80".b + [4 + v.bytesize].pack('l>') + v) }.join +
    msg('C', "SELECT\0")
end

Z = msg('Z')

# One fake appliance per scenario. The script maps a SQL text to the answer
# bytes, or to a lambda(sock) for a special answer (close the socket).
class FakeNps
  attr_reader :port, :seen

  def initialize(script)
    @script = script
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @seen = []
    @thread = Thread.new { serve }
  end

  def close
    @server.close rescue nil
    @thread.kill
  end

  private

  def serve
    loop do
      c = @server.accept
      head = c.read(8)
      if head && head.unpack('l>l>') == [16, 80_877_102]
        Thread.new { c.read(8); c.close }
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def main_conn(c, head)
    buf = head
    loop do
      n = buf.unpack1('N')
      payload = buf[4..] + c.read(n - buf.bytesize)
      buf = ''.b
      break if payload.unpack1('n') == 1000

      c.write('N')
      buf = c.read(4)
    end
    c.write('R' + [0].pack('N') + msg('K', [7, 9].pack('l>l>')) + Z)
    loop do
      break if c.read(1).nil?

      c.read(4)
      sql = +''.b
      while (ch = c.read(1)) != "\0"
        return if ch.nil?

        sql << ch
      end
      if sql.start_with?('set ')
        c.write(tag('SET VARIABLE') + Z)
        next
      end
      @seen << sql
      a = @script.fetch(sql) { tag(sql.split.first.upcase) + Z }
      a.respond_to?(:call) ? a.call(c) : c.write(a)
    end
  rescue IOError, SystemCallError
    nil
  end
end

def connect(fake) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')

def outcome
  [:ok, yield]
rescue Exception => e # rubocop:disable Lint/RescueException
  [:err, e]
end

def sqlstate(e) = e.respond_to?(:sqlstate) ? e.sqlstate : nil

# Answer with these bytes, then close the socket (the link is lost).
def then_close(bytes = '')
  lambda do |s|
    s.write(bytes) unless bytes.empty?
    s.close
  end
end

# 0. The statement scan (public for tests).
heads = ->(s) { SmartWire.statement_heads(s) }
check(heads.call('commit') == %w[COMMIT], "scan: commit, got #{heads.call('commit').inspect}")
check(heads.call("insert into T values ('a;commit'); commit work;") == %w[INSERT COMMIT],
      "scan: a literal must not split, got #{heads.call("insert into T values ('a;commit'); commit work;").inspect}")
check(heads.call("select 'it''s; commit' as \"x;commit\"") == %w[SELECT],
      'scan: doubled quotes and quoted identifiers must not split')
check(heads.call("select 'a\\'; commit") == %w[SELECT COMMIT],
      "scan: a backslash is no escape on NPS, got #{heads.call("select 'a\\'; commit").inspect}")
check(heads.call('/* a /* b */ commit; */ rollback') == %w[ROLLBACK],
      "scan: a nested comment must not split, got #{heads.call('/* a /* b */ commit; */ rollback').inspect}")
check(heads.call("-- commit;\nrollback") == %w[ROLLBACK], 'scan: a -- comment must not split')
check(heads.call(' ; ;; ').empty?, 'scan: empty statements give no head')
proc_sql = "create or replace procedure SW252_P() returns int4 language nzplsql as BEGIN_PROC\n" \
           "BEGIN\n  commit; rollback; RETURN 1;\nEND;\nEND_PROC; commit"
check(heads.call(proc_sql) == %w[CREATE COMMIT],
      "scan: a procedure body is one statement, got #{heads.call(proc_sql).inspect}")
check(heads.call("create procedure P() returns int4 language nzplsql as begin_proc begin\nreturn 1; end; end_proc") == %w[CREATE],
      'scan: CREATE PROCEDURE in lower case')
check(heads.call('alter table T add column begin_proc int; commit').nil?,
      'scan: BEGIN_PROC outside CREATE PROCEDURE is unsure (nil)')
check(heads.call("select 'open").nil?, 'scan: an unterminated literal is unsure (nil)')
check(heads.call('/* open /* x */').nil?, 'scan: an unterminated nested comment is unsure (nil)')
check(heads.call("create procedure P() as begin_proc begin; end;").nil?, 'scan: BEGIN_PROC without END_PROC is unsure (nil)')
puts 'ok #252 statement scan: literals, nested comments, procedure bodies'

# 1. COMMIT answered with the tag ROLLBACK raises 40000.
script = {
  'commit' => tag('ROLLBACK') + Z,
  'COMMIT WORK' => tag('ROLLBACK') + Z,
  'insert into T values (1); commit' => tag('INSERT 0 1') + tag('ROLLBACK') + Z,
  'rollback; /* x */ commit' => tag('ROLLBACK') + tag('ROLLBACK') + Z,
  'commit; rollback' => tag('COMMIT') + tag('ROLLBACK') + Z,
  '/* a /* b */ commit */ rollback' => tag('ROLLBACK') + Z,
  "select 'x; commit' as a; rollback" => rows('A', 'x; commit') + tag('ROLLBACK') + Z,
  'select 42' => rows('A', '42') + Z
}
fake = FakeNps.new(script)
c = connect(fake)
c.query('begin')
k, e = outcome { c.query('commit') }
check(k == :err && e.is_a?(SmartWire::TransactionRolledBackError) && sqlstate(e) == '40000' &&
      e.message.include?('rolled back, not committed'),
      "rollback tag: COMMIT answered with ROLLBACK must raise 40000, got #{k} #{e.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "rollback tag: the session is idle after the 40000, got #{k} #{r.inspect}")
check(!fake.seen.include?('ROLLBACK'), "rollback tag: no extra ROLLBACK is needed, seen #{fake.seen}")
c.query('begin')
k, e = outcome { c.query('COMMIT WORK') }
check(k == :err && sqlstate(e) == '40000', "rollback tag: COMMIT WORK must raise 40000, got #{k} #{e.inspect}")
c.query('begin')
k, e = outcome { c.query_multi('insert into T values (1); commit') }
check(k == :err && sqlstate(e) == '40000' && e.results&.size == 1 && e.results[0].update_count == 1,
      "rollback tag: COMMIT as the 2nd statement must raise 40000 with the earlier results, got #{k} #{e.inspect}")
k, e = outcome { c.query('rollback; /* x */ commit') }
check(k == :err && sqlstate(e) == '40000', "rollback tag: two ROLLBACK tags for one ROLLBACK must raise 40000, got #{k} #{e.inspect}")
k, e = outcome { c.query('commit; rollback') }
check(k == :ok, "rollback tag: COMMIT then ROLLBACK, each with its own tag, is success, got #{k} #{e.inspect}")
k, e = outcome { c.query('/* a /* b */ commit */ rollback') }
check(k == :ok, "rollback tag: a COMMIT inside a nested comment must not invent a 40000, got #{k} #{e.inspect}")
k, e = outcome { c.query_multi("select 'x; commit' as a; rollback") }
check(k == :ok && e.size == 2, "rollback tag: a COMMIT inside a literal must not invent a 40000, got #{k} #{e.inspect}")
c.close
fake.close
puts 'ok #252 COMMIT answered with ROLLBACK raises 40000; comments and literals invent nothing'

# 2. The link is lost before the COMMIT tag: the outcome is unknown (08007).
script = {
  'commit' => then_close,
  'begin; insert into T values (1); commit' => then_close(tag('BEGIN') + tag('INSERT 0 1')),
  'select 42' => then_close,
  'commit;' => then_close(tag('COMMIT')),
  'insert into T values (1); commit' => then_close(tag('INSERT 0 1') + tag('COMMIT')),
  'commit; select 42' => then_close(tag('COMMIT')),
  'insert into T values (2); commit' => then_close(tag('INSERT 0 1') + tag('ROLLBACK')),
  proc_sql.sub('; commit', '') => then_close
}
fake = FakeNps.new(script)
c = connect(fake)
c.query('begin')
k, e = outcome { c.query('commit') }
check(k == :err && e.is_a?(SmartWire::CommitOutcomeUnknownError) && e.is_a?(SmartWire::Error) &&
      sqlstate(e) == '08007' && e.message.include?('commit outcome unknown'),
      "lost: a lost link before the COMMIT tag must raise 08007, got #{k} #{e.inspect}")
n = fake.seen.size
k, e = outcome { c.query('commit') }
check(k == :err && sqlstate(e).nil? && e.message.include?('connection is closed'),
      "lost: a COMMIT on a closed connection is never sent and is not 08007, got #{k} #{e.inspect}")
check(fake.seen.size == n, "lost: nothing may be sent on a closed connection, seen #{fake.seen}")
c = connect(fake)
k, e = outcome { c.query('begin; insert into T values (1); commit') }
check(k == :err && sqlstate(e) == '08007', "lost: a multi-statement COMMIT with no tag must raise 08007, got #{k} #{e.inspect}")
c = connect(fake)
k, e = outcome { c.query('select 42') }
check(k == :err && sqlstate(e).nil? && !e.message.include?('commit outcome'),
      "lost: a lost link without a COMMIT is a plain error, got #{k} #{e.inspect}")
c = connect(fake)
k, e = outcome { c.query_multi(proc_sql.sub('; commit', '')) }
check(k == :err && sqlstate(e).nil?, "lost: a COMMIT inside a procedure body must not give 08007, got #{k} #{e.inspect}")
# 3. The COMMIT tag arrived, then the link was lost: committed.
c = connect(fake)
k, r = outcome { c.query_multi('commit;') }
check(k == :ok && r.size == 1 && r[0].tag == 'COMMIT', "lost: the COMMIT tag before the loss means committed, got #{k} #{r.inspect}")
c = connect(fake)
k, r = outcome { c.query_multi('insert into T values (1); commit') }
check(k == :ok && r.size == 2, "lost: every tag before the loss means done, got #{k} #{r.inspect}")
c = connect(fake)
k, e = outcome { c.query_multi('commit; select 42') }
check(k == :err && sqlstate(e).nil? && e.results&.size == 1,
      "lost: a later statement lost after the COMMIT tag is a plain error with the COMMIT result, got #{k} #{e.inspect}")
c = connect(fake)
k, e = outcome { c.query_multi('insert into T values (2); commit') }
check(k == :err && sqlstate(e) == '40000', "lost: a ROLLBACK tag before the loss is 40000, got #{k} #{e.inspect}")
fake.close
puts 'ok #252 lost link before the COMMIT tag raises 08007; a tag before the loss decides'

if $failures.zero?
  puts 'ALL PASS commit_outcome_252_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
