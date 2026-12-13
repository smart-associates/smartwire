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
    # (#1026) What #checkout gives: one checkout of one connection. It
    # passes every call to its SmartWire::Client until #checkin. Each
    # checkout gets a NEW lease, also for the same connection. So a late
    # second checkin by caller A (an ensure plus an explicit checkin) names
    # A's old lease: the pool refuses it and changes nothing. Before, it
    # took that checkin, rolled back the transaction of caller B, who held
    # the connection now, and gave the connection to a third caller. After
    # #checkin, every call through the lease raises: the connection belongs
    # to the pool or to the next caller.
    class Lease
      STALE = 'this pool lease was checked in: the connection belongs to the pool or to the next caller; ' \
              'check out again (nothing was sent)'

      def initialize(pool, client)
        @pool = pool
        @client = client
        @active = true
        @lock = Mutex.new # (#1026) the checkin in another thread sets @active
      end

      def checked_in? = !active?

      def is_a?(klass) = super || (active? && @client.is_a?(klass))
      alias kind_of? is_a?

      def inspect = "#<SmartWire::Pool::Lease #{active? ? 'active' : 'checked in'}>"
      alias to_s inspect

      def respond_to_missing?(name, include_private = false)
        (active? && @client.respond_to?(name, false)) || super
      end

      def method_missing(name, *args, **kw, &blk)
        return super unless @client.respond_to?(name, false)

        live_client.public_send(name, *args, **kw, &blk).then { |r| r.equal?(@client) ? self : r }
      end

      # (#1017) The Catalog of a lease reads through the lease, never through
      # the Client: after the checkin it refuses, as every object of a lease.
      def catalog = (@catalog ||= Catalog.new(self))

      # (#1026 S-B) The block gets the lease, never the Client: a Client kept
      # from the block would work on after the checkin, on the connection of
      # the next caller.
      def transaction(&blk)
        raise ArgumentError, 'transaction needs a block' unless blk

        live_client.transaction { blk.call(self) }
      end

      # (#1026 S-B) A Statement that calls through this lease: after the
      # checkin it refuses and sends nothing.
      def prepare(sql) = Statement.new(live_client, sql, via: self)

      # (#1026 S-B) With no block, a RowStream that refuses after the
      # checkin (also one that has not started yet).
      def each_row(sql, timeout: nil, &blk)
        return live_client.each_row(sql, timeout: timeout, &blk) if blk

        RowStream.new(live_client, sql, timeout, guard: self)
      end

      private

      def active? = @lock.synchronize { @active }

      def live_client
        raise Error, STALE unless active?

        @client
      end

      # The pool's view, under the pool lock.
      def lease_client(pool) = (pool.equal?(@pool) && active? ? @client : nil)
      def expire! = @lock.synchronize { @active = false }
    end

    def initialize(size: 5, checkout_timeout: 5, **connect_options)
      raise Error, "size must be an Integer of 1 or more, got #{size.inspect}" unless size.is_a?(Integer) && size >= 1
      unless checkout_timeout.is_a?(Numeric) && checkout_timeout.positive?
        raise Error, "checkout_timeout must be a positive number of seconds, got #{checkout_timeout.inspect}"
      end

      # (#1121) A bad on_connect fails here, not at the first checkout.
      on_connect = connect_options[:on_connect]
      unless on_connect.nil? || on_connect.respond_to?(:call)
        raise Error, "on_connect must respond to call (a Proc), got #{on_connect.class}; no connection was opened"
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
      @out = {}.compare_by_identity      # checked-out connection => its Lease
      @returning = {}.compare_by_identity # checked in, the reset runs now
      @opening = 0                       # connects that run now
      @closed = false
      @waits = 0                         # (#1121) checkouts that waited for a free connection
      @timeouts = 0                      # (#1121) checkouts that raised PoolTimeoutError
      @discarded = 0                     # (#1121) connections closed at their checkin
    end

    # Check a connection out, give its Lease to the block, and check it in
    # again, also when the block raises. Returns the value of the block.
    #
    # (#1026) An asynchronous exception (Timeout, Interrupt, Thread#raise)
    # waits while the pool claims or frees a slot. It arrives only inside a
    # wait (for a free slot, the connect) or inside the block. So it never
    # falls between the checkout and the ensure that checks the lease in,
    # where the slot stayed taken for ever. Inside the block it arrives at
    # once, also when the caller masked it.
    def with(timeout: @checkout_timeout)
      Thread.handle_interrupt(Object => :never) do
        c = checkout(timeout: timeout)
        begin
          Thread.handle_interrupt(Object => :immediate) { yield c }
        ensure
          checkin(c)
        end
      end
    end

    # A Lease on a connection for this thread or fiber only, until #checkin.
    # Waits at most timeout seconds when size connections are in use, then
    # raises PoolTimeoutError. A connect error goes to the caller.
    def checkout(timeout: @checkout_timeout)
      # (#1026) Only the waits take an asynchronous exception: never between
      # the claim of a slot (@opening, @out) and the code that frees it.
      Thread.handle_interrupt(Object => :never) { checkout_masked(timeout) }
    end

    # Give a connection back. The pool resets it first: it reads an open
    # RowStream to its end, rolls back an open transaction, and puts back
    # autocommit, typed, on_notice and query_timeout. A closed connection, one whose
    # reset fails, or one whose session a SET, RESET or ALTER SESSION
    # changed (#1026), is closed and dropped. After #close the connection is
    # closed.
    def checkin(lease)
      # Claim the connection in ONE step under the lock: a second checkin of
      # the same connection (also at the same time, from another thread)
      # finds it gone and raises. A check here and a delete after the reset
      # let both checkins reset it and put it in the idle list twice, so one
      # connection went to two callers. While the reset runs, the connection
      # counts in @returning, so the capacity count stays right.
      # (#1026) Only the lease of the CURRENT checkout claims it: a stale
      # lease (checked in already) raises and changes nothing, also when
      # the same connection is checked out again by another caller.
      client = nil
      @mutex.synchronize do
        client = lease.instance_of?(Lease) ? lease.__send__(:lease_client, self) : nil
        unless client && @out[client].equal?(lease)
          raise Error, 'this connection is not checked out from this pool with this lease (checked in already, ' \
                       'or from another pool); nothing was changed'
        end

        @out.delete(client)
        lease.__send__(:expire!)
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
          @discarded += 1 unless keep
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

    # (#1121) The state of the pool as one Hash, read under the pool lock:
    # size (the most connections the pool opens), open (connections now:
    # idle, in use, being reset), idle, in_use, waits (checkouts that
    # waited for a free connection), timeouts (checkouts that raised
    # PoolTimeoutError), discarded (connections closed at their checkin)
    # and closed.
    def stats
      @mutex.synchronize do
        { size: @size, open: @idle.size + @out.size + @returning.size, idle: @idle.size,
          in_use: @out.size + @returning.size, waits: @waits, timeouts: @timeouts, discarded: @discarded,
          closed: @closed }
      end
    end

    private

    def mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # The body of #checkout, with asynchronous exceptions masked.
    def checkout_masked(timeout)
      deadline = mono + timeout
      waited = false
      @mutex.synchronize do
        loop do
          raise Error, 'the pool is closed' if @closed

          if (c = @idle.pop) # the most recently used: its link is the warmest
            return @out[c] = Lease.new(self, c)
          end
          if @out.size + @returning.size + @idle.size + @opening < @size
            @opening += 1
            break
          end
          left = deadline - mono
          unless left.positive?
            @timeouts += 1
            raise PoolTimeoutError, "no connection came free within #{timeout} s (pool size #{@size})"
          end
          unless waited
            waited = true
            @waits += 1
          end

          Thread.handle_interrupt(Object => :immediate) { @cond.wait(@mutex, left) }
        end
      end
      open_connection
    end

    # Runs masked (#checkout): only the connect takes an asynchronous
    # exception, and the ensure always frees the slot of a failed connect.
    def open_connection
      c = nil
      lease = nil
      begin
        c = Thread.handle_interrupt(Object => :immediate) { Client.connect(**@connect_options) }
      ensure
        @mutex.synchronize do
          @opening -= 1
          @out[c] = lease = Lease.new(self, c) if c
          @cond.signal unless c # a failed connect frees the slot
        end
      end
      lease
    end

    # True when the connection is clean for the next user. Every failure is
    # logged as a WARNING and drops the connection: a connection in an
    # unknown state must never go to the next user.
    def reset(client)
      return false if client.closed?
      # (#1026) A SET CATALOG, SET SCHEMA, SET TIME ZONE, RESET or ALTER
      # SESSION of this user changed the session on the server, and a
      # checkin cannot undo it: drop the connection, so the next user gets
      # a new session with the connect settings.
      return false if client.session_changed?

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
