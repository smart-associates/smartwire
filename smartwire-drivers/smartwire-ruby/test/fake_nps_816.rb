# Shared loopback fake appliance for the #816 and #817 offline tests. It does
# the login (with BackendKeyData 'K'), answers each query with the lambda
# on_query(sql, sock, fake), and accepts the 16-byte CancelRequest on a
# second connection to the same port.
require 'socket'
require 'timeout'

$stdout.sync = true
$failures = 0
Thread.new { sleep 240; warn 'FAILED: watchdog: the test did not end in 240 s'; exit!(1) }
# (B2, GUARD TESTS NEVER HANG) A section whose guard is a timeout or a
# cancel runs with its own deadline. When the guard is gone and the section
# hangs, the test fails with the section name; it never hangs CI.
def within(seconds, name)
  dog = Thread.new do
    sleep seconds
    warn "FAILED: #{name}: the section did not end in #{seconds} s (a timeout or cancel guard is gone?)"
    exit!(1)
  end
  yield
ensure
  dog&.kill
end

def check(cond, msg)
  return if cond

  $failures += 1
  warn "FAILED: #{msg}"
end

def msg(type, body = '')
  type.b + "\xFF\xFF\xFF\xFF".b + [body.bytesize].pack('N') + body.b
end

# A one-column INT4 row descriptor and one text row.
def row_desc = msg('T', [1].pack('s>') + "x\0" + [23, 4, -1].pack('l> s> l>') + "\0")
def data_row(v) = msg('D', "\x80".b + [v.to_s.bytesize + 4].pack('l>') + v.to_s)
def done(tag = 'SELECT') = msg('C', "#{tag}\0")
def ready = msg('Z')
def server_error(text) = msg('E', "#{text}\n\0") + ready

class FakeNps
  attr_reader :port, :cancels, :seen
  attr_accessor :main_eof
  attr_accessor :login_delay # (#983) seconds before the login answer

  def initialize(&on_query)
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @seen = []
    @cancels = []
    @cancel_q = Queue.new
    @on_query = on_query
    @main_eof = false
    @thread = Thread.new { serve }
  end

  def wait_cancel(secs = 8)
    Timeout.timeout(secs) { @cancel_q.pop }
  rescue Timeout::Error
    nil
  end

  # Forget the cancels that no query waited for, so that the next
  # wait_cancel sees only a new one.
  def forget_cancels = @cancel_q.clear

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
        Thread.new do
          @cancels << c.read(8).unpack('l>l>')
          @cancel_q << true
          c.close
        end
      else
        Thread.new { main_conn(c, head) }
      end
    end
  rescue IOError, SystemCallError
    nil
  end

  def main_conn(c, head)
    # No Nagle delay: a second small write must not wait for the ACK of the
    # first one (up to 40 ms), or the timing tests measure the TCP stack.
    c.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    buf = head
    loop do
      buf += c.read(4 - buf.bytesize) if buf.bytesize < 4
      n = buf.unpack1('N')
      payload = (buf[4..] || '') + c.read(n - buf.bytesize)
      buf = ''.b
      break if payload.unpack1('n') == 1000

      c.write('N')
    end
    sleep @login_delay if @login_delay
    c.write('R' + [0].pack('N') + msg('K', [4242, 0x5eed].pack('l>l>')) + msg('Z'))
    loop do
      t = c.read(1)
      (@main_eof = true; break) if t.nil?
      c.read(4)
      sql = +''.b
      while (ch = c.read(1)) != "\0"
        (@main_eof = true; return) if ch.nil?
        sql << ch
      end
      @seen << sql
      if sql.start_with?('set ')
        c.write(msg('C', "SET VARIABLE\0") + ready)
      else
        @on_query.call(sql, c, self)
      end
    end
  rescue IOError, SystemCallError
    @main_eof = true
  end
end

def connect(fake, **kw) = SmartWire::Client.connect(host: '127.0.0.1', port: fake.port, database: 'D', user: 'u', password: 'p', **kw)

def finish!
  if $failures.zero?
    puts 'ALL OK'
  else
    warn "#{$failures} FAILED"
    exit 1
  end
end
