using System.Diagnostics;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using SmartAssociates.SmartWire;

// (#180, #134) TLS against a loopback fake NPS that offers TLS ('S') and
// then runs a real TLS server with a chosen protocol and cipher suite:
//   RsaOnly  TLS 1.2, TLS_RSA_WITH_AES_256_CBC_SHA256 only (as NPS 7.2)
//   Ecdhe    TLS 1.2, TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384 (as NPS 11.2)
//   Tls13    TLS 1.3
//   NoShared TLS 1.2, a suite the driver does not offer
//   CloseAfterS  answers 'S', then closes the TCP connection (no handshake)
// After TLS it records each handshake opcode and completes a login.
//
// #180 needs a host where OpenSSL sets no system cipher list. The test runs
// itself again as a child process with OPENSSL_CONF = an empty file, which
// gives exactly that, on any Linux host.
internal static class Tls180
{
    internal enum Mode { RsaOnly, Ecdhe, Tls13, NoShared, CloseAfterS }

    internal sealed class TlsNps : IDisposable
    {
        private readonly TcpListener _l;
        private readonly Mode _mode;
        private readonly X509Certificate2 _cert;
        public readonly List<int> OpsAfterTls = new();
        public string ServerError = "";
        public int Port => ((IPEndPoint)_l.LocalEndpoint).Port;

        /// <summary>#1043: the certificate that the server sends.</summary>
        public X509Certificate2 Certificate => _cert;

        public TlsNps(Mode mode, string? san = null)
        {
            _mode = mode;
            _cert = Cert(san);
            _l = new TcpListener(IPAddress.Loopback, 0);
            _l.Start();
            Task.Run(Session);
        }

        private static X509Certificate2 Cert(string? san)
        {
            using var key = RSA.Create(2048);
            var req = new CertificateRequest("CN=fake-nps", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            if (san is not null)
            {
                var b = new SubjectAlternativeNameBuilder();
                b.AddDnsName(san);
                req.CertificateExtensions.Add(b.Build());
            }
            using var c = req.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(1));
            // A round trip through PKCS#12 gives a key that SslStream can use as a server.
            return new X509Certificate2(c.Export(X509ContentType.Pkcs12));
        }

        private void Session()
        {
            try
            {
                using var s = _l.AcceptSocket();
                Stream ns = new NetworkStream(s, true);
                while (true)
                {
                    var (op, body) = Frame(ns);
                    if (op == 11)
                    {
                        // Like NPS: TLS only when the client prefers or demands it.
                        RequestedLevel = (body[2] << 24) | (body[3] << 16) | (body[4] << 8) | body[5];
                        ns.WriteByte((byte)(RequestedLevel >= 2 ? 'S' : 'N'));
                        ns.Flush();
                        continue;
                    }
                    if (op == 12) break;
                    ns.WriteByte((byte)'N');
                    ns.Flush();
                }
                if (_mode == Mode.CloseAfterS) { s.Close(); return; }
                var ssl = new SslStream(ns, false);
                var o = new SslServerAuthenticationOptions
                {
                    ServerCertificate = _cert,
                    EnabledSslProtocols = _mode == Mode.Tls13 ? SslProtocols.Tls13 : SslProtocols.Tls12,
                };
                if (_mode != Mode.Tls13)
                    o.CipherSuitesPolicy = new CipherSuitesPolicy(new[]
                    {
                        _mode switch
                        {
                            Mode.RsaOnly => TlsCipherSuite.TLS_RSA_WITH_AES_256_CBC_SHA256,
                            Mode.Ecdhe => TlsCipherSuite.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
                            _ => TlsCipherSuite.TLS_RSA_WITH_CAMELLIA_256_CBC_SHA,
                        },
                    });
                try { ssl.AuthenticateAsServer(o); }
                catch (Exception e) { ServerError = e.Message; WaitEof(s); return; }
                while (true)
                {
                    var (op, _) = Frame(ssl);
                    lock (OpsAfterTls) OpsAfterTls.Add(op);
                    if (op == 1000) break;
                    ssl.WriteByte((byte)'N');
                    ssl.Flush();
                }
                ssl.Write(Wire155.Cat(new[] { (byte)'R' }, Wire155.BE(0)));
                ssl.Write(Wire155.Cat(new[] { (byte)'Z' }, new byte[8]));
                ssl.Flush();
                while (true)
                {
                    int t = ssl.ReadByte();
                    if (t < 0) return;
                    var m = new byte[4];
                    ssl.ReadExactly(m);
                    int c;
                    while ((c = ssl.ReadByte()) > 0) { }
                    if (c < 0) return;
                    ssl.Write(Wire155.Tag("SET VARIABLE"));
                    ssl.Write(Wire155.Z);
                    ssl.Flush();
                }
            }
            catch (EndOfStreamException) { SawEof = true; }
            catch (Exception) { /* client closed */ }
        }

