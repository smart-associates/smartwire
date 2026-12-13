using SmartAssociates.SmartWire.Protocol;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #982: the connection pool (connection string key <c>Pooling=true</c>).
/// One pool for each connection string and resolved session settings. A
/// pool keeps idle NPS sessions and lends them to <see cref="SmartWireConnection.Open"/>.
/// At most MaxPoolSize sessions of one pool exist at one time (lent plus
/// idle); an Open that finds no free slot waits PoolTimeout seconds and
/// then fails. An idle session that is older than ConnectionIdleLifetime,
/// or whose socket shows data or an end, is closed and never lent. The
/// connection decides what it returns (see SmartWireConnection.TryReturn):
/// only a session with no running statement, no open reader, no open
/// transaction and no session change goes back to the pool.
/// </summary>
internal sealed class SessionPool
{
    internal sealed record Idle(WireProtocol Wire, string? ServerVersion, DateTime Since, int Generation);

    /// <summary>One lent slot. Released exactly once: by a return to the
    /// pool or after the session is closed.</summary>
    internal sealed class Lease
    {
        internal Lease(SessionPool pool, int generation) { Pool = pool; Generation = generation; }
        internal SessionPool Pool { get; }
        internal int Generation { get; }
        internal Idle? Reused;
        internal int Released;
    }

    private static readonly Dictionary<string, SessionPool> Pools = new(StringComparer.Ordinal);
    private static Timer? _pruner;

    private readonly SemaphoreSlim _slots;
    private readonly Stack<Idle> _idle = new();
    private int _generation;
    internal int Max { get; }
    internal TimeSpan IdleLifetime { get; }

    private SessionPool(int max, TimeSpan idleLifetime)
    {
        Max = max;
        IdleLifetime = idleLifetime;
        _slots = new SemaphoreSlim(max, max);
    }

    /// <summary>The pool of a key; made at the first use.</summary>
    internal static SessionPool For(string key, int max, TimeSpan idleLifetime)
    {
        lock (Pools)
        {
            if (!Pools.TryGetValue(key, out var p))
                Pools[key] = p = new SessionPool(max, idleLifetime);
            // An idle session must close also when no Open comes: NPS has a
            // limited number of sessions.
            _pruner ??= new Timer(_ => PruneAll(), null, PruneEvery, PruneEvery);
            return p;
        }
    }

    internal static TimeSpan PruneEvery = TimeSpan.FromSeconds(10);

    internal static List<SessionPool> FindByPrefix(string prefix)
    {
        lock (Pools) return Pools.Where(kv => kv.Key.StartsWith(prefix, StringComparison.Ordinal)).Select(kv => kv.Value).ToList();
    }

    /// <summary>Take a slot, and an idle session when one is usable.</summary>
    internal Lease Rent(TimeSpan wait)
    {
        // A zero wait first: a free slot is no wait. Only a call that must wait counts.
        if (!_slots.Wait(0))
        {
            Interlocked.Increment(ref _waits);
            if (!_slots.Wait(wait)) throw Exhausted(wait);
        }
        return Take();
    }

    /// <summary>#1016: Rent that waits for a free slot with no thread.</summary>
    internal async ValueTask<Lease> RentAsync(TimeSpan wait, CancellationToken ct)
    {
        if (!_slots.Wait(0))
        {
            Interlocked.Increment(ref _waits);
            if (!await _slots.WaitAsync(wait, ct).ConfigureAwait(false)) throw Exhausted(wait);
        }
        return Take();
    }

    private long _waits, _timeouts;

    /// <summary>The numbers of the pool in one snapshot (CATALOG-AND-LOAD.md
    /// section 6). The idle count and the free slots are read under the lock of
    /// the idle list, so they match each other.</summary>
    internal (int Size, int Idle, int InUse, int MaxSize, long Waits, long Timeouts) Stats()
    {
        lock (_idle)
        {
            // A lent session holds a slot; an idle session holds none.
            int inUse = Max - _slots.CurrentCount;
            return (inUse + _idle.Count, _idle.Count, inUse, Max, Interlocked.Read(ref _waits), Interlocked.Read(ref _timeouts));
        }
    }

