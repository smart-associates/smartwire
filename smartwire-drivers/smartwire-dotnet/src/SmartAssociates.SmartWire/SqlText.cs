namespace SmartAssociates.SmartWire;

/// <summary>
/// The one place that reads the comment and quote rules of NPS SQL text for
/// the driver's own scanners (the statement splitter, the @name scanner, the
/// REMOTESOURCE rewrite and the check of catalog text in a DDL rule).
///
/// NPS block comments NEST (proven live on NPS 7.2 and 11.2): a comment ends
/// at the "*/" that matches its own "/*". A scanner that stops at the first
/// "*/" reads the rest of the comment as SQL, so a ';' or a COMMIT inside a
/// nested comment would look like real code. Every scanner counts the depth
/// through this class, so no scanner has its own rule.
/// </summary>
internal static class SqlText
{
    /// <summary>The index after the comment that starts at <paramref name="i"/>
    /// (which must point at a "/*"), or -1 when the comment is not closed.</summary>
    internal static int SkipBlockComment(string s, int i)
    {
        int depth = 0, n = s.Length;
        while (i < n)
        {
            if (string.CompareOrdinal(s, i, "/*", 0, 2) == 0) { depth++; i += 2; }
            else if (string.CompareOrdinal(s, i, "*/", 0, 2) == 0) { i += 2; if (--depth == 0) return i; }
            else i++;
        }
        return -1;
    }

    /// <summary>The indexes of the code characters of the text: every
    /// non-blank character outside comments. A literal or a quoted name
    /// counts once, at its opening quote. A literal, a quoted name or a
    /// block comment that does not end throws SmartWireException.</summary>
    internal static List<int> CodePositions(string text)
    {
        var positions = new List<int>();
        int i = 0, n = text.Length;
        while (i < n)
        {
            char c = text[i];
            if (c is '\'' or '"')
            {
                int j = i + 1;
                while (true)
                {
                    int k = text.IndexOf(c, j);
                    if (k < 0)
                        throw new SmartWireException($"unterminated {(c == '\'' ? "string literal" : "quoted identifier")} at offset {i} in statement");
                    if (k + 1 < n && text[k + 1] == c) { j = k + 2; continue; }
                    positions.Add(i);
                    i = k + 1;
                    break;
                }
            }
            else if (c == '-' && i + 1 < n && text[i + 1] == '-')
            {
                int k = text.IndexOf('\n', i);
                i = k < 0 ? n : k + 1;
            }
            else if (c == '/' && i + 1 < n && text[i + 1] == '*')
            {
                int e = SkipBlockComment(text, i);
                if (e < 0) throw new SmartWireException($"unterminated /* comment at offset {i} in statement");
                i = e;
            }
            else
            {
                if (!char.IsWhiteSpace(c)) positions.Add(i);
                i++;
            }
        }
        return positions;
    }
}
