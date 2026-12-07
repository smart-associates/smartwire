using System.Data.Common;

namespace SmartAssociates.SmartWire;

/// <summary>
/// The one exception type this driver throws: the server's error text (or a
/// clear client-side message) verbatim — never a generic wrapper that hides
/// the actual problem from the operator.
/// </summary>
public sealed class SmartWireException : DbException
{
    public SmartWireException(string message) : base(message) { }
    public SmartWireException(string message, Exception inner) : base(message, inner) { }

    /// <summary>#155: an error with a SQLSTATE, for the client-side
    /// transaction checks (25P02: the transaction is aborted; 40000: the
    /// transaction was rolled back, not committed).</summary>
    public SmartWireException(string message, string sqlState) : base(message) { _sqlState = sqlState; }
    public SmartWireException(string message, string sqlState, Exception inner) : base(message, inner) { _sqlState = sqlState; }

    private readonly string? _sqlState;

    /// <summary>The SQLSTATE of a client-side transaction error, else null:
    /// the NPS error message carries no SQLSTATE.</summary>
    public override string? SqlState => _sqlState;
}