        /// <summary>After a failed handshake: does the client close its
        /// socket (EOF or reset) within 2 s?</summary>
        private void WaitEof(Socket s)
        {
            try
            {
                s.ReceiveTimeout = 2000;
                var b = new byte[512];
                while (s.Receive(b) > 0) { }
                SawEof = true;
            }
            catch (SocketException e) when (e.SocketErrorCode == SocketError.ConnectionReset) { SawEof = true; }
            catch (Exception) { /* timeout: the client kept the socket open */ }
        }

        /// <summary>The level in the client's TLS negotiation frame.</summary>
        public volatile int RequestedLevel = -1;
        /// <summary>The client closed the socket (EOF at the server).</summary>
        public volatile bool SawEof;

        private static (int op, byte[] body) Frame(Stream s)
        {
            var h = new byte[4];
            s.ReadExactly(h);
            int len = (h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3];
            var b = new byte[len - 4];
            s.ReadExactly(b);
            return ((b[0] << 8) | b[1], b);
        }

        public List<int> Ops() { Thread.Sleep(300); lock (OpsAfterTls) return new List<int>(OpsAfterTls); }
        public void Dispose() { _l.Stop(); _cert.Dispose(); }
    }

    /// <summary>#227 review: a key must not repeat, so the default
    /// SecurityLevel=3 goes in only when the test gives no SecurityLevel.</summary>
    private static string Level3(string extra) =>
        extra.Contains("SecurityLevel=", StringComparison.OrdinalIgnoreCase) ? "" : ";SecurityLevel=3";

    internal static string Open(TlsNps f, string extra, List<string>? log = null)
    {
        var old = SmartWireConnection.DebugLog;
        if (log is not null) SmartWireConnection.DebugLog = s => { lock (log) log.Add(s); };
        try
        {
            using var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p{Level3(extra)}{extra}");
            var t = Task.Run(() => { c.Open(); });
            if (!t.Wait(15000)) return "BAD hang";
            return "OK";
        }
        catch (AggregateException ae) when (ae.InnerException is SmartWireException e) { return e.Message; }
        catch (AggregateException ae) { return "BAD " + ae.InnerException?.GetType().Name + ": " + ae.InnerException?.Message; }
        finally { SmartWireConnection.DebugLog = old; }
    }

    /// <summary>Open, and keep the connection object undisposed, so that a
    /// test sees whether the driver itself closed the socket.</summary>
    private static string OpenHeld(TlsNps f, string extra, List<SmartWireConnection> held)
    {
        var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p{Level3(extra)}{extra}");
        held.Add(c);
        try
        {
            var t = Task.Run(() => { c.Open(); });
            if (!t.Wait(15000)) return "BAD hang";
            return "OK";
        }
        catch (AggregateException ae) when (ae.InnerException is SmartWireException e) { return e.Message; }
        catch (AggregateException ae) { return "BAD " + ae.InnerException?.GetType().Name + ": " + ae.InnerException?.Message; }
    }

    /// <summary>Run in the parent: start the child with no system cipher list.</summary>
    public static void Run()
    {
        if (!OperatingSystem.IsLinux()) { Console.WriteLine("Tls180: skipped (CipherSuitesPolicy needs Linux OpenSSL)"); return; }
        string conf = Path.Combine(Path.GetTempPath(), $"sw180_empty_{Environment.ProcessId}.cnf");
        File.WriteAllText(conf, "");
        try
        {
            var psi = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
            string self = typeof(Tls180).Assembly.Location;
            if (!Environment.ProcessPath!.EndsWith("AuthSecurityTest", StringComparison.Ordinal)) psi.ArgumentList.Add(self);
            psi.ArgumentList.Add("--tls-child");
            psi.Environment["OPENSSL_CONF"] = conf;
            using var p = Process.Start(psi)!;
            string stdout = p.StandardOutput.ReadToEnd();
            string stderr = p.StandardError.ReadToEnd();
            p.WaitForExit();
            foreach (var line in stdout.Split('\n', StringSplitOptions.RemoveEmptyEntries))
            {
                if (line.StartsWith("CHECK "))
                {
                    var parts = line.Split(' ', 3);
                    T.Check(parts[1] == "1", "Tls180 child (OPENSSL_CONF empty): " + parts[2]);
                }
            }
            T.Check(p.ExitCode == 0 && stdout.Contains("CHILD DONE"), $"Tls180 child ran to its end (exit {p.ExitCode}): {stderr.Split('\n').FirstOrDefault()}");
        }
        finally { File.Delete(conf); }
    }

