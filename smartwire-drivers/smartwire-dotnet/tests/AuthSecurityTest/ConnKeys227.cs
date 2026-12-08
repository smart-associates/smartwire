using System.Net;
using System.Net.Sockets;
using SmartAssociates.SmartWire;

// (#227) An unknown connection string key, or a bad SecurityLevel,
// SslVerify or RequireForwardSecrecy value, fails in Open() before any
// network I/O, with an error that names the key and the allowed values.
// Before the fix a typing error (SecurtyLevel=3) gave a cleartext session.
internal static class ConnKeys227
{
    // Open() against a loopback listener that never answers. Returns the
    // error text ("" when Open() did not throw) and whether the driver
    // connected to the listener.
    private static (string Msg, bool Dialled) TryOpen(string extra)
    {
        var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        try
        {
            int port = ((IPEndPoint)l.LocalEndpoint).Port;
            // A key that the test gives replaces the base key (keys must not
            // repeat): extra "Password=...", "User=..." or "Port=..." drops
            // the base key.
            string user = extra.StartsWith("User=") ? "" : "Username=alice;";
            string pass = extra.StartsWith("Password") ? "" : "Password=x;";
            string portKey = extra.StartsWith("Port=") ? "" : $"Port={port};";
            using var c = new SmartWireConnection(
                $"Host=127.0.0.1;{portKey}Database=DB;{user}{pass}{extra}");
            string msg = "";
            // A dial gets no answer from the listener: the handshake read
            // would block, so the open runs on a task with a time limit.
            var t = Task.Run(() => { try { c.Open(); } catch (Exception e) { msg = e.Message; } });
            bool done = t.Wait(1500);
            bool dialled = l.Pending();
            if (!done) msg = "(Open did not return: it dialled the server)";
            return (msg, dialled);
        }
        finally { l.Stop(); }
    }

