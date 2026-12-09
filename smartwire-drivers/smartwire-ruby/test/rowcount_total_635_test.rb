#!/usr/bin/env ruby
# Test for #635: for one query or do of a text with several statements, the
# row count is the TOTAL of its INSERT, UPDATE and DELETE statements (owner
# rule, as the Go driver). A text with none of them keeps the count of the
# last statement. Before, `do` and last_update_count gave the last count only.
#
# Offline: a loopback fake appliance with the frames that the live NPS 7.2 and
# 11.2 send (a tag per statement, one ReadyForQuery at the end).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
Thread.new { sleep 120; warn 'FAILED: watchdog: the test did not end in 120 s'; exit!(1) }

def check(cond, msg)
  puts "  ok   #{msg}" if cond
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

def rows(col, *vals)
  msg('T', [1].pack('s>') + "#{col}\0" + [23, 4, -1].pack('l> s> l>') + "\0") +
    vals.map { |v| msg('D', "\x80".b + [4 + v.bytesize].pack('l>') + v) }.join +
    msg('C', "SELECT\0")
end

Z = msg('Z')

# One fake appliance per scenario. The script maps a SQL text to the answer
# bytes, or to a lambda(sock, fake) for a special answer.
class FakeNps
  attr_reader :port, :seen

  def initialize(script)
    @script = script
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @seen = []
    @cancel_q = Queue.new
    @thread = Thread.new { serve }
  end

  def wait_cancel(secs = 5)
    Timeout.timeout(secs) { @cancel_q.pop }
  rescue Timeout::Error
    nil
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
        Thread.new { c.read(8); @cancel_q << true; c.close }
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def main_conn(c, head)
    buf = head
    loop do # handshake frames: int32 length (with itself) + int16 opcode ...
      n = buf.unpack1('N')
      payload = buf[4..] + c.read(n - buf.bytesize)
      buf = ''.b
      break if payload.unpack1('n') == 1000 # CLIENT_DONE: no answer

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
        c.write(msg('C', "SET VARIABLE\0") + Z)
        next
      end
      @seen << sql
      # Blank SQL: the appliance answers EmptyQueryResponse, then 'Z'.
      a = @script.fetch(sql) { sql.strip.empty? ? msg('I', "\0") + Z : msg('C', "#{sql.split.first.upcase}\0") + Z }
      a.respond_to?(:call) ? a.call(c, self) : c.write(a)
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


def connect(fake) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p')

INS_UPD_SEL = 'insert into t values (1); update t set v=1; select 1 as a'
fake = FakeNps.new(
  INS_UPD_SEL => msg('C', "INSERT 0 3\0") + msg('C', "UPDATE 2\0") + rows('A', '1') + Z,
  'delete from t; insert into t values (2)' => msg('C', "DELETE 4\0") + msg('C', "INSERT 0 1\0") + Z,
  'create table t2(a int); select 5 as a' => msg('C', "CREATE TABLE\0") + rows('A', '5') + Z,
  'update t set v=2' => msg('C', "UPDATE 2\0") + Z,
  'insert into t values (3); select 1/0' => msg('C', "INSERT 0 1\0") + msg('E', "ERROR:  Divide by 0\n\0") + Z
)
c = connect(fake)
check(c.do(INS_UPD_SEL) == 5, "do: insert 3 + update 2 + select = 5 (got #{c.last_update_count})")
check(c.last_update_count == 5, 'last_update_count is the total 5')
check(c.do('delete from t; insert into t values (2)') == 5, 'do: delete 4 + insert 1 = 5')
c.query(INS_UPD_SEL)
check(c.last_update_count == 5, 'query: last_update_count is the total 5')
r = c.query_multi(INS_UPD_SEL)
check(r.map(&:update_count) == [3, 2, -1], "query_multi keeps the count of each statement (#{r.map(&:update_count)})")
c.query('create table t2(a int); select 5 as a')
check(c.last_update_count == -1, 'no DML: the last statement count stays (-1)')
check(c.do('update t set v=2') == 2, 'one UPDATE keeps its count')
begin
  c.do('insert into t values (3); select 1/0')
  check(false, 'the error is raised')
rescue SmartWire::Error => e
  check(e.message.include?('Divide by 0'), 'an error in statement 2 raises')
end
c.close rescue nil
fake.close

exit 1 if $failures.positive?
puts 'OK: #635 the row count of a multi-statement text is the total'
