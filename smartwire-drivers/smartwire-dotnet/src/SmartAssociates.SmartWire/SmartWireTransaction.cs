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
    /// "ROLLBACK" (SQL text) or "CLOSED" (the connection closed).</summary>
    private string? _endedBy;

    internal SmartWireTransaction(SmartWireConnection conn) => _conn = conn;

    /// <summary>The connection, or null after Commit, Rollback or Dispose.</summary>
    protected override DbConnection? DbConnection => _done ? null : _conn;

    /// <summary>Always Serializable: NPS runs every transaction at that level.</summary>
    public override IsolationLevel IsolationLevel => IsolationLevel.Serializable;

    /// <summary>The connection saw the end of this transaction in SQL text or at Close.</summary>
    internal void Ended(string how) => _endedBy ??= how;

    private void Use(string op)
    {
        if (_done)
            throw new InvalidOperationException($"{op}: this transaction has already ended; begin a new one");
        _done = true;
    }

    public override void Commit()
    {
        Use("Commit");
        switch (_endedBy)
        {
            case "COMMIT": return; // COMMIT SQL text already committed it
            case "ROLLBACK":
                throw new SmartWireException(
                    "Commit: ROLLBACK SQL text already rolled the transaction back; nothing was committed", "40000");
            case "CLOSED":
                throw new SmartWireException(
                    "Commit: the connection closed, and the server rolled the transaction back; nothing was committed", "40000");
        }
        _conn.CommitTransaction();
    }

    public override void Rollback()
    {
        Use("Rollback");
        switch (_endedBy)
        {
            case "ROLLBACK" or "CLOSED": return; // already rolled back
            case "COMMIT":
                throw new SmartWireException(
                    "Rollback: COMMIT SQL text already committed the transaction; it cannot be rolled back");
        }
        _conn.RollbackTransaction();
    }

    protected override void Dispose(bool disposing)
    {
        // A transaction that SQL text or Close already ended has nothing to
        // roll back.
        if (disposing && !_done && _endedBy is null)
        {
            // ADO.NET: a transaction disposed without Commit rolls back.
            // Dispose must not throw, so a failure goes to stderr.
            try { Rollback(); }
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
