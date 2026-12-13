namespace SmartAssociates.SmartWire.Protocol;

/// <summary>
/// (#107) The driver announces client type 2 (ODBC), so that a Kerberos user
/// gets the sendauth exchange with a verified AP-REP. NPS 7.2 and 11.2 then
/// refuse the external-table option REMOTESOURCE 'jdbc' or 'dotnet'
/// ("Remotesource option of external table was not defined to load/unload
/// using a odbc/oledb client"). This rewrites that option value to 'odbc', as
/// the JDBC and Python drivers do. The data-channel protocol is the same for
/// every value.
///
/// Only the option itself changes. The scanner skips string literals, quoted
/// identifiers and comments, needs the keyword as a word of its own, and
/// touches only a statement that contains the word EXTERNAL. The value keeps
/// its form: quoted stays quoted, bare stays bare. Same rules and tests as
/// the JDBC RemoteSource class.
/// </summary>
internal static class RemoteSource
{
    private static readonly string[] From = { "jdbc", "dotnet" };
    private const string To = "odbc";

    public static string? Rewrite(string? sql)
    {
        if (sql is null || !ContainsWord(sql, "external") || !ContainsWord(sql, "remotesource")) return sql;
        System.Text.StringBuilder? sb = null;
        int copied = 0, i = 0, n = sql.Length;
        while (i < n)
        {
            char c = sql[i];
            if (c == '\'' || c == '"') { i = SkipQuoted(sql, i, c); continue; }
            if (c == '-' && i + 1 < n && sql[i + 1] == '-') { i = SkipLine(sql, i); continue; }
            if (c == '/' && i + 1 < n && sql[i + 1] == '*') { i = SkipBlock(sql, i); continue; }
            if (IsIdent(c))
            {
                int end = i;
                while (end < n && IsIdent(sql[end])) end++;
                bool wordStart = i == 0 || !IsIdentOrDot(sql[i - 1]);
                if (wordStart && end - i == 12
                    && string.Compare(sql, i, "remotesource", 0, 12, StringComparison.OrdinalIgnoreCase) == 0
                    && (end >= n || sql[end] != '.'))
                {
                    var v = Value(sql, end);
                    if (v is { } r)
                    {
                        sb ??= new System.Text.StringBuilder(n);
                        sb.Append(sql, copied, r.start - copied).Append(To);
                        copied = r.end;
                        i = r.next;
                        continue;
                    }
                }
                i = end;
                continue;
            }
            i++;
        }
        if (sb is null) return sql;
        return sb.Append(sql, copied, n - copied).ToString();
    }

    private static (int start, int end, int next)? Value(string s, int p)
    {
        int n = s.Length, q = p;
        while (q < n && char.IsWhiteSpace(s[q])) q++;
        if (q >= n) return null;
        bool quoted = s[q] == '\'';
        if (!quoted && q == p) return null;   // a bare value needs white space first
        int start = quoted ? q + 1 : q;
        foreach (var f in From)
        {
            int end = start + f.Length;
            if (end > n || string.Compare(s, start, f, 0, f.Length, StringComparison.OrdinalIgnoreCase) != 0) continue;
            if (quoted)
            {
                if (end < n && s[end] == '\'') return (start, end, end + 1);
            }
            else if (end >= n || !(IsIdentOrDot(s[end]) || s[end] == '\'' || s[end] == '-'))
            {
                return (start, end, end);
            }
        }
        return null;
    }

    private static bool ContainsWord(string s, string w)
    {
        int n = s.Length, k = w.Length;
        for (int i = 0; i + k <= n; i++)
            if (string.Compare(s, i, w, 0, k, StringComparison.OrdinalIgnoreCase) == 0
                && (i == 0 || !IsIdentOrDot(s[i - 1]))
                && (i + k == n || !IsIdent(s[i + k])))
                return true;
        return false;
    }

    private static bool IsIdent(char c) => char.IsLetterOrDigit(c) || c == '_' || c == '$';
    private static bool IsIdentOrDot(char c) => IsIdent(c) || c == '.';

    private static int SkipQuoted(string s, int i, char q)
    {
        int n = s.Length, j = i + 1;
        while (j < n)
        {
            if (s[j] == q)
            {
                if (j + 1 < n && s[j + 1] == q) { j += 2; continue; }   // doubled quote
                return j + 1;
            }
            j++;
        }
        return n;
    }

    private static int SkipLine(string s, int i)
    {
        int j = s.IndexOf('\n', i);
        return j < 0 ? s.Length : j + 1;
    }

    private static int SkipBlock(string s, int i)
    {
        // NPS block comments nest, so the comment ends at the "*/" that
        // matches its own "/*". A REMOTESOURCE word inside a nested comment
        // is then still a comment and the scanner must not rewrite it.
        int e = SqlText.SkipBlockComment(s, i);
        return e < 0 ? s.Length : e;
    }
}