    public static void Run()
    {
        // Typing errors in a key name: refused, and the error names the key.
        foreach (var (kv, key) in new[]
        {
            ("SecurtyLevel=3", "SecurtyLevel"),
            ("SslVerfy=full", "SslVerfy"),
            ("RequireForwardSecrecey=true", "RequireForwardSecrecey"),
        })
        {
            var (msg, dialled) = TryOpen(kv);
            T.Check(msg.Contains($"unknown connection string key '{key}'") && msg.Contains("did you mean"),
                $"#227 {kv} is refused and the error names the key: {msg}");
            T.Check(msg.Contains("SecurityLevel") && msg.Contains("RequireForwardSecrecy"),
                $"#227 {kv}: the error lists the known keys: {msg}");
            T.Check(!dialled, $"#227 {kv}: refused before any network I/O");
        }

        // A key far from every known key is refused, but not echoed: it can
        // be the tail of an unquoted password.
        {
            var (msg, dialled) = TryOpen("Bogus=1");
            T.Check(msg.Contains("an unknown connection string key at part 6") && !msg.Contains("Bogus"),
                $"#227 Bogus=1 is refused, and the key is not echoed: {msg}");
            T.Check(!dialled, "#227 Bogus=1: refused before any network I/O");
        }

        // A part with no '=' is refused too, never dropped in silence.
        {
            var (msg, dialled) = TryOpen("SecurityLevel3");
            T.Check(msg.Contains("part 6 is not a Key=Value pair") && !msg.Contains("SecurityLevel3"),
                $"#227 a part with no '=' is refused: {msg}");
            T.Check(!dialled, "#227 a part with no '=': refused before any network I/O");
        }

        // Bad values of the security keys: refused before any I/O, and the
        // error names the key and the allowed values.
        foreach (var (kv, want) in new[]
        {
            ("SecurityLevel=9", "SecurityLevel must be 0, 1, 2 or 3"),
            ("SecurityLevel=abc", "SecurityLevel must be 0, 1, 2 or 3"),
            ("SecurityLevel=-1", "SecurityLevel must be 0, 1, 2 or 3"),
            ("SecurityLevel=", "SecurityLevel must be 0, 1, 2 or 3"),
            ("SslVerify=strict", "SslVerify must be none, ca or full"),
            ("RequireForwardSecrecy=yes", "RequireForwardSecrecy must be true or false"),
            ("Port=abc", "Port must be"),
        })
        {
            var (msg, dialled) = TryOpen(kv);
            T.Check(msg.Contains(want), $"#227 {kv} gives '{want}': {msg}");
            T.Check(!dialled, $"#227 {kv}: refused before any network I/O");
        }

        // Review of PR: no error echoes a value or the text of a part. An
        // unquoted password with ';' splits into parts; its tail must never
        // reach an exception message (or a log).
        const string Secret = "Tail7Secret";
        foreach (var (kv, what) in new[]
        {
            ($"Password=ab;{Secret}", "an unquoted password with ';' (tail with no '=')"),
            ($"Password=ab;{Secret}=x", "an unquoted password with ';' (tail with '=')"),
            ($"Password=ab;c d{Secret}=x", "an unquoted password with ';' (tail with a blank in the key)"),
            ($"Password=\"ab;{Secret}", "a quoted password with no closing quote"),
            ($"Password=\"ab\"{Secret}", "text after the closing quote"),
            ($"SecurityLevel={Secret}", "a bad SecurityLevel"),
            ($"Port={Secret}", "a bad Port"),
            ($"SslVerify={Secret}", "a bad SslVerify"),
            ($"RequireForwardSecrecy={Secret}", "a bad RequireForwardSecrecy"),
            ($"Kerberos={Secret}", "a bad Kerberos"),
            ($"RemoteSourceRewrite={Secret}", "a bad RemoteSourceRewrite"),
        })
        {
            var (msg, dialled) = TryOpen(kv);
            T.Check(msg.Length > 0 && !msg.Contains("Tail7") && !msg.Contains("ab;"),
                $"#227 {what}: the error contains no value text: {msg}");
            T.Check(!dialled, $"#227 {what}: refused before any network I/O");
        }
        {
            var (msg, _) = TryOpen($"Password=ab;{Secret}");
            T.Check(msg.Contains("part 6 is not a Key=Value pair"), $"#227 the error gives the part number: {msg}");
            (msg, _) = TryOpen($"Password=ab;c d{Secret}=x");
            T.Check(msg.Contains("an unknown connection string key at part 6"),
                $"#227 a key that is not a plain name is not echoed: {msg}");
        }

        // Review of PR #279: a repeated key is refused (it won last before:
        // "SecurityLevel=3;...;SecurityLevel=0" gave cleartext).
        foreach (var (kv, key) in new[]
        {
            ("SecurityLevel=3;SecurityLevel=0", "SecurityLevel"),
            ("SslVerify=full;sslverify=none", "SslVerify"),
            ("SslRootCert=/a.pem;SslRootCert=/b.pem", "SslRootCert"),
            ("RequireForwardSecrecy=true;RequireForwardSecrecy=false", "RequireForwardSecrecy"),
            ("Kerberos=true;Kerberos=false", "Kerberos"),
            ("Password=x;SecurityLevel=3;SecurityLevel=0", "SecurityLevel"),
            ("User=bob;Username=eve", "Username"),
        })
        {
            var (msg, dialled) = TryOpen(kv);
            T.Check(msg.Contains($"key '{key}' is given twice"), $"#227 a repeated {key} is refused: {msg}");
            T.Check(!dialled, $"#227 a repeated {key}: refused before any network I/O");
        }
        // An unquoted password with ';' that hides a security key behind a
        // key the string already has: refused as a repeat, value not shown.
        {
            var (msg, _) = TryOpen("Password=s3cr;SecurityLevel=0;SecurityLevel=3");
            T.Check(msg.Contains("is given twice") && !msg.Contains("s3cr"), $"#227 password tail 'SecurityLevel=0' is refused: {msg}");
        }
        // A short unknown key (under 4 characters) is never echoed: it can
        // be a short password tail.
        {
            var (msg, _) = TryOpen("Password=s3cr;Hst=x");
            T.Check(msg.Contains("an unknown connection string key at part 6") && !msg.Contains("Hst"),
                $"#227 a short unknown key is not echoed: {msg}");
        }
        // A Session.<name> key whose name is not plain: refused, not echoed.
        // A bad session value from the connection string is not shown.
        {
            var (msg, dialled) = TryOpen("Password=ab;Session.x y=1");
            T.Check(msg.Contains("Session.<name> key at part 6") && !msg.Contains("x y"), $"#227 a non-plain session key is not echoed: {msg}");
            T.Check(!dialled, "#227 a non-plain session key: refused before any network I/O");
            (msg, _) = TryOpen($"Session.priority={Secret}");
            T.Check(msg.Contains("invalid value") && !msg.Contains("Tail7"), $"#227 a bad session value is not shown: {msg}");
        }

        // Quoted values: ';' and doubled quotes are kept, the quotes go.
        foreach (var (cs, want) in new[]
        {
            ("Password=\"a;b\"", "a;b"),
            ("Password='a;b'", "a;b"),
            ("Password = \"a\"\"b;c\" ", "a\"b;c"),
            ("Password='it''s'", "it's"),
            ("Password=plain ", "plain"),
            ("Password=\"\"", ""),
        })
        {
            string got;
            try { got = SmartWireConnection.Parse("Host=h;" + cs + ";Database=d")["password"]; }
            catch (Exception e) { got = "ERR " + e.Message; }
            T.Check(got == want, $"#227 quoting: {cs} gives the password [{want}], got [{got}]");
        }
        {
            // A quoted password with ';' reaches the server.
            var (msg, dialled) = TryOpen("Password=\"a;b\"");
            T.Check(dialled, $"#227 a quoted password with ';' connects: {msg}");
        }

        // Every documented key, any case, with a valid value, still passes
        // the checks and reaches the server.
        foreach (var kv in new[]
        {
            "SecurityLevel=0", "securitylevel=1", "SECURITYLEVEL=2", " SecurityLevel = 3 ",
            "SslVerify=none", "RequireForwardSecrecy=false", "Kerberos=false",
            "KerberosUsername=;KerberosPassword=;KerberosDomain=",
            "RemoteSourceRewrite=true", "LocalDataDir=/tmp", "Session.priority=normal",
            "User=bob", ";;",
        })
        {
            var (msg, dialled) = TryOpen(kv);
            T.Check(dialled, $"#227 the valid key '{kv}' still reaches the server: {msg}");
        }
    }
}
