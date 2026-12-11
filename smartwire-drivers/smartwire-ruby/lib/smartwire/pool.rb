# frozen_string_literal: true

# (#983) SmartWire::Pool: a thread-safe pool of SmartWire::Client
# connections, with no gem. It uses Mutex and ConditionVariable, which a
# Fiber scheduler also handles (Ruby 3.0 and later).
#
#   pool = SmartWire::Pool.new(size: 5, host: 'nps', database: 'DB', user: 'u', password: 'p')
#   pool.with { |c| c.query('SELECT 1') }
#
# Every keyword other than size and checkout_timeout goes to
# SmartWire::Client.connect. The pool connects only when a checkout finds no
# idle connection, and never holds more than size connections.
module SmartWire
  # A checkout waited checkout_timeout seconds and got no connection.
  class PoolTimeoutError < Error; end

  class Pool
    def initialize(size: 5, checkout_timeout: 5, **connect_options)
      raise Error, "size must be an Integer of 1 or more, got #{size.inspect}" unless size.is_a?(Integer) && size >= 1
      unless checkout_timeout.is_a?(Numeric) && checkout_timeout.positive?
        raise Error, "checkout_timeout must be a positive number of seconds, got #{checkout_timeout.inspect}"
      end

      @size = size
      @checkout_timeout = checkout_timeout
      @connect_options = connect_options.dup.freeze
      # The values that checkin puts back (the connect values of the pool).
      @autocommit = connect_options.fetch(:autocommit, true)
      @typed = connect_options.fetch(:typed, false)
      @on_notice = connect_options[:on_notice]
      @mutex = Mutex.new
      @cond = ConditionVariable.new
      @idle = []                         # connections ready for a checkout
      @out = {}.compare_by_identity      # checked-out connections
      @returning = {}.compare_by_identity # checked in, the reset runs now
      @opening = 0                       # connects that run now
      @closed = false
    end

    # Check a connection out, give it to the block, and check it in again,
    # also when the block raises. Returns the value of the block.
    def with(timeout: @checkout_timeout)
      c = checkout(timeout: timeout)
      begin
        yield c
      ensure
        checkin(c)
      end
    end

    # A connection for this thread or fiber only, until #checkin. Waits at
    # most timeout seconds when size connections are in use, then raises
    # PoolTimeoutError. A connect error goes to the caller.
    def checkout(timeout: @checkout_timeout)
      deadline = mono + timeout
      @mutex.synchronize do
        loop do
          raise Error, 'the pool is closed' if @closed

          if (c = @idle.pop) # the most recently used: its link is the warmest
            @out[c] = true
            return c
          end
          if @out.size + @returning.size + @idle.size + @opening < @size
            @opening += 1
            break
          end
          left = deadline - mono
          raise PoolTimeoutError, "no connection came free within #{timeout} s (pool size #{@size})" unless left.positive?

          @cond.wait(@mutex, left)
        end
      end
      open_connection
    end

    # Give a connection back. The pool resets it first: it reads an open
    # RowStream to its end, rolls back an open transaction, and puts back
    # autocommit, typed, on_notice and query_timeout. A closed connection, or one whose
    # reset fails, is closed and dropped. After #close the connection is
    # closed.
    def checkin(client)
      # Claim the connection in ONE step under the lock: a second checkin of
      # the same connection (also at the same time, from another thread)
      # finds it gone and raises. A check here and a delete after the reset
      # let both checkins reset it and put it in the idle list twice, so one
      # connection went to two callers. While the reset runs, the connection
      # counts in @returning, so the capacity count stays right.
      @mutex.synchronize do
        raise Error, 'this connection is not checked out from this pool' unless @out.delete(client)

        @returning[client] = true
      end
      ok = false
      begin
        ok = reset(client)
      ensure
        keep = false
        @mutex.synchronize do
          @returning.delete(client)
          keep = ok && !@closed
          @idle.push(client) if keep
          @cond.signal
        end
        # Client#close cancels and drains a statement that still runs, and
        # reads an open RowStream to its end: never a close mid-answer (#188).
        discard(client) unless keep
      end
      nil
    end

    # Close the idle connections and refuse new checkouts. A checked-out
    # connection is closed at its checkin.
    def close
      idle = @mutex.synchronize do
        @closed = true
        @cond.broadcast
        @idle.slice!(0..)
      end
      idle.each { |c| discard(c) }
      nil
    end

    def closed? = @closed

    # {size:, open:, idle:, in_use:}
    def stats
      @mutex.synchronize do
        { size: @size, open: @idle.size + @out.size + @returning.size, idle: @idle.size, in_use: @out.size + @returning.size }
      end
    end

    private

    def mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def open_connection
      c = nil
      begin
        c = Client.connect(**@connect_options)
      ensure
        @mutex.synchronize do
          @opening -= 1
          @out[c] = true if c
          @cond.signal unless c # a failed connect frees the slot
        end
      end
      c
    end

    # True when the connection is clean for the next user. Every failure is
    # logged as a WARNING and drops the connection: a connection in an
    # unknown state must never go to the next user.
    def reset(client)
      return false if client.closed?

      client.rollback # also reads an open RowStream to its end (no cancel)
      client.autocommit = @autocommit
      client.typed = @typed
      client.on_notice(@on_notice)
      client.query_timeout = client.session_query_timeout
      !client.closed?
    rescue StandardError => e
      warn "smartwire: WARNING - the pool could not reset a connection (#{e.class}: #{e.message}); closing it"
      false
    end

    def discard(client)
      client.close unless client.closed?
    rescue StandardError => e
      warn "smartwire: WARNING - the pool could not close a connection (#{e.class}: #{e.message})"
    end
  end
end
