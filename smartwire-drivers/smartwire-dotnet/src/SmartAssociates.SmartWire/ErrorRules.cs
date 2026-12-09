using System.Reflection;
using System.Text.Json;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #817: NPS sends no SQLSTATE in its error frame, only the text (measured
/// live on NPS 7.2 and 11.2). The rows of error-rules.json map the server
/// text to a SQLSTATE: the first active row in rule_order whose 'match' is a
/// case-insensitive part of the text wins. A text that matches no row gives
/// null, never a guessed code. The table is data: the embedded file is a
/// byte copy of the Python driver's error-rules.json (a test checks it), so
/// one changed row changes the mapping of both drivers.
/// </summary>
internal static class ErrorRules
{
    internal sealed record Rule(int Order, string Match, string SqlState);

    private const string ResourceName = "SmartAssociates.SmartWire.error-rules.json";

    private static readonly Lazy<IReadOnlyList<Rule>> Shipped = new(() => Parse(ShippedText()));

    internal static byte[] ShippedBytes()
    {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName)
            ?? throw new InvalidOperationException(ResourceName + " is not embedded");
        using var m = new MemoryStream();
        s.CopyTo(m);
        return m.ToArray();
    }

    private static string ShippedText() => System.Text.Encoding.UTF8.GetString(ShippedBytes());

    /// <summary>The active rows of a rules document, in rule_order.</summary>
    internal static IReadOnlyList<Rule> Parse(string json)
    {
        using var doc = JsonDocument.Parse(json);
        var rules = new List<Rule>();
        foreach (var r in doc.RootElement.GetProperty("rules").EnumerateArray())
        {
            if (!r.GetProperty("is_active").GetBoolean()) continue;
            rules.Add(new Rule(r.GetProperty("rule_order").GetInt32(),
                r.GetProperty("match").GetString()!, r.GetProperty("sqlstate").GetString()!));
        }
        // A stable sort: two rows with the same rule_order keep file order.
        return rules.Select((r, i) => (r, i)).OrderBy(x => x.r.Order).ThenBy(x => x.i).Select(x => x.r).ToList();
    }

    /// <summary>The SQLSTATE for a server error text, or null.</summary>
    internal static string? SqlStateFor(string serverText, IReadOnlyList<Rule>? rules = null)
    {
        foreach (var r in rules ?? Shipped.Value)
            if (serverText.Contains(r.Match, StringComparison.OrdinalIgnoreCase)) return r.SqlState;
        return null;
    }
}
