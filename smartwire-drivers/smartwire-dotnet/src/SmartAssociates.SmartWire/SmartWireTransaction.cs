using System.Data;
using System.Data.Common;

namespace SmartAssociates.SmartWire;

/// <summary>
/// A real NPS transaction (#155): <see cref="DbConnection.BeginTransaction()"/>
/// sends BEGIN, <see cref="Commit"/> sends COMMIT and <see cref="Rollback"/>
/// sends ROLLBACK. One transaction object ends once; the connection can then
/// begin the next one. Dispose without Commit rolls back.
///
/// A failed statement in the transaction makes the server ignore every later
/// statement, so Commit then sends ROLLBACK and throws a
/// <see cref="SmartWireException"/> with SQLSTATE 40000: nothing reads as
/// committed. When SQL text (COMMIT or ROLLBACK) already ended the
/// transaction, a call that agrees with that end does nothing, and a call
/// that contradicts it throws.
/// </summary>
public sealed class SmartWireTransaction : DbTransaction
{
    private readonly SmartWireConnection _conn;
    private bool _done;
    /// <summary>How the transaction ended without this object: "COMMIT" or
    /// "ROLLBACK" (SQL text), "CLOSED" (the connection closed) or
    /// "COMMIT-UNKNOWN" (the connection was lost during COMMIT SQL text, #248).</summary>
    private string? _endedBy;

    internal SmartWireTransaction(SmartWireConnection conn) => _conn = conn;

    /// <summary>The connection, or null after Commit, Rollback or Dispose.</summary>
    protected override DbConnection? DbConnection => _done ? null : _conn;

    /// <summary>Always Serializable: NPS runs every transaction at that level.</summary>
    public override IsolationLevel IsolationLevel => IsolationLevel.Serializable;

    /// <summary>The connection saw the end of this transaction in SQL text or at Close.</summary>
    internal void Ended(string how) => _endedBy ??= how;

    /// <summary>Take the connection for one Commit or Rollback. #155: a
    /// busy connection (another thread runs a statement) is refused BEFORE
    /// any state change: nothing is sent, and the transaction stays usable.
    /// Returns the lock to release.</summary>
    private Protocol.IoGate Use(string op, bool async = false)
    {
        if (_done)
            throw new InvalidOperationException($"{op}: this transaction has already ended; begin a new one");
        // #982: read the session once, and unlock the same one. A pooled
        // Close can give the session to the pool between the read and the
        // lock; a second read would then unlock the new, unconnected
        // session, and the lock of the pooled session would stay held.
        // Commit then refuses: the pooled Close marked this transaction
        // "CLOSED" before its ROLLBACK.
        var wire = _conn.Wire;
        wire.CheckNoReader(); // #816
        _conn.BeforeLockHook?.Invoke();
        if (!wire.Gate.TryEnter(async))
            throw wire.Busy();
        _done = true;
        return wire.Gate;
    }

    public override void Commit()
    {
        var held = Use("Commit");
        try { CommitCore(false).GetAwaiter().GetResult(); }
        finally { held.Exit(); }
    }

    /// <summary>#1016: COMMIT with real async socket I/O.</summary>
    public override async Task CommitAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var held = Use("Commit", true);
        try { await CommitCore(true).ConfigureAwait(false); }
        finally { held.Exit(); }
    }

    private async ValueTask CommitCore(bool async)
    {
        switch (_endedBy)
        {
            case "COMMIT": return; // COMMIT SQL text already committed it
            case "ROLLBACK":
                throw new SmartWireException(
                    "Commit: ROLLBACK SQL text already rolled the transaction back; nothing was committed", "40000");
            case "CLOSED":
                throw new SmartWireException(
                    "Commit: the connection closed, and the server rolled the transaction back; nothing was committed", "40000");
            case "COMMIT-UNKNOWN":
                throw UnknownEnd("Commit");
        }
        await _conn.CommitTransactionA(async).ConfigureAwait(false);
    }

    /// <summary>#248: COMMIT SQL text lost the connection; the COMMIT can
    /// have landed, so neither a commit nor a rollback can be claimed.</summary>
    private static SmartWireException UnknownEnd(string op) => new(
        $"{op}: commit outcome unknown: the connection was lost during COMMIT SQL text, "
      + "so the driver cannot know whether the server committed the transaction; check the data", "08007");

    public override void Rollback()
    {
        var held = Use("Rollback");
        try { RollbackCore(false).GetAwaiter().GetResult(); }
        finally { held.Exit(); }
    }

    /// <summary>#1016: ROLLBACK with real async socket I/O.</summary>
    public override async Task RollbackAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var held = Use("Rollback", true);
        try { await RollbackCore(true).ConfigureAwait(false); }
        finally { held.Exit(); }
    }

    private async ValueTask RollbackCore(bool async)
    {
        switch (_endedBy)
        {
            case "ROLLBACK" or "CLOSED": return; // already rolled back
            case "COMMIT-UNKNOWN": throw UnknownEnd("Rollback");
            case "COMMIT":
                throw new SmartWireException(
                    "Rollback: COMMIT SQL text already committed the transaction; it cannot be rolled back");
        }
        await _conn.RollbackTransactionA(async).ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) => DisposeA(disposing, false).GetAwaiter().GetResult();

    /// <summary>#1016: an async dispose rolls back with real async socket I/O.</summary>
    public override async ValueTask DisposeAsync()
    {
        await DisposeA(true, true).ConfigureAwait(false);
        GC.SuppressFinalize(this);
    }

    private async ValueTask DisposeA(bool disposing, bool async)
    {
        // A transaction that SQL text or Close already ended has nothing to
        // roll back.
        if (disposing && !_done && _endedBy is null)
        {
            // ADO.NET: a transaction disposed without Commit rolls back.
            // Dispose must not throw, so a failure goes to stderr.
            try { if (async) await RollbackAsync().ConfigureAwait(false); else Rollback(); }
            catch (SmartWireException e) when (Protocol.WireProtocol.IsBusy(e))
            {
                // Another thread runs a statement: nothing is sent, and the
                // transaction stays open and usable (Commit or Rollback later).
                string w = "smartwire: WARNING - a disposed transaction was not rolled back: the connection is busy; it stays open";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
                base.Dispose(disposing);
                return;
            }
            catch (Exception e)
            {
                // #155: any type (an I/O error too); Dispose often runs while
                // another exception unwinds, and must not hide it.
                string w = $"smartwire: WARNING - the rollback of a disposed transaction failed: {e.Message}";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
        }
        _done = true;
        base.Dispose(disposing);
    }
}
