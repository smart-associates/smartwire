#!/usr/bin/env ruby
# Test for #298 (follow-ups from the review of PR #294), query path:
# 1. A later unanswered ROLLBACK must not turn a COMMIT that the server
#    answered into 08007 "outcome unknown".
# 3. A "COMMIT ignored" notice that is still set at ReadyForQuery, after a
#    COMMIT tag, gives 40000.
# 5. A link lost after every tag but before ReadyForQuery is success only
#    when no transaction is open.
# 7. rollback_needed? skips comments, as first_keyword? does.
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

# 1. COMMIT answered, then the link is lost before the tag of a later
# ROLLBACK: the COMMIT is done. Never 08007 for it.
script = {
  'commit; begin; rollback' => then_close(tag('COMMIT') + tag('BEGIN')),
  'commit' => then_close, # control: no COMMIT tag at all is still 08007
  'commit; commit' => then_close(tag('COMMIT'))
}
fake = FakeNps.new(script)
c = connect(fake)
k, e = outcome { c.query('commit; begin; rollback') }
check(k == :err && !e.is_a?(SmartWire::CommitOutcomeUnknownError) && sqlstate(e) != '08007',
      "item 1: a lost ROLLBACK tag after the COMMIT tag must not give 08007, got #{k} #{e.inspect}")
check(k == :err && e.respond_to?(:results) && e.results&.map(&:tag) == %w[COMMIT BEGIN],
      "item 1: the error must carry the results of the statements that ran, got #{e.respond_to?(:results) ? e.results.inspect : 'none'}")
c = connect(fake)
k, e = outcome { c.query('commit') }
check(k == :err && sqlstate(e) == '08007', "item 1: no COMMIT tag must still give 08007, got #{k} #{e.inspect}")
c = connect(fake)
k, e = outcome { c.query('commit; commit') }
check(k == :err && sqlstate(e) == '08007', "item 1: fewer COMMIT tags than COMMITs must still give 08007, got #{k} #{e.inspect}")
fake.close
puts 'ok #298 item 1: 08007 only when COMMIT tags are fewer than COMMIT statements'

# 3. The notice "COMMIT ignored" comes AFTER the COMMIT tag, before ReadyForQuery.
notice = msg('N', "NOTICE:  current transaction is aborted, COMMIT ignored\0")
script = {
  'commit' => tag('COMMIT') + notice + Z,
  'commit; select 42' => tag('COMMIT') + rows('A', '42') + notice + Z,
  'select 42' => rows('A', '42') + notice + Z, # a notice with no COMMIT tag: nothing to decide
  'commit; commit' => tag('COMMIT') + tag('COMMIT') + Z
}
fake = FakeNps.new(script)
c = connect(fake)
c.query('begin')
k, e = outcome { c.query('commit') }
check(k == :err && e.is_a?(SmartWire::TransactionRolledBackError) && sqlstate(e) == '40000',
      "item 3: a COMMIT ignored notice after the COMMIT tag must give 40000, got #{k} #{e.inspect}")
k, e = outcome { c.query_multi('commit; select 42') }
check(k == :err && sqlstate(e) == '40000',
      "item 3: the notice after the COMMIT tag of a multi-statement text must give 40000, got #{k} #{e.inspect}")
k, r = outcome { c.query('select 42') }
check(k == :ok && r.rows == [['42']], "item 3: a notice with no COMMIT tag must not raise, got #{k} #{r.inspect}")
k, r = outcome { c.query('commit; commit') }
check(k == :ok, "item 3: two COMMIT tags and no notice is success, got #{k} #{r.inspect}")
c.close
fake.close
puts 'ok #298 item 3: a COMMIT ignored notice after its tag gives 40000'

# 5. Every tag arrived, the link is lost before ReadyForQuery.
script = {
  'commit; begin' => then_close(tag('COMMIT') + tag('BEGIN')),
  'insert into T values (1); commit' => then_close(tag('INSERT 0 1') + tag('COMMIT'))
}
fake = FakeNps.new(script)
c = connect(fake)
k, e = outcome { c.query('commit; begin') }
check(k == :err && e.is_a?(SmartWire::ConnectionLostError) && !e.is_a?(SmartWire::CommitOutcomeUnknownError),
      "item 5: all tags but an open transaction, then a lost link, must raise ConnectionLostError, got #{k} #{e.inspect}")
check(k == :err && e.results&.map(&:tag) == %w[COMMIT BEGIN],
      "item 5: the error must carry the COMMIT result, got #{k == :err ? e.results.inspect : 'none'}")
c = connect(fake)
k, r = outcome { c.query_multi('insert into T values (1); commit') }
check(k == :ok && r.map(&:tag) == ['INSERT 0 1', 'COMMIT'],
      "item 5: all tags and no open transaction, then a lost link, is still success, got #{k} #{r.inspect}")
fake.close
puts 'ok #298 item 5: a lost link after all tags is success only when no transaction is open'

# 7. rollback_needed? (the cancel path of #188) sees a COMMIT behind comments.
def needs_rollback(sql, tx_tag = nil)
  cl = SmartWire::Client.allocate
  cl.instance_variable_set(:@tx_tag, tx_tag)
  cl.send(:rollback_needed?, sql)
end
check(needs_rollback('commit'), 'item 7: plain COMMIT needs a rollback after a cancel')
check(needs_rollback('/* x */ COMMIT'), 'item 7: /* x */ COMMIT needs a rollback after a cancel')
check(needs_rollback("-- x\ncommit work"), 'item 7: -- x COMMIT needs a rollback after a cancel')
check(needs_rollback('/* a /* b */ c */ ; commit'), 'item 7: a nested comment before COMMIT must be skipped')
check(!needs_rollback('/* x */ select 1'), 'item 7: a SELECT behind a comment needs no rollback')
check(!needs_rollback('/* commit */ select 1'), 'item 7: the word COMMIT inside a comment is not a COMMIT')
check(!needs_rollback('/* x */ COMMIT', 'COMMIT'), 'item 7: a COMMIT that got its tag needs no rollback')
check(needs_rollback('select 1', 'BEGIN'), 'item 7: an open BEGIN still needs a rollback')
puts 'ok #298 item 7: rollback_needed? skips comments'

if $failures.zero?
  puts 'ALL PASS commit_outcome_298_test'
else
  warn "#{$failures} FAILURE(S)"
  exit 1
end