    /// <summary>#134: RequireForwardSecrecy is ignored when TLS is off.</summary>
    /// <summary>#134 amendments: RequireForwardSecrecy=true demands TLS. A
    /// server that declines TLS ('N') gets no login byte and sees EOF, and
    /// SecurityLevel=1 (never TLS) fails before any network I/O. Without the
    /// key, cleartext is unchanged.</summary>
    public static void NoTls()
    {
        static string OpenErr(Wire155.Nps f, string extra)
        {
            try
            {
                using var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p{extra}");
                c.Open();
                return "OK";
            }
            catch (Exception x) { return x.Message; }
        }
        const string Want = "require_forward_secrecy needs a TLS session, but the server declined TLS (or the security level allows cleartext); the connection was closed before authentication.";
        foreach (var level in new[] { "", ";SecurityLevel=0", ";SecurityLevel=2" })
        {
            using var f = new Wire155.Nps();
            string e = OpenErr(f, level + ";RequireForwardSecrecy=true");
            List<int> ops;
            lock (f.HsOps) ops = new List<int>(f.HsOps);
            T.Check(e.Contains(Want), $"#134 RequireForwardSecrecy=true{level}: a server that declines TLS is refused: {e}");
            T.Check(!ops.Contains(3) && ops.LastOrDefault() == 11, $"#134 RequireForwardSecrecy=true{level}: no login byte reaches the server: [{string.Join(",", ops)}]");
            Thread.Sleep(300);
            T.Check(f.SawEof, $"#134 RequireForwardSecrecy=true{level}: the refusal closes the socket: EOF at the server");
        }
        {
            using var f = new Wire155.Nps();
            string e = OpenErr(f, ";SecurityLevel=1;RequireForwardSecrecy=true");
            Thread.Sleep(200);
            bool accepted;
            lock (f.HsOps) accepted = f.Accepted;
            T.Check(e.Contains("require_forward_secrecy needs a TLS session") && e.Contains("SecurityLevel=1"), $"#134 RequireForwardSecrecy=true with SecurityLevel=1 (only unsecured) fails: {e}");
            T.Check(!accepted, "#134 SecurityLevel=1 with RequireForwardSecrecy=true: no network I/O");
        }
        // PR #194 review: SecurityLevel=3 or SslVerify=ca with the key also
        // gets the amendment text, and the driver closes the socket itself
        // (the connection object is not disposed before the check).
        foreach (var extra in new[] { ";SecurityLevel=3", ";SecurityLevel=2;SslVerify=ca" })
        {
            using var f = new Wire155.Nps();
            var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p{extra};RequireForwardSecrecy=true");
            string e;
            try { c.Open(); e = "OK"; } catch (Exception x) { e = x.Message; }
            Thread.Sleep(300);
            T.Check(e.Contains(Want), $"#134 RequireForwardSecrecy=true{extra}: the amendment text: {e}");
            T.Check(f.SawEof, $"#134 RequireForwardSecrecy=true{extra}: EOF at the server before the connection object is disposed");
            c.Dispose();
        }
        {
            // A refusal without the key (SecurityLevel=3, server 'N') also
            // closes the socket at once.
            using var f = new Wire155.Nps();
            var c = new SmartWireConnection($"Host=127.0.0.1;Port={f.Port};Database=D;Username=u;Password=p;SecurityLevel=3");
            string e;
            try { c.Open(); e = "OK"; } catch (Exception x) { e = x.Message; }
            Thread.Sleep(300);
            T.Check(e.Contains("refusing to continue in cleartext") && f.SawEof, $"SecurityLevel=3, server 'N': refused, EOF at the server ({f.SawEof}): {e}");
            c.Dispose();
        }
        {
            // Without the option, a server that declines TLS still connects.
            using var f = new Wire155.Nps();
            string e = OpenErr(f, "");
            T.Check(e == "OK", $"#134 without RequireForwardSecrecy, cleartext is unchanged: {e}");
        }
    }

