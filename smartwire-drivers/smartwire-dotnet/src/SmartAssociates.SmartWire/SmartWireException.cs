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
}
