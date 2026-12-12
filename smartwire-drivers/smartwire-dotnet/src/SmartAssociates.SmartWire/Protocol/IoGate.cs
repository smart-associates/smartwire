namespace SmartAssociates.SmartWire.Protocol;

/// <summary>
/// #1016: the one-statement-at-a-time lock of a session. Before, it was a
/// Monitor, which belongs to one thread. An async statement goes on on
/// another thread after each await, so a Monitor cannot cover it. This lock
/// is a semaphore with an owner:
/// - a sync caller owns it by its thread, exactly as with Monitor;
/// - an async caller owns it by its logical call flow (an AsyncLocal mark),
///   so its continuations on other threads still own it.
/// The owner can enter again (Tracked holds the lock and Query takes it
/// again). A task or thread that a sync owner starts is not the owner.
///
/// Rule: a timer or task that starts inside an ASYNC owner's flow inherits
/// the mark, so it must never enter the lock. The drain, resend, idle and
/// timeout timers only send a cancel request or close the socket. User code
/// that runs under the lock (the InfoMessage handler) runs with the flow
/// suppressed, so a task that it starts has no mark (PR #1055 review).
/// Each outermost entry makes a new mark, so a mark that a task kept from
/// an earlier entry never matches the owner of a later one.
/// </summary>
internal sealed class IoGate
{
    private readonly SemaphoreSlim _sem = new(1, 1);
    private readonly AsyncLocal<object?> _flow = new();
    private volatile int _ownerThread = -1;   // a sync owner
    private volatile object? _ownerFlow;      // an async owner
    private int _count;                       // changed only by the owner, atomically

    /// <summary>The current caller owns the lock.</summary>
    internal bool HeldHere =>
        _ownerThread == Environment.CurrentManagedThreadId
        || (_ownerFlow is { } f && ReferenceEquals(_flow.Value, f));

    /// <summary>Take the lock, waiting at most <paramref name="wait"/>.
    /// Zero means no wait (the busy check).</summary>
    internal bool TryEnter(bool async = false, TimeSpan wait = default)
    {
        if (!TryAcquire(wait)) return false;
        Entered(async);
        return true;
    }

    /// <summary>The first half of an enter: the wait only. After a true
    /// result the caller calls <see cref="Entered"/> in its own method: a
    /// value that an async method sets does not reach the method that
    /// called it, so the owner mark must be set by the caller.</summary>
    internal bool TryAcquire(TimeSpan wait) => HeldHere || _sem.Wait(wait);

    /// <summary>The async wait of <see cref="TryAcquire"/>.</summary>
    internal ValueTask<bool> TryAcquireAsync(TimeSpan wait)
        => HeldHere ? new ValueTask<bool>(true) : new ValueTask<bool>(_sem.WaitAsync(wait));

    /// <summary>The second half of an enter. An owner enters again; else
    /// the caller holds the semaphore now and becomes the owner.</summary>
    internal void Entered(bool async)
    {
        if (HeldHere) { Interlocked.Increment(ref _count); return; }
        Volatile.Write(ref _count, 1);
        if (async)
        {
            var mark = new object();
            _flow.Value = mark;
            _ownerFlow = mark;
        }
        else _ownerThread = Environment.CurrentManagedThreadId;
    }

    internal void Exit()
    {
        if (!HeldHere) throw new SynchronizationLockException("the session lock is not held by this caller");
        if (Interlocked.Decrement(ref _count) > 0) return;
        if (_ownerFlow is not null) { _ownerFlow = null; _flow.Value = null; }
        _ownerThread = -1;
        _sem.Release();
    }
}