    private static void C(bool ok, string what) => Console.WriteLine($"CHECK {(ok ? 1 : 0)} {what.Replace('\n', ' ')}");

    /// <summary>Run in the child (OPENSSL_CONF = an empty file).</summary>
    public static int Child()
    {
        // #180: the default must reach an NPS 7.2-like server (static RSA only).
        using (var f = new TlsNps(Mode.RsaOnly))
        {
            var log = new List<string>();
            string e = Open(f, "", log);
            C(e == "OK", $"#180 RSA-only TLS 1.2 server: the default connects: {e}; server: {f.ServerError}");
            // #134 phase 2: one WARNING per connection, with protocol and cipher.
            var w = log.Where(x => x.Contains("without forward secrecy")).ToList();
            C(w.Count == 1 && w[0].Contains("TLSv1.2") && w[0].Contains("TLS_RSA_WITH_AES_256_CBC_SHA256") && w[0].Contains("RequireForwardSecrecy"),
                $"#134 one forward-secrecy warning with protocol and cipher: {string.Join(" | ", w)}");
        }
        using (var f = new TlsNps(Mode.RsaOnly))
        {
            string e = Open(f, ";RequireForwardSecrecy=true");
            C(e.Contains("forward secrecy") && e.Contains("TLSv1.2") && e.Contains("TLS_RSA_WITH_AES_256_CBC_SHA256"),
                $"#134 RequireForwardSecrecy=true refuses a static RSA session, naming protocol and cipher: {e}");
            var ops = f.Ops();
            C(ops.Count == 0, $"#134 the refusal sends nothing after TLS (no USER, no password): [{string.Join(",", ops)}]");
            C(f.SawEof, "#134 the refusal closes the socket: EOF at the server");
        }
        // #134 amendment 2: with the key, "prefer unsecured" (0, the default)
        // ASKS for TLS like "prefer secured", so a server that offers TLS
        // connects over TLS.
        foreach (var lvl in new[] { ";SecurityLevel=0", ";SecurityLevel=2" })
        {
            using var f = new TlsNps(Mode.Ecdhe);
            string e = Open(f, lvl + ";RequireForwardSecrecy=true");
            C(e == "OK" && f.RequestedLevel == 2, $"#134 RequireForwardSecrecy=true{lvl} asks for TLS (level {f.RequestedLevel}) and connects over ECDHE: {e}; server: {f.ServerError}");
        }
        foreach (var mode in new[] { Mode.Ecdhe, Mode.Tls13 })
        {
            using var f = new TlsNps(mode);
            var log = new List<string>();
            string e = Open(f, ";RequireForwardSecrecy=true", log);
            C(e == "OK", $"#134 {mode}: RequireForwardSecrecy=true connects: {e}; server: {f.ServerError}");
            C(!log.Any(x => x.Contains("without forward secrecy")), $"#134 {mode}: no forward-secrecy warning");
        }
        // #180: a handshake failure (no shared cipher) is not a certificate error.
        using (var f = new TlsNps(Mode.NoShared))
        {
            string e = Open(f, "");
            C(e != "OK" && !e.Contains("certificate verification failed") && e.Contains("handshake"),
                $"#180 no shared cipher: the error names the handshake, not the certificate: {e}");
        }
        // PR #194 review: every handshake failure closes the socket at once
        // (EOF at the server while the connection object is still alive),
        // and each failure keeps its own class.
        var held = new List<SmartWireConnection>();
        using (var f = new TlsNps(Mode.NoShared))
        {
            string e = OpenHeld(f, "", held);
            Thread.Sleep(300);
            C(e.Contains("before the server certificate") && f.SawEof, $"#180 a handshake failure closes the socket (EOF at the server: {f.SawEof}): {e}");
        }
        using (var f = new TlsNps(Mode.Ecdhe))
        {
            string e = OpenHeld(f, ";SslVerify=ca", held);
            Thread.Sleep(300);
            C(e.Contains("certificate verification failed"), $"#180 an untrusted certificate with SslVerify=ca is a certificate error: {e}");
            C(f.SawEof, "#180 a rejected certificate closes the socket: EOF at the server");
        }
        using (var f = new TlsNps(Mode.CloseAfterS))
        {
            string e = OpenHeld(f, "", held);
            C(e.Contains("the server closed the connection during the TLS handshake"), $"#180 a server that closes TCP in the handshake is named: {e}");
        }
        foreach (var c in held) c.Dispose();
        Console.WriteLine("CHILD DONE");
        return 0;
    }
}
