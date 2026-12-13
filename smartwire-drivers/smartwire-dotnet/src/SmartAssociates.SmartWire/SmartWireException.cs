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
    /// <summary>#817: a wrapper (for example "the connection is closed")
    /// keeps the SQLSTATE of the server error it wraps.</summary>
    public SmartWireException(string message, Exception inner) : base(message, inner)
    { _sqlState = (inner as SmartWireException)?.SqlState; }

    /// <summary>#155: an error with a SQLSTATE, for the client-side
    /// transaction checks (25P02: the transaction is aborted; 40000: the
    /// transaction was rolled back, not committed). #817: also a server
    /// error, with the SQLSTATE that error-rules.json gives (null when no
    /// row matches).</summary>
    public SmartWireException(string message, string? sqlState) : base(message) { _sqlState = sqlState; }
    public SmartWireException(string message, string? sqlState, Exception inner) : base(message, inner) { _sqlState = sqlState; }

    private readonly string? _sqlState;

    /// <summary>The SQLSTATE of the error, else null. NPS sends no SQLSTATE,
    /// so for a server error the driver maps the server text with the rows
    /// of error-rules.json (#817: "relation does not exist" gives 42P01). A
    /// client-side transaction error has its own code (25P02, 40000, 08007);
    /// a cancel or a query timeout gives 57014.</summary>
    public override string? SqlState => _sqlState;

    /// <summary>#995: a value of the answer was not valid in its encoding
    /// (SQLSTATE 22021) and the server statement did not fail. A data
    /// reader that was closed before the row does not throw this error.</summary>
    internal bool DecodeOnly { get; init; }

    /// <summary>Batch B2 (bulk load): the rows that the server logged as bad
    /// in a failed load (<see cref="SmartWireConnection.LoadRows(string, IEnumerable{object?[]}, IEnumerable{SmartWireLoadColumn}?, string?, SmartWireLoadCreate, int)"/>).
    /// Empty for every other error.</summary>
    public IReadOnlyList<SmartWireBadRow> BadRows { get; init; } = Array.Empty<SmartWireBadRow>();

    /// <summary>Batch B2: the number of rows that a failed load sent, else null.</summary>
    public long? RowsSent { get; init; }
}

/// <summary>Review of PR #1122 (S1): the cancellation token of an Async
/// load cancelled the INSERT. It is an OperationCanceledException (the Task
/// is Canceled), and it carries the bad rows that the server logged before
/// the cancel and the number of rows sent, as SmartWireException does.</summary>
public sealed class SmartWireLoadCanceledException : OperationCanceledException
{
    public SmartWireLoadCanceledException(string message, Exception inner, CancellationToken token) : base(message, inner, token) { }
    /// <summary>The bad rows that the server logged before the cancel (may be empty).</summary>
    public IReadOnlyList<SmartWireBadRow> BadRows { get; init; } = Array.Empty<SmartWireBadRow>();
    /// <summary>The number of rows that the load sent.</summary>
    public long? RowsSent { get; init; }
}