    private SmartWireException Exhausted(TimeSpan wait)
    {
        Interlocked.Increment(ref _timeouts);
        return ExhaustedError(wait);
    }

    private SmartWireException ExhaustedError(TimeSpan wait) => new(
        $"connection pool exhausted: {Max} sessions of this connection string are open (MaxPoolSize), "
      + $"and none came back within {wait.TotalSeconds:0} s (PoolTimeout); close or dispose the connections that you no longer use");

    /// <summary>The caller holds a slot: lend an idle session that is fit, or none.</summary>
    private Lease Take()
    {
        Lease lease;
        lock (_idle) lease = new Lease(this, _generation);
        while (true)
        {
            Idle? s;
            lock (_idle) s = _idle.Count > 0 ? _idle.Pop() : null;
            if (s is null) break;
            if (Usable(s)) { lease.Reused = s; break; }
            CloseIdle(s.Wire);
        }
        return lease;
    }

    private bool Usable(Idle s)
    {
        int gen;
        lock (_idle) gen = _generation;
        // A reader that claimed the session in the moment of its return
        // would refuse every statement of the next connection, or read its
        // rows: such a session is closed, never lent.
        return s.Generation == gen
            && DateTime.UtcNow - s.Since < IdleLifetime
            && s.Wire.OpenReader is null
            && s.Wire.IdleAlive();
    }

    /// <summary>Put a clean session back. A session of an older generation
    /// (ClearPool ran while it was lent) is closed instead.</summary>
    internal void Return(Lease lease, WireProtocol wire, string? serverVersion)
    {
        if (Interlocked.Exchange(ref lease.Released, 1) != 0) return;
        bool keep;
        lock (_idle)
        {
            keep = lease.Generation == _generation;
            if (keep) _idle.Push(new Idle(wire, serverVersion, DateTime.UtcNow, lease.Generation));
        }
        if (!keep) CloseIdle(wire);
        _slots.Release();
    }

    /// <summary>The lent session is closed (or never opened): free the slot.</summary>
    internal void Release(Lease lease)
    {
        if (Interlocked.Exchange(ref lease.Released, 1) != 0) return;
        _slots.Release();
    }

    /// <summary>Close every idle session; a lent session closes when it comes back.</summary>
    internal void Clear()
    {
        List<Idle> all;
        lock (_idle)
        {
            _generation++;
            all = _idle.ToList();
            _idle.Clear();
        }
        foreach (var s in all) CloseIdle(s.Wire);
    }

    internal static void ClearAll()
    {
        List<SessionPool> all;
        lock (Pools) all = Pools.Values.ToList();
        foreach (var p in all) p.Clear();
    }

    /// <summary>The number of free slots (for tests and diagnostics).</summary>
    internal int FreeSlots => _slots.CurrentCount;

    /// <summary>The number of idle sessions (for tests and diagnostics).</summary>
    internal int IdleCount { get { lock (_idle) return _idle.Count; } }

    internal void Prune()
    {
        List<Idle> old;
        lock (_idle)
        {
            var now = DateTime.UtcNow;
            old = _idle.Where(s => now - s.Since >= IdleLifetime).ToList();
            if (old.Count == 0) return;
            var keep = _idle.Reverse().Where(s => now - s.Since < IdleLifetime).ToList();
            _idle.Clear();
            foreach (var s in keep) _idle.Push(s);
        }
        foreach (var s in old) CloseIdle(s.Wire);
    }

    private static void PruneAll()
    {
        List<SessionPool> all;
        lock (Pools) all = Pools.Values.ToList();
        foreach (var p in all)
        {
            try { p.Prune(); }
            catch (Exception e)
            {
                string w = $"smartwire: WARNING - the connection pool could not close an idle session: {e.Message}";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
        }
    }

    /// <summary>An idle session runs no statement, so the socket can close
    /// at once (NPS 7.2 restarts only when a client closes under a running
    /// statement, #188).</summary>
    private static void CloseIdle(WireProtocol w) => w.Dispose();
}
