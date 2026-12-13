// The NPS wire protocol: handshake, authentication, query channel, dbos
// tuple decoding, and external tables — over a TcpClient (or SslStream when
// the appliance negotiates TLS).
//
// Ported from Smart Associates' fully-debugged JDBC driver and verified live
// against NPS 7.2 (CP_VERSION 3, MD5 auth) and NPS 11.2 (CP_VERSION 5,
// SHA-256 auth). Every framing rule here was confirmed by raw wire capture —
// see the program's PROTOCOL.md for the byte-level spec.

using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;   // TLS verification (GH #3)
using System.Text;

namespace SmartAssociates.SmartWire.Protocol;

/// <summary>A column of a result set: name + PG-style type OID.</summary>
public sealed record NpsColumn(string Name, int Oid);

/// <summary>
/// A decoded result set. Values arrive from the appliance as text (or are
/// rendered to text by the dbos decoder); null = SQL NULL.
/// </summary>
public sealed class NpsResult
{
    public List<NpsColumn> Columns { get; } = new();
    public List<string?[]> Rows { get; } = new();
}

/// <summary>
/// #155: the answer to one statement of a (multi-statement) query text, in
/// server order: its result set (null when it has none), its affected-row
/// count (-1 when the tag has none) and its command tag.
/// </summary>
public sealed record NpsStatementResult(NpsResult? ResultSet, long UpdateCount, string Tag);

/// <summary>
/// The low-level wire client. One in-flight statement per connection (the
/// protocol is strictly request/response). The public ADO.NET surface
/// (SmartWireConnection/Command/DataReader) wraps this class.
/// </summary>
/// <summary>#816: takes the rows of a streamed query. Row may block until
/// the reader has room; decode runs only for a row that the sink keeps.</summary>
internal interface IRowSink
{
    void Set(NpsResult header);
    void Row(Func<string?[]> decode);
    void Done(long updateCount);
    /// <summary>#995: the next row could not be decoded (the statement
    /// fails at its end with SQLSTATE 22021).</summary>
    void RowFailed();
}

public sealed class WireProtocol : IDisposable
{
    // ---- HSV2 handshake opcodes / auth codes / the master key --------------

    private const ushort HSV2_CLIENT_BEGIN = 1, HSV2_DB = 2, HSV2_USER = 3,
        HSV2_REMOTE_PID = 6, HSV2_CLIENT_TYPE = 8, HSV2_PROTOCOL = 9,
        HSV2_SSL_NEGOTIATE = 11, HSV2_SSL_CONNECT = 12, HSV2_64BIT_VARLENA = 17,
        HSV2_CLIENT_DONE = 1000;
    private const ushort CP_VERSION_5 = 5;

    // THE MASTER KEY (verified live NPS 7.2 + 11.2): announce a "blessed"
    // client type and the appliance treats us as trusted on EVERY generation.
    // (#107) Announce ODBC (2), as every other SmartWire driver does. With
    // type 3 (JDBC/.NET) a Kerberos user gets the GSS exchange (code 7), and
    // NPS 7.2 and 11.2 end it with AUTH_OK and no AP-REP, so the server never
    // proves its identity. Any other type gets KRB5 sendauth (code 2), whose
    // AP-REP the driver verifies. An ODBC session refuses REMOTESOURCE 'jdbc'
    // (measured 2026-11-11 on 7.2 and 11.2), so QueryCore rewrites it (see
    // RemoteSource).
    internal const ushort AnnouncedClientType = 2;

    private const int AUTH_REQ_OK = 0, AUTH_REQ_KRB5 = 2, AUTH_REQ_PASSWORD = 3, AUTH_REQ_MD5 = 5,
        AUTH_REQ_SHA256 = 6, AUTH_REQ_GSS = 7, AUTH_REQ_GSS_CONTINUE = 8;

    // dbos field type codes (the DBOS engine enum, not PG OIDs)
    private const int NZ_DOUBLE = 2, NZ_INT = 3, NZ_FLOAT = 4, NZ_DATE = 6, NZ_NUMERIC = 7,
        NZ_TIME = 8, NZ_TIMESTAMP = 9, NZ_INTERVAL = 10, NZ_TIMETZ = 11, NZ_BOOL = 12,
        NZ_INT1 = 13, NZ_BINARY = 14, NZ_CHAR = 15, NZ_VARCHAR = 16, NZ_UNKNOWN = 18,
        NZ_INT2 = 19, NZ_INT8 = 20, NZ_VARFIXEDCHAR = 21, NZ_GEOMETRY = 22,
        NZ_VARBINARY = 23, NZ_NCHAR = 25, NZ_NVARCHAR = 26, NZ_JSON = 30,
        NZ_JSONB = 31, NZ_JSONPATH = 32;

    // external-table block protocol statuses
    private const int EXTAB_SOCK_DATA = 1, EXTAB_SOCK_ERROR = 2, EXTAB_SOCK_DONE = 3;

    private TcpClient? _tcp;
    private System.Net.IPEndPoint? _peer;
    /// <summary>The connected peer address that the cancel dials. Settable
    /// for tests.</summary>
    internal System.Net.IPEndPoint? Peer { get { lock (_runLock) return _peer; } set { lock (_runLock) _peer = value; } }
    private Stream _s = Stream.Null;
    public string Host = "", Database = "", User = "";

    /// <summary>#1024: the first statement of every session. The text must
    /// start with "Release"; NPS compares the version number.</summary>
    internal const string ClientVersionSql = "SET CLIENT_VERSION = 'Release 12.0.5.0'";

    /// <summary>Affected-row count from the last command tag ("INSERT 0 5"); -1 if none.</summary>
    public long LastUpdateCount = -1;

    private DbosDesc? _dbos;
    /// <summary>#949: the decoder of CHAR, VARCHAR and VARFIXEDCHAR in a
    /// table scan (connection string key char_varchar_encoding).</summary>
    internal CharVarcharEncoding CharVarcharEncoding { get; set; } = CharVarcharEncoding.Latin9;
    /// <summary>#1063: the decoder of JSON, JSONB and JSONPATH values
    /// (connection string key json_encoding).</summary>
    internal JsonEncoding JsonEncoding { get; set; } = JsonEncoding.Auto;
    /// <summary>#1063: the type OIDs of JSON, JSONB and JSONPATH in a
    /// text-format row description (measured on NPS 11.2).</summary>
    internal const int OidJson = 2652, OidJsonb = 2653, OidJsonpath = 2654;
    /// <summary>#949: the first CHAR or VARCHAR decode error of this answer.
    /// The reader keeps no row after it, reads on to 'Z' and then fails the
    /// statement, so the connection stays in step.</summary>
    private string? _charDecodeError;
    private KerberosAuth.Options _krb5Opts = new();

    /// <summary>Set by DoGssApiAuth/(unsupported DoKrb5Auth) so callers/tests can
    /// record which auth code the appliance actually negotiated — a key finding
    /// per driver, since PROTOCOL.md's documented code (KRB5=2) and the code
    /// this appliance actually sends (GSS=7) differ (see dotnet-kerberos-report.md).</summary>
    public int? LastKerberosAuthCode { get; private set; }

    /// <summary>True once a GSS exchange ended with AUTH_OK (#42). The context
    /// is mutually authenticated only when the server sent an AP-REP. Without
    /// an AP-REP, Kerberos=true refuses the connection; otherwise the driver
    /// warns and sets this flag, and the server identity is not verified (#96).</summary>
    private bool _krbCompleted;

    public bool IsOpen => _tcp?.Connected ?? false;

    /// <summary>#982: an idle pooled session is fit to lend: the socket is
    /// open and shows no data and no end. The server sends nothing to an
    /// idle session, so readable data means an end or a message that the
    /// driver did not ask for; such a session is closed, never lent.</summary>
    internal bool IdleAlive()
    {
        if (_tcp is not { Connected: true } tcp) return false;
        // 9.10.1: bytes that the driver already took from the socket.
        if (_rpos < _rlen || _pendingRead is { IsCompleted: true } || _lateEPossible) return false;
        try { return !tcp.Client.Poll(0, System.Net.Sockets.SelectMode.SelectRead); }
        catch (Exception) { return false; }
    }

    // ---- low-level reads/writes (message envelope is BIG-endian) -----------

    private void Send(byte[] payload)
    {
        // wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
        int total = payload.Length + 4;
        Span<byte> hdr = stackalloc byte[4]
            { (byte)(total >> 24), (byte)(total >> 16), (byte)(total >> 8), (byte)total };
        _s.Write(hdr);
        _s.Write(payload);
        _s.Flush();
    }
    private static byte[] I16(ushort v) => new[] { (byte)(v >> 8), (byte)v };
    private static byte[] I32(int v) => new[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v };
    private static byte[] Str(string s) => Encoding.UTF8.GetBytes(s + "\0");
    private static byte[] Cat(params byte[][] parts)
    {
        var r = new byte[parts.Sum(p => p.Length)];
        int o = 0;
        foreach (var p in parts) { p.CopyTo(r, o); o += p.Length; }
        return r;
    }
    private byte ReadByte()
    {
        if (!_buffered)
        {
            int b = _s.ReadByte();
            if (b < 0) throw new SmartWireException("connection closed by server");
            return (byte)b;
        }
        if (_rpos == _rlen && !FillA(false).GetAwaiter().GetResult())
            throw new SmartWireException("connection closed by server");
        return _rb[_rpos++];
    }
    /// <summary>Upper bound for one server-supplied length (#52). A real
    /// message body is far smaller; 1 GiB is the 64-bit varlena ceiling.</summary>
    internal const int MaxMessageBytes = 1 << 30;
    private const int ReadChunk = 1 << 20;

    /// <summary>Read exactly n bytes. n comes from the server (#52): a
    /// negative or absurd length is a protocol error, never an
    /// OverflowException, and the buffer grows only as bytes arrive, so a
    /// lying length followed by EOF cannot force a huge allocation.</summary>
    private byte[] ReadN(int n) => ReadNA(n, false).GetAwaiter().GetResult();
    private int ReadI32()
    {
        var b = ReadN(4);
        return (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
    }

    // #1016: the same reads with real async socket I/O. With async=false
    // they call the sync reads, so the sync path and the async path run one
    // code path (QueryCoreA), and the sync path keeps its thread.
    private readonly byte[] _oneByte = new byte[1];
    private async ValueTask<byte> ReadByteA(bool async)
    {
        if (!async) return ReadByte();
        if (!_buffered)
        {
            int r = await _s.ReadAsync(_oneByte.AsMemory(0, 1)).ConfigureAwait(false);
            if (r <= 0) throw new SmartWireException("connection closed by server");
            return _oneByte[0];
        }
        if (_rpos == _rlen && !await FillA(true).ConfigureAwait(false))
            throw new SmartWireException("connection closed by server");
        return _rb[_rpos++];
    }
    private async ValueTask<byte[]> ReadNA(int n, bool async)
    {
        if (n < 0 || n > MaxMessageBytes)
            throw new SmartWireException($"malformed server message: length {n} is out of range");
        var buf = new byte[Math.Min(n, ReadChunk)];
        int off = 0;
        while (off < n)
        {
            if (off == buf.Length)
                Array.Resize(ref buf, (int)Math.Min((long)n, (long)buf.Length * 2));
            int r;
            if (_buffered)
            {
                if (_rpos == _rlen && !await FillA(async).ConfigureAwait(false)) r = 0;
                else
                {
                    r = Math.Min(_rlen - _rpos, buf.Length - off);
                    Buffer.BlockCopy(_rb, _rpos, buf, off, r);
                    _rpos += r;
                }
            }
            else r = async
                ? await _s.ReadAsync(buf.AsMemory(off, buf.Length - off)).ConfigureAwait(false)
                : _s.Read(buf, off, buf.Length - off);
            if (r <= 0) throw new SmartWireException("connection closed mid-message");
            off += r;
        }
        return buf;
    }

    // ---- 9.10.1: the read buffer of the query channel ----------------------
    // The reader takes the bytes of the session from this buffer. The driver
    // must know whether bytes of the answer are already received (here, in
    // the kernel or in the SslStream buffer) before it sends a cancel: a
    // cancel after the complete answer aborts an open transaction (#1025).
    // Only the reader fills the buffer, and only when it is empty. A probe is
    // a normal read whose wait is limited: when it gets no byte in time, the
    // read stays pending and the next fill takes its bytes, so a probe never
    // loses or reorders a byte and never changes the read deadline.

    /// <summary>On after the login: the handshake reads exactly what it needs
    /// (the TLS upgrade takes the stream after a plaintext reply).</summary>
    private bool _buffered;
    private readonly byte[] _rb = new byte[ReadBufferSize];
    /// <summary>Test seam: the size of the read buffer of a new session.</summary>
    internal static int ReadBufferSize = 64 * 1024;
    private int _rpos, _rlen;
    /// <summary>A read into _rb[0..] that a probe started and that has not
    /// been taken yet. Only the reader touches it, under the session lock.</summary>
    private Task<int>? _pendingRead;
    /// <summary>The reader is inside a read of the stream (seq counts reads).</summary>
    private volatile bool _readerInRead;
    private long _readSeq;
    /// <summary>The task of the read that the reader waits for, when that
    /// read is a task (an async read or a probe read). A completed task means
    /// that bytes are received, also when the reader has not run again yet.</summary>
    private volatile Task<int>? _curRead;
    /// <summary>Test seam: runs before each read of the stream (a slow reader).</summary>
    internal Action? BeforeFillHook;
    /// <summary>Test seam: runs after the held-cancel check of a fill and
    /// before the reader marks itself as in a read.</summary>
    internal Action? ReadGapHook;

    /// <summary>Fill the empty buffer. False at the end of the stream.</summary>
    private async ValueTask<bool> FillA(bool async)
    {
        _rpos = _rlen = 0;
        BeforeFillHook?.Invoke();
        long run = 0;
        bool sendNow = false; string why = "";
        lock (_runLock)
        {
            if (_heldRun != 0 && _heldRun == _runId && _running && !_inStep)
            {
                run = _heldRun;
                if (_heldBytes >= HeldMaxBytes) { sendNow = true; why = $"the reader read {HeldMaxBytes} bytes after the cancel request and found no end"; }
                else if (_heldReading is { } sw && sw.Elapsed >= HeldMaxReading) { sendNow = true; why = $"the reader read for {HeldMaxReading.TotalMilliseconds:0} ms after the cancel request and found no end"; }
            }
        }
        if (sendNow) SendHeld(run, why);
        Task<int>? t = _pendingRead;
        _pendingRead = null;
        int n;
        bool rearm = false;
        if (run != 0 && !sendNow)
        {
            // A held cancel: probe. Bytes that come within the probe time are
            // received bytes of this answer; no byte means that the reader
            // waits on the server, so the held cancel goes out now. The probe
            // is a normal read with a limited wait: a read that gets no byte
            // in time stays the read of this fill, so no byte is lost.
            // Bytes in the socket are received bytes: no wait is needed.
            if (t is null && SocketHasBytes()) run = 0;
        }
        if (run != 0 && !sendNow)
        {
            t ??= StartRead();
            if (async) await Task.WhenAny(t, Task.Delay(HeldProbe)).ConfigureAwait(false);
            else WaitQuiet(t, HeldProbe);
            if (!t.IsCompleted)
            {
                // The task of the read can end late on a busy thread pool.
                // Bytes in the socket are received bytes: do not send, and
                // look again while this read waits.
                if (SocketHasBytes()) rearm = true;
                else SendHeld(run, $"no byte came within {HeldProbe.TotalMilliseconds:0} ms");
            }
        }
        // An async read is always a task, so a cancel that comes during the
        // read can see that the read has ended before the reader runs again.
        if (t is null && async) t = StartRead();
        _curRead = t;
        Interlocked.Increment(ref _readSeq);
        ReadGapHook?.Invoke();
        _readerInRead = true;
        // Batch B2: a cancel that came after the held-cancel check above and
        // before the line before this one saw no read, so Hold() armed no
        // probe, and the cancel stayed held until the 30 s cap while the
        // reader waited on the server. Arm the probe for any hold of this
        // run now; the probe sends only when this read still waits with no
        // received byte, so a read that gets bytes is not cancelled early.
        lock (_runLock)
            if (rearm ? _heldRun == run : _heldRun != 0 && _heldRun == _runId && _running && !_inStep)
                ArmWaitProbe(_heldRun);
        try
        {
            if (t is not null) n = async ? await t.ConfigureAwait(false) : t.GetAwaiter().GetResult();
            else n = _s.Read(_rb, 0, _rb.Length);
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException or SocketException)
        {
            throw new SmartWireException("connection closed by server: " + e.Message, e);
        }
        finally { _readerInRead = false; _curRead = null; }
        if (n <= 0) return false;
        _rlen = n;
        lock (_runLock) if (_heldRun != 0) _heldBytes += n;
        return true;
    }

    private Task<int> StartRead()
    {
        var t = _s.ReadAsync(_rb, 0, _rb.Length);
        // A read that a closed session ends must not raise an unobserved fault.
        t.ContinueWith(static x => _ = x.Exception, TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously);
        return t;
    }

    private static bool WaitQuiet(Task t, TimeSpan wait)
    {
        try { return t.Wait(wait); }
        catch (AggregateException) { return true; } // the fault comes out at the read
    }

    /// <summary>9.10.1 late 'E': true when a byte of the session arrives
    /// within <paramref name="wait"/>. A read that gets no byte in time stays
    /// pending for the next fill.</summary>
    private async ValueTask<bool> PeekA(TimeSpan wait, bool async)
    {
        if (_rpos < _rlen) return true;
        if (!_buffered) return false;
        if (_pendingRead is null) { _rpos = _rlen = 0; _pendingRead = StartRead(); }
        var t = _pendingRead;
        return async ? await Task.WhenAny(t, Task.Delay(wait)).ConfigureAwait(false) == t : WaitQuiet(t, wait);
    }

    private async ValueTask<int> ReadI32A(bool async)
    {
        var b = await ReadNA(4, async).ConfigureAwait(false);
        return (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
    }
    private async ValueTask SendA(byte[] payload, bool async)
    {
        if (!async) { Send(payload); return; }
        int total = payload.Length + 4;
        await _s.WriteAsync(new byte[] { (byte)(total >> 24), (byte)(total >> 16), (byte)(total >> 8), (byte)total }).ConfigureAwait(false);
        await _s.WriteAsync(payload).ConfigureAwait(false);
        await _s.FlushAsync().ConfigureAwait(false);
    }
    private async ValueTask ExpectNA(string step, bool async)
    {
        if (!async) { ExpectN(step); return; }
        byte r = await ReadByteA(true).ConfigureAwait(false);
        if (r == 'N') return;
        // The error text after 'E' is read with the sync deadline read (#273, #355).
        if (r == 'E') throw new SmartWireException($"{step}: authentication failed: {ReadErrorBody()} (frame 'E')");
        throw new SmartWireException($"{step}: expected 'N' got 0x{r:x2}");
    }
    private async ValueTask WriteFlushA(byte[] data, bool async)
    {
        if (!async) { _s.Write(data); _s.Flush(); return; }
        await _s.WriteAsync(data).ConfigureAwait(false);
        await _s.FlushAsync().ConfigureAwait(false);
    }
    private void ExpectN(string step)
    {
        byte r = ReadByte();
        if (r == 'N') return;
        if (r == 'E') throw new SmartWireException($"{step}: authentication failed: {ReadErrorBody()} (frame 'E')");
        throw new SmartWireException($"{step}: expected 'N' got 0x{r:x2}");
    }

    /// <summary>
    /// A handshake/auth step that expects a specific frame and gets 'E'
    /// instead is being handed the server's own explanation of why — read
    /// and return the ErrorResponse body instead of reporting only the
    /// frame letter. Live case: GSS auth against a user pinned to AUTH
    /// LOCAL surfaced only "expected 'R' continuation, got 0x45", hiding
    /// the appliance's own message and costing four rounds of guessing
    /// before the real cause (visible in that discarded text) was found.
    /// Reused at every handshake/auth "unexpected frame" site.
    /// </summary>
    private string ReadErrorBody()
    {
        // Issue #355: the read sets _s.ReadTimeout for its own deadline. Put
        // the old value back, or a later read on this stream keeps the short one.
        bool timeout = _s.CanTimeout;
        int old = timeout ? _s.ReadTimeout : 0;
        try { return ReadErrorBodyCore(); }
        finally { if (timeout) { try { _s.ReadTimeout = old; } catch (Exception) { /* stream closed */ } } }
    }

    private string ReadErrorBodyCore()
    {
        // (#273) The text after a handshake 'E' comes in three forms (live
        // NPS 7.2 and 11.2, byte evidence in #238):
        //   bare:        text up to a NUL, with no length (a bad password, the
        //                refusal of a secure session);
        //   framed:      a 4-byte marker (0x00000000 or 0xFFFFFFFF), an int32
        //                length, the text (a wrong database name);
        //   length-only: an int32 length, the text.
        // The old reader took the length-only form for all: it gave an empty
        // reason for the framed form, and for bare text it took four text
        // bytes as a length and blocked. Text never starts with 0x00 or 0xFF
        // (0xFF is never valid UTF-8), and a length always does, so the first
        // byte decides. The reader never reads past the frame, and ONE
        // deadline of HandshakeErrorBound covers the whole read.
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var text = new List<byte>();
        string? bad = null;
        int rc = 1; // 1 whole, 0 closed, -1 deadline, -2 read error
        string errText = "";

        int ReadExact(byte[] buf, int n, out int got)
        {
            got = 0;
            while (got < n)
            {
                int left = (int)(HandshakeErrorBound.TotalMilliseconds - clock.ElapsedMilliseconds);
                if (left <= 0) return -1;
                try
                {
                    if (_s.CanTimeout) _s.ReadTimeout = left;
                    int r = _s.Read(buf, got, n - got);
                    if (r <= 0) return 0;
                    got += r;
                }
                catch (IOException e)
                {
                    errText = e.Message;
                    return clock.ElapsedMilliseconds >= HandshakeErrorBound.TotalMilliseconds - 50 || e.InnerException is SocketException { SocketErrorCode: SocketError.TimedOut } ? -1 : -2;
                }
            }
            return 1;
        }

        var b = new byte[4];
        rc = ReadExact(b, 1, out _);
        if (rc == 1 && b[0] != 0x00 && b[0] != 0xFF)
        {
            // bare: one byte at a time, so no byte after the NUL is read
            text.Add(b[0]);
            var one = new byte[1];
            while (text.Count < HandshakeErrorMaxText)
            {
                rc = ReadExact(one, 1, out _);
                if (rc != 1 || one[0] == 0) break;
                text.Add(one[0]);
            }
            if (rc == 0) rc = 1; // closed after the text: keep it
        }
        else if (rc == 1)
        {
            var rest = new byte[3];
            rc = ReadExact(rest, 3, out _);
            if (rc == 1)
            {
                rest.CopyTo(b, 1);
                int len = (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
                if (len == 0 || len == -1)
                {
                    // A marker, then the length; or a length-only text of
                    // length 0. The server ends the session after a handshake
                    // error, so a close here is the length-0 form: no text.
                    rc = ReadExact(b, 4, out int g4);
                    if (rc == 0 && g4 == 0) { len = 0; rc = 1; }
                    else if (rc == 1) len = (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
                }
                if (rc == 1 && (len < 0 || len > HandshakeErrorMaxLength))
                    bad = "the error message length is out of range";
                else if (rc == 1 && len > 0)
                {
                    int want = Math.Min(len, HandshakeErrorMaxText);
                    var body = new byte[want];
                    rc = ReadExact(body, want, out int got);
                    text.AddRange(body.AsSpan(0, got).ToArray());
                    if (rc == 0) rc = 1; // closed inside the text: keep it
                }
            }
        }
        string t = Encoding.UTF8.GetString(text.ToArray());
        int nul = t.IndexOf('\0'); if (nul >= 0) t = t[..nul];
        int nl = t.IndexOfAny(new[] { '\r', '\n' }); if (nl >= 0) t = t[..nl];
        t = t.Trim();
        string why = bad is not null ? $" ({bad})"
            : rc == -1 ? $" (the server sent no more within {HandshakeErrorBound.TotalMilliseconds:0} ms)"
            : rc == -2 ? $" (read error: {errText})"
            : "";
        // An empty text must still say that the server gave no reason.
        return (t.Length > 0 ? t : "the server gave no reason") + why;
    }

    /// <summary>#273: the one deadline of a handshake error read. Settable for tests.</summary>
    internal static TimeSpan HandshakeErrorBound = TimeSpan.FromSeconds(5);
    private const int HandshakeErrorMaxText = 1024;
    private const int HandshakeErrorMaxLength = 1 << 20;

    // ---- connect ------------------------------------------------------------

    /// <summary>
    /// Open the connection: version negotiation → database → secure session
    /// (TLS via SslStream when negotiated) → HSV2 handshake (announcing the
    /// master-key client type) → authentication → session bootstrap.
    /// <summary>
    /// TLS certificate verification (GH #3): "none" (default), "ca" or "full".
    /// </summary>
    /// <remarks>
    /// A three-way rather than a boolean, for a reason measured on real
    /// appliances: hostname verification cannot pass against a stock appliance
    /// certificate, so a boolean "verify" would offer a secure mode nobody can
    /// use, which pushes people straight back to no verification at all.
    ///
    /// Default is "none" for compatibility, not preference: appliances ship
    /// certificates that no trust store contains, so verifying by default would
    /// break every existing securityLevel 2/3 connection on upgrade. Unverified
    /// TLS gives confidentiality against a passive observer but NO protection
    /// against an active man-in-the-middle, so it warns once per process.
    /// </remarks>
    public string SslVerify { get; set; } = "none";

    /// <summary>PEM file holding the appliance certificate or its CA. Setting
    /// it implies <see cref="SslVerify"/> = "ca" (never "full").</summary>
    public string? SslRootCert { get; set; }

    private static readonly object _tlsWarnLock = new();
    private static bool _tlsWarned;

    private static string NormaliseSslVerify(string? sslVerify, string? sslRootCert)
    {
        // Naming a certificate to trust and then not verifying against it is
        // never what anyone means, so sslRootCert on its own implies "ca".
        if (string.IsNullOrEmpty(sslVerify))
            return sslRootCert is null ? "none" : "ca";
        string v = sslVerify.Trim().ToLowerInvariant();
        if (v is "none" or "ca" or "full") return v;
        throw new SmartWireException(
            $"SslVerify must be none, ca or full (got \"{sslVerify}\"). Use ca with "
          + "SslRootCert for a self-signed appliance certificate; full also checks "
          + "the hostname and cannot pass against a stock appliance certificate.");
    }

    /// <summary>
    /// Upgrade the plain socket to TLS, verifying the certificate when asked.
    /// </summary>
    private async ValueTask<Stream> UpgradeToTlsA(string host, int securityLevel, bool async, CancellationToken ct)
    {
        var options = TlsOptions(host);

        // #180: the certificate callback runs only when the handshake got as
        // far as the certificate, so it tells a certificate failure from a
        // handshake failure (no shared protocol or cipher suite).
        bool certSeen = false, certRejected = false;
        string? rejectDetail = null;
        SslStream ssl;
        if (SslVerify == "none")
        {
            WarnUnverifiedTlsOnce();
            ssl = new SslStream(_s!, leaveInnerStreamOpen: false, (_, _, _, _) => { certSeen = true; return true; });
        }
        else
        {
            // Chain validation is done explicitly rather than by returning true
            // from the callback: a callback that returns true IS NOT
            // verification, and that mistake is invisible because everything
            // still connects.
            ssl = new SslStream(_s!, leaveInnerStreamOpen: false, (_, cert, chain, errors) =>
            {
                certSeen = true;
                bool ok = ValidateCertificate(host, cert, errors, out rejectDetail);
                certRejected = !ok;
                return ok;
            });
        }

        try
        {
            // #1016: the async handshake with the same options and checks.
            if (async) await ssl.AuthenticateAsClientAsync(options, ct).ConfigureAwait(false);
            else ssl.AuthenticateAsClient(options);
        }
        catch (System.Security.Authentication.AuthenticationException e) when (!certRejected)
        {
            string cause = InnerMessages(e);
            throw new SmartWireException(certSeen
                ? $"TLS handshake with {host} failed after the server certificate was accepted: {cause}"
                : $"TLS handshake with {host} failed before the server certificate: no shared TLS protocol "
                + $"version or cipher suite, or the server ended the handshake: {cause}. NPS 7.2 needs TLS 1.2 "
                + "with TLS_RSA_WITH_AES_256_CBC_SHA256; NPS 11.2 uses ECDHE suites.", e);
        }
        catch (IOException e) when (!certRejected)
        {
            throw new SmartWireException(
                $"the server closed the connection during the TLS handshake with {host}: {InnerMessages(e)}", e);
        }
        catch (System.Security.Authentication.AuthenticationException e)
        {
            // #1043: state the real cause. Before, every rejection said that a
            // stock appliance certificate has no subjectAltName and is long
            // expired, also for a current certificate with a subjectAltName
            // that only names another host.
            throw new SmartWireException(
                $"TLS certificate verification failed for {host} (SslVerify={SslVerify}): "
              + (rejectDetail ?? e.Message), e);
        }
        CheckForwardSecrecy(ssl, host);
        return ssl;
    }

    /// <summary>The client TLS options of every TLS session.</summary>
    internal static SslClientAuthenticationOptions TlsOptions(string host)
    {
        var options = new SslClientAuthenticationOptions
        {
            TargetHost = host,
            // #982 (owner decision #179: TLS 1.2 is the floor in every
            // driver): offer TLS 1.2 and 1.3 only. Before, the value None let
            // the OS policy choose, and an old Windows or macOS policy still
            // offers TLS 1.0 and 1.1. A rack that speaks only TLS 1.0 or 1.1
            // now fails on every OS; it needs enable_tls_v12 in its
            // postgresql.conf (TLS-CERTIFICATES.md, section 5).
            EnabledSslProtocols = System.Security.Authentication.SslProtocols.Tls12
                                | System.Security.Authentication.SslProtocols.Tls13,
        };
        // #180: on Linux the offered suites come from the host OpenSSL
        // configuration. With no system cipher list, .NET offers only ECDHE
        // and DHE suites, and NPS 7.2 (static RSA only) ends the handshake.
        // Offer the forward-secret suites first and the static RSA suites
        // that NPS 7.2 needs last. Windows and macOS keep the OS defaults.
        if (OperatingSystem.IsLinux()) options.CipherSuitesPolicy = LinuxSuites;
        return options;
    }

    /// <summary>#180: the suites offered on Linux, forward-secret first.</summary>
    private static readonly CipherSuitesPolicy? LinuxSuites = OperatingSystem.IsLinux() ? new(new[]
    {
        TlsCipherSuite.TLS_AES_256_GCM_SHA384,
        TlsCipherSuite.TLS_CHACHA20_POLY1305_SHA256,
        TlsCipherSuite.TLS_AES_128_GCM_SHA256,
        TlsCipherSuite.TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
        TlsCipherSuite.TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
        TlsCipherSuite.TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,
        TlsCipherSuite.TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
        TlsCipherSuite.TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
        TlsCipherSuite.TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
        TlsCipherSuite.TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA384,
        TlsCipherSuite.TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA384,
        TlsCipherSuite.TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA256,
        TlsCipherSuite.TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256,
        TlsCipherSuite.TLS_DHE_RSA_WITH_AES_256_GCM_SHA384,
        TlsCipherSuite.TLS_DHE_RSA_WITH_AES_128_GCM_SHA256,
        // Static RSA key exchange: no forward secrecy (see #134), but
        // NPS 7.2 accepts nothing else.
        TlsCipherSuite.TLS_RSA_WITH_AES_256_GCM_SHA384,
        TlsCipherSuite.TLS_RSA_WITH_AES_128_GCM_SHA256,
        TlsCipherSuite.TLS_RSA_WITH_AES_256_CBC_SHA256,
        TlsCipherSuite.TLS_RSA_WITH_AES_128_CBC_SHA256,
    }) : null;

    private static string InnerMessages(Exception e)
    {
        var parts = new List<string>();
        for (Exception? x = e; x is not null; x = x.InnerException)
            if (!string.IsNullOrWhiteSpace(x.Message) && !parts.Contains(x.Message)) parts.Add(x.Message.TrimEnd('.'));
        return string.Join(": ", parts);
    }

    /// <summary>#134: refuse a non-forward-secret session before any
    /// authentication byte. Set before <see cref="Connect"/>.</summary>
    public bool RequireForwardSecrecy { get; set; }

    /// <summary>#134 amendment: the error when RequireForwardSecrecy meets a
    /// cleartext session (the same text in every SmartWire driver).</summary>
    /// <summary>#528: in a 'D' row the server writes a binary value as
    /// X'hex' (measured on NPS 7.2 and 11.2); a dbos tuple has the raw bytes.
    /// Both paths give one char per byte (U+0000..U+00FF), so the reader
    /// returns the same byte[]. A text in another form is refused.</summary>
    internal static string BinaryText(string t)
    {
        if (t.Length < 3 || t[0] is not ('X' or 'x') || t[1] != '\'' || t[^1] != '\'' || (t.Length - 3) % 2 != 0)
            throw new SmartWireException($"binary value in an unknown text form: '{(t.Length > 40 ? t[..40] + "..." : t)}'");
        var b = Convert.FromHexString(t.AsSpan(2, t.Length - 3));
        var sb = new StringBuilder(b.Length);
        foreach (var x in b) sb.Append((char)x);
        return sb.ToString();
    }

    internal const string NoTlsForForwardSecrecy =
        "require_forward_secrecy needs a TLS session, but the server declined TLS (or the security level allows cleartext); "
      + "the connection was closed before authentication.";

    internal static string TlsProtocolName(System.Security.Authentication.SslProtocols p) => p switch
    {
#pragma warning disable SYSLIB0039 // names only, nothing is enabled here
        System.Security.Authentication.SslProtocols.Tls => "TLSv1.0",
        System.Security.Authentication.SslProtocols.Tls11 => "TLSv1.1",
#pragma warning restore SYSLIB0039
        System.Security.Authentication.SslProtocols.Tls12 => "TLSv1.2",
        System.Security.Authentication.SslProtocols.Tls13 => "TLSv1.3",
        _ => p.ToString(),
    };

    /// <summary>#134: TLS 1.3 is always forward secret; below it only the
    /// ephemeral key exchanges (ECDHE, DHE) are.</summary>
    internal static bool IsForwardSecret(System.Security.Authentication.SslProtocols p, TlsCipherSuite cs)
    {
        if (p == System.Security.Authentication.SslProtocols.Tls13) return true;
        string n = cs.ToString();
        return n.StartsWith("TLS_ECDHE_", StringComparison.Ordinal) || n.StartsWith("TLS_DHE_", StringComparison.Ordinal);
    }

    /// <summary>#982: the TLS version of the session ("TLSv1.2"), or null
    /// for a cleartext session. Set after the handshake.</summary>
    internal string? TlsProtocol { get; private set; }

    private void CheckForwardSecrecy(SslStream ssl, string host)
    {
        var p = ssl.SslProtocol;
        TlsProtocol = TlsProtocolName(p);
        var cs = ssl.NegotiatedCipherSuite;
        if (IsForwardSecret(p, cs)) return;
        string what = $"{TlsProtocolName(p)} {cs}";
        if (RequireForwardSecrecy)
        {
            // Nothing after the TLS handshake has been sent: no user name,
            // no password, no Kerberos token.
            try { ssl.Dispose(); } catch (Exception) { /* closing */ }
            Dispose();
            throw new SmartWireException(
                $"TLS session without forward secrecy ({what}) with {host} refused: RequireForwardSecrecy=true. "
              + "The server chose static RSA key exchange; nothing was sent after the TLS handshake.");
        }
        // One WARNING per connection.
        string w = $"smartwire: WARNING - TLS session without forward secrecy ({what}): a recorded session can be "
                 + "decrypted later with the server's RSA key; set RequireForwardSecrecy=true to refuse such sessions";
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
    }

    /// <summary>Chain + optional hostname validation against either a pinned
    /// PEM or the OS trust store.</summary>
    private bool ValidateCertificate(string host, X509Certificate? cert,
                                     System.Net.Security.SslPolicyErrors errors, out string? detail)
    {
        detail = null;
        if (cert is null) { detail = "the server sent no certificate"; return false; }

        // Hostname is a separate concern from the chain: "ca" deliberately does
        // NOT check it, because a stock appliance certificate cannot satisfy it.
        if (SslVerify != "full")
            errors &= ~System.Net.Security.SslPolicyErrors.RemoteCertificateNameMismatch;
        using var leaf = new X509Certificate2(cert);
        if ((errors & ~System.Net.Security.SslPolicyErrors.RemoteCertificateChainErrors) != 0)
        {
            detail = CertRejectDetail(host, SslVerify, leaf, errors);
            return false;
        }

        using var chain = new X509Chain();
        chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
        X509Certificate2? pinned = null;
        if (SslRootCert is not null)
        {
            // CustomRootTrust makes the pinned certificate a trust ANCHOR in its
            // own right. Without that, pinning only works when the pinned
            // certificate is self-signed — and appliance certificates are not
            // necessarily: one measured here is a leaf CN=PSPL issued by
            // CN=NTZA, sent with no intermediate, so default chain building
            // hunts for an issuer it will never find. This is the .NET
            // equivalent of OpenSSL's X509_V_FLAG_PARTIAL_CHAIN, which the C
            // port needed for exactly the same reason.
            pinned = LoadPem(SslRootCert);
            chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
            chain.ChainPolicy.CustomTrustStore.Add(pinned);
        }
        try
        {
            chain.Build(leaf);
            if (ChainAcceptable(chain, pinned)) return true;
            string status = string.Join(", ", chain.ChainStatus
                .Where(st => st.Status != X509ChainStatusFlags.NoError)
                .Select(st => st.Status.ToString()).Distinct());
            detail = CertRejectDetail(host, SslVerify, leaf, System.Net.Security.SslPolicyErrors.RemoteCertificateChainErrors)
                   + (status.Length > 0 ? $" Chain status: {status}." : "");
            return false;
        }
        finally
        {
            pinned?.Dispose();
        }
    }

    /// <summary>#1043: the cause of a certificate rejection, from the facts
    /// of the certificate. A host-name mismatch names the names in the
    /// certificate and the name that the driver checked. The stock-appliance
    /// hint comes only when the certificate has no subjectAltName or is
    /// expired, because only then is it true.</summary>
    internal static string CertRejectDetail(string host, string sslVerify, X509Certificate2 leaf,
                                            System.Net.Security.SslPolicyErrors errors)
    {
        var names = new List<string>();
        bool hasSan = false;
        foreach (var ext in leaf.Extensions)
        {
            if (ext is not X509SubjectAlternativeNameExtension san) continue;
            hasSan = true;
            names.AddRange(san.EnumerateDnsNames().Select(n => "DNS:" + n));
            names.AddRange(san.EnumerateIPAddresses().Select(a => "IP:" + a));
        }
        string cn = leaf.GetNameInfo(X509NameType.SimpleName, false);
        var now = DateTime.Now;
        bool expired = leaf.NotAfter < now, notYet = leaf.NotBefore > now;
        var sb = new StringBuilder();
        if ((errors & System.Net.Security.SslPolicyErrors.RemoteCertificateNotAvailable) != 0)
            sb.Append("the server sent no certificate.");
        else if ((errors & System.Net.Security.SslPolicyErrors.RemoteCertificateNameMismatch) != 0)
        {
            sb.Append($"the host name \"{host}\" that the driver checked does not match the certificate. ");
            sb.Append(hasSan
                ? $"The certificate names {(names.Count > 0 ? string.Join(", ", names) : "no DNS name or IP address")} in its subjectAltName"
                : "The certificate has no subjectAltName");
            sb.Append($" (subject CN={cn}). ");
            sb.Append("Connect with a name that the certificate holds, or use SslVerify=ca with SslRootCert, which checks the chain only.");
        }
        else
            sb.Append($"the certificate chain of CN={cn} is not trusted. Pass SslRootCert=<pem> with the appliance "
                    + "certificate or its issuer (copy it from <data-dir>/security/server-cert.pem).");
        if (expired) sb.Append($" The certificate expired on {leaf.NotAfter:yyyy-MM-dd}.");
        if (notYet) sb.Append($" The certificate is not valid before {leaf.NotBefore:yyyy-MM-dd}.");
        if (sslVerify == "full" && !hasSan)
            sb.Append(" A stock appliance certificate has no subjectAltName, so SslVerify=full cannot pass against it until it is rotated.");
        return sb.ToString();
    }

    /// <summary>The pin decision, separated so the offline test suite can drive
    /// it with generated certificates.
    ///
    /// SECURITY: the previous logic skipped UntrustedRoot whenever a pin was
    /// configured AT ALL. An attacker's self-signed certificate produces
    /// exactly one status — UntrustedRoot — so ANY self-signed certificate
    /// passed "ca" (and, with the hostname in its SAN, "full"): a total pin
    /// bypass, proven with an executable PoC during the 2026-09 security
    /// review. A root-shaped status is forgivable ONLY when the chain actually
    /// terminates at the pinned certificate, byte for byte.</summary>
    internal static bool ChainAcceptable(X509Chain chain, X509Certificate2? pinned)
    {
        bool endsAtPin = false;
        if (pinned is not null && chain.ChainElements.Count > 0)
        {
            var terminal = chain.ChainElements[chain.ChainElements.Count - 1].Certificate;
            endsAtPin = terminal.RawData.AsSpan().SequenceEqual(pinned.RawData);
        }
        foreach (var st in chain.ChainStatus)
        {
            if (st.Status == X509ChainStatusFlags.NoError) continue;
            // A pinned certificate legitimately terminates the chain at itself
            // (a leaf pin has no issuer to walk to; a non-self-signed pinned
            // leaf reports UntrustedRoot or PartialChain) — but only when the
            // terminating certificate IS the pin.
            if (endsAtPin && (st.Status == X509ChainStatusFlags.UntrustedRoot
                              || st.Status == X509ChainStatusFlags.PartialChain)) continue;
            return false;
        }
        return true;
    }

    private static X509Certificate2 LoadPem(string path)
    {
        try
        {
            return X509Certificate2.CreateFromPem(File.ReadAllText(path));
        }
        catch (Exception e)
        {
            throw new SmartWireException(
                $"SslRootCert=\"{path}\" could not be read as a PEM certificate: {e.Message}", e);
        }
    }

    /// <summary>Once per PROCESS, not per connection: a pool opening hundreds of
    /// connections must not bury the log, but the operator must still be told
    /// the channel is unauthenticated.</summary>
    private static void WarnUnverifiedTlsOnce()
    {
        lock (_tlsWarnLock)
        {
            if (_tlsWarned) return;
            _tlsWarned = true;
        }
        Console.Error.WriteLine(
            "smartwire: WARNING - TLS is encrypting this connection but NOT verifying "
          + "the server certificate, so it is not protected against an active "
          + "man-in-the-middle. Fix: SslVerify=ca;SslRootCert=<pem>, pinning the "
          + "appliance certificate from <data-dir>/security/server-cert.pem.");
    }

    /// <summary>
    /// securityLevel: 0 prefer unsecured, 1 only unsecured, 2 prefer TLS,
    /// 3 only TLS.
    /// </summary>
    public void Connect(string host, int port, string database, string user,
                        string? password, int securityLevel = 0,
                        string? krb5Username = null, string? krb5Password = null, string? krb5Domain = null,
                        string? sslVerify = null, string? sslRootCert = null)
        => ConnectA(host, port, database, user, password, securityLevel, krb5Username, krb5Password, krb5Domain,
                    sslVerify, sslRootCert, false, default).GetAwaiter().GetResult();

    /// <summary>#1016: Connect with real async socket I/O. The token stops
    /// the TCP dial and the TLS handshake (no statement runs then, so a
    /// close is safe); the session bootstrap statements run to their end.</summary>
    internal ValueTask ConnectAsync(string host, int port, string database, string user,
                        string? password, int securityLevel, string? krb5Username, string? krb5Password, string? krb5Domain,
                        string? sslVerify, string? sslRootCert, CancellationToken ct)
        => ConnectA(host, port, database, user, password, securityLevel, krb5Username, krb5Password, krb5Domain,
                    sslVerify, sslRootCert, true, ct);

    internal async ValueTask ConnectA(string host, int port, string database, string user,
                        string? password, int securityLevel, string? krb5Username, string? krb5Password, string? krb5Domain,
                        string? sslVerify, string? sslRootCert, bool async, CancellationToken ct)
    {
        // PR #194 review: every refusal and failure in the handshake closes
        // the socket at once, not at garbage collection.
        try
        {
            await ConnectCoreA(host, port, database, user, password, securityLevel,
                        krb5Username, krb5Password, krb5Domain, sslVerify, sslRootCert, async, ct).ConfigureAwait(false);
        }
        catch (Exception e) when (async && ct.IsCancellationRequested && e is not OperationCanceledException)
        {
            // #1016: the token closed the socket during the login; the read
            // failed because of that, so the caller gets a cancellation.
            Dispose();
            throw new OperationCanceledException("OpenAsync: the token cancelled the login before any statement; the socket is closed", e, ct);
        }
        catch (Exception)
        {
            Dispose();
            throw;
        }
    }

    /// <summary>#257: TCP keepalive on by default, so a dead peer (NPS sends
    /// no signal when a link dies; a firewall can drop an idle flow) is found
    /// in about idle + interval * count = 60 + 15 * 4 = 120 s, instead of the
    /// OS default (7200 s idle on Linux). No monitor thread and no heartbeat
    /// query: keepalive costs the server nothing. Connection string keys:
    /// TcpKeepalive, TcpKeepaliveIdle, TcpKeepaliveInterval, TcpKeepaliveCount.
    /// A dead peer found this way is a lost connection: a statement in flight
    /// reports a closed connection, a COMMIT in flight reports "outcome
    /// unknown" (#242).</summary>
    public bool TcpKeepAlive { get; set; } = true;
    public int TcpKeepAliveIdle { get; set; } = 60;
    public int TcpKeepAliveInterval { get; set; } = 15;
    public int TcpKeepAliveCount { get; set; } = 4;

    /// <summary>Set the keepalive options on the socket. A platform that
    /// cannot set one of the values keeps its OS default for that value; a
    /// WARNING names it. Never throws: keepalive must not stop a connect.</summary>
    internal void ApplyTcpKeepAlive(Socket sock)
    {
        try
        {
            sock.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, TcpKeepAlive);
        }
        catch (Exception e)
        {
            KeepAliveWarn($"SO_KEEPALIVE could not be set: {e.Message}");
            return;
        }
        if (!TcpKeepAlive) return;
        var failed = new List<string>();
        void Set(SocketOptionName opt, int v, string name)
        {
            try { sock.SetSocketOption(SocketOptionLevel.Tcp, opt, v); }
            catch (Exception e) when (e is SocketException or PlatformNotSupportedException or NotSupportedException)
            { failed.Add($"{name} ({e.Message})"); }
        }
        Set(SocketOptionName.TcpKeepAliveTime, TcpKeepAliveIdle, "TcpKeepaliveIdle");
        Set(SocketOptionName.TcpKeepAliveInterval, TcpKeepAliveInterval, "TcpKeepaliveInterval");
        Set(SocketOptionName.TcpKeepAliveRetryCount, TcpKeepAliveCount, "TcpKeepaliveCount");
        if (failed.Count > 0)
            KeepAliveWarn("this platform cannot set " + string.Join(", ", failed)
                + "; the OS default stays for each of them (a dead peer is found later than the tuned time)");
    }

    private static void KeepAliveWarn(string what)
    {
        string w = "smartwire: WARNING - TCP keepalive: " + what;
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
    }

    private async ValueTask ConnectCoreA(string host, int port, string database, string user,
                             string? password, int securityLevel,
                             string? krb5Username, string? krb5Password, string? krb5Domain,
                             string? sslVerify, string? sslRootCert, bool async, CancellationToken ct)
    {
        SslVerify = NormaliseSslVerify(sslVerify, sslRootCert);
        SslRootCert = sslRootCert;
        _krbCompleted = false;
        _krb5Opts = new KerberosAuth.Options { Username = krb5Username, Password = krb5Password, Domain = krb5Domain };
        Host = host; Database = database; User = user; Port = port;
        HasBackendKey = false;
        _cancelTlsWarned = false;
        // #134 amendment: RequireForwardSecrecy demands TLS. SecurityLevel 1
        // (only unsecured) never tries TLS, so fail before any network I/O.
        if (RequireForwardSecrecy && securityLevel == 1)
            throw new SmartWireException(NoTlsForForwardSecrecy
                + " SecurityLevel=1 (only unsecured) never tries TLS; use SecurityLevel=2 or 3.");
        // #752: a certificate check (SslVerify ca/full or SslRootCert) needs
        // a TLS session. SecurityLevel 1 never asks for TLS, so the two options
        // contradict each other: refuse before any network I/O. Before, the
        // server answered 'N' and the error blamed an on-path attacker.
        bool certCheck = SslVerify != "none" || !string.IsNullOrEmpty(SslRootCert);
        if (certCheck && securityLevel == 1)
            throw new SmartWireException("SslVerify or SslRootCert needs TLS, but SecurityLevel=1 "
                + "allows only cleartext; use SecurityLevel=2 or 3, or remove the certificate "
                + "setting. No connection was opened.");
        _tcp = new TcpClient();
        // #1016: the token of OpenAsync closes the socket until the login
        // ends. No statement runs then, so a close cannot hit a running
        // query (#188). The session statements below run to their end.
        var loginReg = async && ct.CanBeCanceled
            ? ct.UnsafeRegister(static o => { try { ((TcpClient)o!).Dispose(); } catch (Exception) { /* closing */ } }, _tcp)
            : default;
        if (async) await _tcp.ConnectAsync(host, port, ct).ConfigureAwait(false);
        else _tcp.Connect(host, port);
        // F2 addendum 4: the cancel dials this address, not a new DNS lookup.
        _peer = _tcp.Client.RemoteEndPoint as System.Net.IPEndPoint;
        _tcp.NoDelay = true;
        ApplyTcpKeepAlive(_tcp.Client);
        _s = _tcp.GetStream();

        // 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
        ushort version = 6;
        await SendA(Cat(I16(HSV2_CLIENT_BEGIN), I16(version)), async).ConfigureAwait(false);
        ushort hsVersion;
        while (true)
        {
            byte r = (await ReadByteA(async).ConfigureAwait(false));
            if (r == 'N') { hsVersion = version; break; }
            if (r == 'M')
            {
                int offered = (await ReadByteA(async).ConfigureAwait(false)) - '0';
                // #52: the server may only walk DOWN; anything else is
                // malformed and would loop forever.
                if (offered < 1 || offered >= version)
                    throw new SmartWireException($"version negotiation: server offered invalid version {offered}");
                version = (ushort)offered;
                await SendA(Cat(I16(HSV2_CLIENT_BEGIN), I16(version)), async).ConfigureAwait(false);
            }
            else if (r == 'E') throw new SmartWireException($"version negotiation: authentication failed: {ReadErrorBody()} (frame 'E')");
            else throw new SmartWireException($"version negotiation: byte 0x{r:x2}");
        }

        // 2. database
        await SendA(Cat(I16(HSV2_DB), Str(database)), async).ConfigureAwait(false);
        await ExpectNA("send_database", async).ConfigureAwait(false);

        // 3. secure session. 'S' = server will do TLS: send SSL_CONNECT and
        // upgrade the stream in place; 'N' = proceed in the clear.
        // #134 amendment 2: with RequireForwardSecrecy, "prefer unsecured"
        // (0, the default) asks for TLS like "prefer secured" (2); NPS
        // answers 'N' to level 0 even when it offers TLS.
        // #752: a certificate check asks for TLS the same way; at level 0 the
        // server answers 'N' even when it offers TLS.
        if ((RequireForwardSecrecy || certCheck) && securityLevel == 0) securityLevel = 2;
        await SendA(Cat(I16(HSV2_SSL_NEGOTIATE), I32(securityLevel)), async).ConfigureAwait(false);
        byte sec = (await ReadByteA(async).ConfigureAwait(false));
        // #134 amendment: cleartext is worse than a TLS session without
        // forward secrecy. Close before the USER frame (no login byte). This
        // check comes first, so the key always gives its own text.
        if (sec == 'N' && RequireForwardSecrecy)
            throw new SmartWireException(NoTlsForForwardSecrecy
                + $" RequireForwardSecrecy=true, requested SecurityLevel={securityLevel}.");
        // The answer byte is CLEARTEXT: an on-path attacker can flip 'S' to
        // 'N' and strip the TLS the caller demanded. Level 3 means "only
        // secured session". A certificate check (SslVerify ca/full or
        // SslRootCert) is a demand for TLS too: it runs only after an 'S',
        // so accepting 'N' would void it silently (#39). Fail closed.
        if (sec == 'N' && (securityLevel >= 3 || SslVerify != "none"
                           || !string.IsNullOrEmpty(SslRootCert)))
            throw new SmartWireException(
                "server (or an on-path attacker) refused TLS ('N') but "
              + "TLS is required (securityLevel=3, SslVerify=ca/full or "
              + "SslRootCert is set); refusing to continue in cleartext");
        if (sec == 'S')
        {
            await SendA(Cat(I16(HSV2_SSL_CONNECT), I32(0)), async).ConfigureAwait(false);
            _s = await UpgradeToTlsA(host, securityLevel, async, ct).ConfigureAwait(false);
        }
        else if (sec == 'E')
            throw new SmartWireException($"secure_session: authentication failed: {ReadErrorBody()} (frame 'E', securityLevel {securityLevel})");
        else if (sec != 'N')
            throw new SmartWireException($"secure_session: byte 0x{sec:x2} (securityLevel {securityLevel})");

        // 4. HSV2 handshake
        await SendA(Cat(I16(HSV2_USER), Str(user)), async).ConfigureAwait(false);
        await ExpectNA("USER", async).ConfigureAwait(false);
        await SendA(Cat(I16(HSV2_PROTOCOL), I16(3), I16(5)), async).ConfigureAwait(false);
        await ExpectNA("PROTOCOL", async).ConfigureAwait(false);
        await SendA(Cat(I16(HSV2_REMOTE_PID), I32(Environment.ProcessId)), async).ConfigureAwait(false);
        await ExpectNA("REMOTE_PID", async).ConfigureAwait(false);
        await SendA(Cat(I16(HSV2_CLIENT_TYPE), I16(AnnouncedClientType)), async).ConfigureAwait(false);
        await ExpectNA("CLIENT_TYPE", async).ConfigureAwait(false);
        if (hsVersion == CP_VERSION_5)
        {
            await SendA(Cat(I16(HSV2_64BIT_VARLENA), I16(1)), async).ConfigureAwait(false);
            await ExpectNA("64BIT_VARLENA", async).ConfigureAwait(false);
        }
        await SendA(Cat(I16(HSV2_CLIENT_DONE), Str("")), async).ConfigureAwait(false); // no ack follows

        // 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
        // base64 with trailing '=' stripped.
        byte t = (await ReadByteA(async).ConfigureAwait(false));
        if (t == 'N') t = (await ReadByteA(async).ConfigureAwait(false));
        if (t == 'E') throw new SmartWireException($"auth: authentication failed: {ReadErrorBody()} (frame 'E')");
        if (t != 'R') throw new SmartWireException($"auth: expected 'R' got 0x{t:x2}");
        int code = (await ReadI32A(async).ConfigureAwait(false));
        // With Kerberos requested, a password code is a downgrade: refuse it
        // before the password or its salted hash is written (#54).
        if ((code == AUTH_REQ_PASSWORD || code == AUTH_REQ_MD5 || code == AUTH_REQ_SHA256)
            && (_krb5Opts.HasExplicitCredential || RequireKerberos))
            throw new SmartWireException(
                $"server requested password authentication (code {code}) although Kerberos was "
              + "requested; refusing to send the password");
        // #119: the server asked for a password and the connection has none.
        if ((code == AUTH_REQ_PASSWORD || code == AUTH_REQ_MD5 || code == AUTH_REQ_SHA256) && password is null)
            throw new SmartWireException(
                $"the server requires a password for user {user} (auth code {code}), and the connection has none; set Password in the connection string");
        switch (code)
        {
            case AUTH_REQ_OK:
                // AUTH_OK is a cleartext server claim. With Kerberos requested
                // it counts only after a GSS exchange that ended with AUTH_OK
                // (#42); see _krbCompleted for the case with no AP-REP (#96).
                if ((_krb5Opts.HasExplicitCredential || RequireKerberos) && !_krbCompleted)
                    throw new SmartWireException(
                        "server sent AUTH_OK without a Kerberos exchange although Kerberos was "
                      + "requested; the server is not authenticated, refusing to continue");
                break;
            case AUTH_REQ_PASSWORD:
                await SendA(Str(password!), async).ConfigureAwait(false);
                break;
            case AUTH_REQ_MD5:
            case AUTH_REQ_SHA256:
            {
                var salt = (await ReadNA(2, async).ConfigureAwait(false));
                var input = salt.Concat(Encoding.UTF8.GetBytes(password!)).ToArray();
                byte[] digest = code == AUTH_REQ_MD5 ? MD5.HashData(input) : SHA256.HashData(input);
                await SendA(Str(Convert.ToBase64String(digest).TrimEnd('=')), async).ConfigureAwait(false);
                break;
            }
            case AUTH_REQ_KRB5:
            case AUTH_REQ_GSS:
                LastKerberosAuthCode = code;
                try
                {
                    if (code == AUTH_REQ_KRB5) DoKrb5Auth(); else DoGssApiAuth();
                }
                catch (Exception e) when (password is not null && !RequireKerberos && !_krb5Opts.HasExplicitCredential)
                {
                    // #786: NPS sends this code also for a user name that does
                    // not exist. The caller gave a password and did not ask for
                    // Kerberos, so a Kerberos error alone points the wrong way
                    // after a mistyped name. Name both causes; keep the detail.
                    throw new SmartWireException(
                        $"the server asks for Kerberos login for user '{user}' (authentication code {code}). "
                      + "NPS sends this code also when the user name does not exist: check the user name, "
                      + $"or connect with Kerberos (Kerberos=true). Kerberos detail: {e.Message}", e);
                }
                break;
            default: throw new SmartWireException($"unsupported auth code {code}");
        }
        // consume the auth response stream up to ReadyForQuery
        while (true)
        {
            byte r = (await ReadByteA(async).ConfigureAwait(false));
            if (r != 'R' && r != 'N' && r != 'E') await ReadNA(8, async).ConfigureAwait(false);
            if (r == 'R') await ReadNA(4, async).ConfigureAwait(false);
            else if (r == 'K')
            {
                // #102: keep pid and secret key for the CancelRequest.
                var k = (await ReadNA(8, async).ConfigureAwait(false));
                BackendPid = (k[0] << 24) | (k[1] << 16) | (k[2] << 8) | k[3];
                BackendKey = (k[4] << 24) | (k[5] << 16) | (k[6] << 8) | k[7];
                HasBackendKey = true;
            }
            else if (r == 'Z') { _buffered = true; break; } // 9.10.1: the query channel reads through _rb
            else if (r == 'E')
            {
                // #273: a wrong database name comes here in the framed form, a
                // bad password in the bare form. Read both, never past the
                // frame, within one deadline.
                // #817: a bad password gives 28P01 (error-rules.json).
                string body = ReadErrorBody();
                throw new SmartWireException("authentication failed: " + body, ErrorRules.SqlStateFor(body));
            }
        }

        // #1016: the login has ended; from here the token closes nothing.
        loginReg.Dispose();
        ct.ThrowIfCancellationRequested();
        // 6. session bootstrap. #1024 (owner decision): the client version
        // comes first. NPS 11.2 sends JSON, JSONB and JSONPATH only to a
        // client that says it is Release 11.2 or later; with no version it
        // fails "Client does not support JSON datatype". NPS 7.2 accepts
        // the statement. The same text as the Go and JDBC drivers.
        await QueryA(ClientVersionSql, null, async).ConfigureAwait(false);
        // UTF-8 for frontend-computed text (dbos tuples keep the stored
        // encoding — see the decode paths) + ISO dates.
        await QueryA("set nz_encoding to 'utf8'", null, async).ConfigureAwait(false);
        await QueryA("set DateStyle to 'ISO'", null, async).ConfigureAwait(false);
    }

    /// <summary>
    /// AUTH_REQ_GSS (auth code 7) — standard GSS-API Kerberos, NOT the legacy
    /// sendauth path PROTOCOL.md §4 documents (AUTH_REQ_KRB5=2). Confirmed
    /// live against the Kerberos-enabled test appliance (nzhost.smart.lab):
    /// this is the code the server's hba rule actually sends for this
    /// principal/appliance combination — same empirical finding the JDBC
    /// driver made against &lt;appliance-ip&gt; (see dotnet-kerberos-report.md /
    /// jdbc-kerberos-report.md). Wire framing (probed live):
    ///   C->S  send(initToken)                    -- normal HSV2 send() framing (len incl. self)
    ///   S->C  'R' + int32(8)                      -- AUTH_REQ_GSS_CONTINUE
    ///   S->C  int32 len + &lt;wrapped AP-REP token&gt;   -- NOT 'R'-prefixed
    ///   S->C  'R' + int32(0)                       -- AUTH_REQ_OK once the context completes
    /// NegotiateAuthentication's outgoing/incoming blobs are already standard
    /// GSS-API tokens on the wire, so unlike the (unsupported) legacy path
    /// there is no wrapper to strip/rewrap — tokens go straight onto the
    /// socket via the existing send()/ReadN() framing helpers.
    /// </summary>
    private void DoGssApiAuth()
    {
        NegotiateAuthentication neg;
        try { neg = KerberosAuth.BeginGssApi(Host, _krb5Opts); }
        catch (Exception e) { throw KerberosAuth.TranslateFailure(e, Host); }

        try { RunGssExchange(new KerberosAuth.NegotiateContext(neg)); }
        finally { neg.Dispose(); }
    }

    /// <summary>
    /// AUTH_REQ_KRB5 (code 2): the legacy krb5_sendauth exchange (PROTOCOL.md
    /// section 4), the one NPS offers to client type 2 (#107). Same wire steps
    /// as the JDBC and C drivers:
    ///   C->S  [int32 len]"KRB5_SENDAUTH_V1.0\0"  [int32 len]"netezza\0"
    ///   S->C  one ack byte (0)
    ///   C->S  [int32 len]&lt;bare AP-REQ&gt;
    ///   S->C  int32 status, then [int32 len]&lt;bare AP-REP&gt;
    /// The AP-REP is the only proof that the server holds the service key, so
    /// the context must end authenticated and mutually authenticated (#42).
    /// </summary>
    private void DoKrb5Auth()
    {
        NegotiateAuthentication neg;
        try { neg = KerberosAuth.BeginGssApi(Host, _krb5Opts); }
        catch (Exception e) { throw KerberosAuth.TranslateFailure(e, Host); }
        try { RunKrb5Sendauth(new KerberosAuth.NegotiateContext(neg)); }
        finally { neg.Dispose(); }
    }

    private void WriteLenPrefixed(byte[] payload)
    {
        _s.Write(I32(payload.Length));
        _s.Write(payload);
    }

    /// <summary>The sendauth exchange, split from the context build so a test
    /// can drive it with a fake context.</summary>
    internal void RunKrb5Sendauth(KerberosAuth.IGssContext neg)
    {
        // Build the AP-REQ before anything goes on the wire.
        byte[]? init = neg.GetOutgoingBlob((byte[]?)null, out var status);
        // The context must still wait for the AP-REP: a context that says it
        // is complete now could not prove that the AP-REP below was checked.
        if (status == NegotiateAuthenticationStatusCode.Completed)
            throw new SmartWireException("Kerberos: the security context completed before the AP-REP; refusing (mutual authentication is required)");
        if (status != NegotiateAuthenticationStatusCode.ContinueNeeded)
            throw KerberosAuth.TranslateStatusFailure(status, Host);
        if (init is not { Length: > 0 })
            throw new SmartWireException("Kerberos: the security context produced no AP-REQ");
        byte[] apReq = KerberosAuth.StripGssWrapper(init);

        WriteLenPrefixed(Str("KRB5_SENDAUTH_V1.0"));
        WriteLenPrefixed(Str("netezza"));
        _s.Flush();
        byte ack = ReadByte();
        if (ack != 0) throw new SmartWireException($"KRB5 sendauth: the server refused the version strings (ack byte {ack})");
        WriteLenPrefixed(apReq);
        _s.Flush();

        ReadI32(); // status word ahead of the AP-REP (0 on success)
        int n = ReadI32();
        if (n <= 0 || n > (1 << 20)) throw new SmartWireException($"KRB5 sendauth: AP-REP length {n} is out of range");
        byte[] apRep = ReadN(n);
        neg.GetOutgoingBlob(KerberosAuth.WrapApRep(apRep), out status);
        if (status != NegotiateAuthenticationStatusCode.Completed)
            throw new SmartWireException(
                $"Kerberos: AP-REP verification failed ({status}); the server is not authenticated, refusing to continue");
        if (!neg.IsAuthenticated)
            throw new SmartWireException("Kerberos: the security context is not complete after the AP-REP; server not authenticated");
        if (!neg.IsMutuallyAuthenticated)
            throw new SmartWireException("Kerberos: the context is not mutually authenticated; the server did not prove its identity");
        _krbCompleted = true;
    }

    private const int MaxGssRounds = 8;

    /// <summary>Test seam: replace the transport stream. Query() then runs
    /// against it without a TcpClient.</summary>
    internal void UseStream(Stream s) { _s = s; _streamOnly = true; _buffered = true; _rpos = _rlen = 0; _pendingRead = null; }
    private bool _streamOnly;

    /// <summary>The GSS continuation loop, split from the context build so a
    /// test can drive it with a fake context. AUTH_OK is accepted only after
    /// the context is authenticated AND mutually authenticated (#42).</summary>
    internal void RunGssExchange(KerberosAuth.IGssContext neg)
    {
        {
            byte[]? outgoing = neg.GetOutgoingBlob((byte[]?)null, out var status);
            if (status != NegotiateAuthenticationStatusCode.Completed
                && status != NegotiateAuthenticationStatusCode.ContinueNeeded)
                throw KerberosAuth.TranslateStatusFailure(status, Host);
            if (outgoing is { Length: > 0 }) Send(outgoing);
            bool serverSentToken = false;
            int rounds = 0;

            // Loop through AUTH_REQ_GSS_CONTINUE rounds (normally exactly one,
            // carrying the server's AP-REP, per PROTOCOL.md's single-round-trip
            // capture) until AUTH_REQ_OK arrives. A bad/expired ticket surfaces
            // here as a NegotiateAuthentication failure, translated to an
            // actionable message — never a raw framework exception.
            while (true)
            {
                byte t = ReadByte();
                if (t == 'E') throw new SmartWireException($"GSS auth: authentication failed: {ReadErrorBody()} (frame 'E')");
                if (t != 'R') throw new SmartWireException($"GSS auth: expected 'R' continuation, got 0x{t:x2}");
                int c = ReadI32();
                if (c == AUTH_REQ_OK)
                {
                    if (serverSentToken)
                    {
                        // The server sent its AP-REP: it must verify (#42).
                        if (!neg.IsAuthenticated)
                            throw new SmartWireException(
                                "GSS auth: the security context is not complete; refusing AUTH_OK from an unauthenticated server");
                        if (!neg.IsMutuallyAuthenticated)
                            throw new SmartWireException(
                                "GSS auth: the context is not mutually authenticated; the server did not prove its identity");
                    }
                    else if (RequireKerberos)
                    {
                        // Measured live: NPS 7.2 and 11.2 end the .NET GSS
                        // exchange with AUTH_OK and no AP-REP, so the server
                        // never proves its identity. Kerberos=true asks for
                        // that proof (same rule as JDBC kerberos=true).
                        throw new SmartWireException(
                            "GSS auth: the server sent AUTH_OK without an AP-REP, so it did not prove its identity; "
                          + "Kerberos=true requires mutual authentication, refusing the connection");
                    }
                    else
                    {
                        Console.Error.WriteLine(
                            "smartwire: WARNING - the server ended the Kerberos exchange without an AP-REP, "
                          + "so its identity is not verified (set Kerberos=true to refuse such a server)");
                    }
                    _krbCompleted = true;
                    return; // caller's normal post-auth loop (K/Z) picks up from here
                }
                if (c != AUTH_REQ_GSS_CONTINUE)
                    throw new SmartWireException($"GSS auth: unexpected code {c} (expected GSS_CONTINUE=8 or OK=0)");
                // #52: a Kerberos exchange is one round; a server that
                // never stops sending CONTINUE must not keep us here.
                if (++rounds > MaxGssRounds)
                    throw new SmartWireException($"GSS auth: more than {MaxGssRounds} continuation rounds; refusing");
                serverSentToken = true;
                byte[] serverToken = ReadN(ReadI32());
                byte[]? next = neg.GetOutgoingBlob(serverToken, out status);
                // #52: every status other than Completed/ContinueNeeded is a
                // failure (OutOfSequence, MessageAltered, ...), reported
                // here rather than as a later "context not complete".
                if (status != NegotiateAuthenticationStatusCode.Completed
                    && status != NegotiateAuthenticationStatusCode.ContinueNeeded)
                    throw KerberosAuth.TranslateStatusFailure(status, Host);
                if (next is { Length: > 0 }) Send(next);
                // If next is empty/null and status is Completed, the context is
                // done on our side; keep looping to read the server's final
                // 'R'+AUTH_REQ_OK — it always sends that per PROTOCOL.md.
            }
        }
    }

    // ---- query channel ------------------------------------------------------

    /// <summary>
    /// Run a SQL statement. Returns an NpsResult for row-returning statements,
    /// null for DDL/DML (check <see cref="LastUpdateCount"/>).
    /// </summary>
    public NpsResult? Query(string sql) => Query(sql, null);

    /// <summary>#816: with a sink, each row goes to the sink as it is read
    /// (the sink can block, so the caller's reader paces the socket reads),
    /// and no row is kept in the result.</summary>
    internal NpsResult? Query(string sql, IRowSink? sink) => QueryA(sql, sink, false).GetAwaiter().GetResult();

    /// <summary>#1016: Query with real async socket I/O.</summary>
    internal ValueTask<NpsResult?> QueryAsync(string sql, IRowSink? sink = null) => QueryA(sql, sink, true);

    private async ValueTask<NpsResult?> QueryA(string sql, IRowSink? sink, bool async)
    {
        // #155 rule F: one statement at a time. A second caller fails before
        // its write, so two replies never interleave on the stream.
        CheckNoReader();
        if (!_gate.TryEnter(async)) throw Busy();
        _sink = sink;
        if (sink is not null) StreamOpen = true;
        try
        {
            // #155 rule G: reset before any refusal, so a refusal never
            // replays the tags of the statement before it.
            LastSent = false;
            LastRefusedInStep = false;
            LateCancelAbort = false;
            // (#29) a load error ends the session and closes the connection
            if (_tcp is null && !_streamOnly) throw new SmartWireException("connection is closed");
            // #1016: an async call waits for an earlier cancel without a thread.
            if (async) await WaitForCancelsAsync().ConfigureAwait(false);
            // 9.10.1: a late 'E' of the statement before is never the answer
            // of this one. The connection reads it first (Tracked); this
            // covers a statement that the driver sends by itself.
            bool txHint = TxOpenBefore;
            TxOpenBefore = false;
            if (await ConsumeLateA(async).ConfigureAwait(false) is { } early)
            {
                string w = "smartwire: WARNING - a cancel request reached the session after the statement before had ended; the server answered: " + early;
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
            // PR #1055 review: an async call waited above; it must not block
            // here a second time when that wait ended at its bound.
            lock (_runLock) { if (!async) WaitForCancels(); _runId++; _running = true; _inStep = false; _drainTimedOut = false; _idleTimedOut = false; _loadGuardFired = false; _cancelSent = false; ClearHeld(); _readerPaused = false; }
            NpsResult? result;
            bool late;
            try
            {
                result = await QueryCoreA(sql, async).ConfigureAwait(false);
                // PR #194 review: the drain watchdog can close the socket
                // after the 'Z' read but before the in-step mark. End the run
                // under the lock (the watchdog checks it there), and report a
                // close that happened before.
                late = EndRunClosedByWatchdog();
            }
            catch (Exception e) when (LastSent && !_inStep)
            {
                // #155 rule F: the reply was not read to its 'Z', so the next
                // statement would read the rest of this one. Close.
                bool drainTimedOut, idleTimedOut; long heldRun;
                lock (_runLock) { drainTimedOut = _drainTimedOut; idleTimedOut = _idleTimedOut; heldRun = _heldRun; }
                // 9.10.1: this close ends the read before the 'Z'. A held
                // cancel goes out first, so the server ends the statement
                // before it sees the closed socket (#188).
                if (heldRun != 0 && !drainTimedOut && !idleTimedOut) SendHeldNow(heldRun);
                Dispose();
                if (idleTimedOut) throw new SmartWireException(IdleDrainError(DrainTimeout), e);
                if (drainTimedOut && _loadGuardFired)
                    throw new SmartWireException(
                        $"the server did not answer the failed external-table load within {CancelDrainBound.TotalSeconds:0} s; "
                      + "the driver sent a cancel request at half of that time and at the end, and the connection is closed", e);
                if (drainTimedOut)
                    throw new SmartWireException(
                        $"the server did not end the cancelled statement within {CancelDrainBound.TotalSeconds:0} s "
                      + "after the cancel request; the connection is closed", e);
                if (e is SmartWireException && e.Message.Contains("connection is closed", StringComparison.Ordinal)) throw;
                throw new SmartWireException(
                    $"{e.Message}; the connection is closed, because the reply was not read to its end", e);
            }
            catch (Exception e) when (EndRunClosedByWatchdog())
            {
                Dispose();
                throw new SmartWireException(LateDrainClose + ": " + e.Message, e);
            }
            finally
            {
                lock (_runLock)
                {
                    _running = false;
                    ClearHeld();
                    _drainTimer?.Dispose();
                    _drainTimer = null;
                    _idleTimer?.Dispose();
                    _idleTimer = null;
                    _resendTimer?.Dispose();
                    _resendTimer = null;
                }
                // F2 addendum 2: return only after any cancel of this
                // statement is applied by the server. #1016: an async call
                // waits without a thread.
                if (async) await WaitForCancelsAsync().ConfigureAwait(false);
                else lock (_runLock) WaitForCancels();
            }
            if (late)
            {
                Dispose();
                throw new SmartWireException(LateDrainClose);
            }
            // 9.10.1: a cancel went out, and the answer came with no error:
            // the cancel crossed the complete answer. Outside a transaction
            // NPS sends nothing more. In a transaction it aborts the
            // transaction and sends a late 'E' and 'Z' (#1025): read them
            // now, so they never read as the answer of the next statement.
            bool crossed;
            lock (_runLock) crossed = _cancelSent;
            if (crossed)
            {
                _lateEPossible = true;
                if (TxOpenAfter(txHint) && await ReadLateA(LateWait, async).ConfigureAwait(false) is { } lateErr)
                {
                    LateCancelAbort = true;
                    LateCancelText = lateErr;
                    throw new SmartWireException(lateErr, ErrorRules.SqlStateFor(lateErr) ?? "57014");
                }
            }
            return result;
        }
        finally { _sink = null; StreamOpen = false; _gate.Exit(); }
    }

    // ---- 9.10.1: the late 'E' of a cancel that crossed the answer --------

    /// <summary>The connection sets it before each statement: a transaction
    /// is open on the server. The wire follows the tags of the statement
    /// from there. Read once and cleared by Query.</summary>
    internal bool TxOpenBefore;

    /// <summary>A cancel went out after a complete answer, and its late
    /// 'E' has not been read yet.</summary>
    private bool _lateEPossible;
    internal bool LateEPossible => _lateEPossible;

    /// <summary>The last Query() failed with the late 'E' of its own cancel
    /// (the answer itself was complete).</summary>
    internal bool LateCancelAbort { get; private set; }
    /// <summary>The server text of that late 'E'.</summary>
    internal string? LateCancelText { get; private set; }

    private bool TxOpenAfter(bool open)
    {
        foreach (var tag in LastTags)
        {
            if (tag == "BEGIN") open = true;
            else if (tag is "COMMIT" or "ROLLBACK") open = false;
        }
        return open;
    }

    /// <summary>The server texts that answer a cancel (#188, #440).</summary>
    internal static bool IsCancelText(string m) =>
        m.Contains("Query was cancelled", StringComparison.Ordinal)
        || m.Contains("Transaction rolled back by client", StringComparison.Ordinal)
        || m.Contains("Current transaction block is aborted", StringComparison.Ordinal);

    /// <summary>9.10.1 rule 2: before a statement, read a pending late 'E'
    /// and its 'Z'. Returns the server text, or null. Call it under the
    /// session lock.</summary>
    internal async ValueTask<string?> ConsumeLateA(bool async)
    {
        if (!_lateEPossible || IsClosed) return null;
        var err = await ReadLateA(HeldProbe, async).ConfigureAwait(false);
        // The cancel was applied before the call before ended (its EOF read),
        // so NPS has sent its late 'E' by now if it sends one.
        _lateEPossible = false;
        return err;
    }

    /// <summary>Wait at most <paramref name="wait"/> for a late answer and
    /// read it to its 'Z'. Returns the 'E' text, or null when no byte came.
    /// Any other message means that the stream is out of step: close.</summary>
    private async ValueTask<string?> ReadLateA(TimeSpan wait, bool async)
    {
        if (!await PeekA(wait, async).ConfigureAwait(false)) return null;
        _lateEPossible = false;
        string? err = null;
        try
        {
            while (true)
            {
                byte r = await ReadByteA(async).ConfigureAwait(false);
                if (r is not ((byte)'E' or (byte)'N' or (byte)'Z'))
                    throw new SmartWireException($"unexpected message type 0x{r:x2} after the end of the answer");
                await ReadNA(4, async).ConfigureAwait(false);
                var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                if (r == 'E') err ??= Encoding.UTF8.GetString(body).TrimEnd('\0').Trim();
                else if (r == 'N') AddNotice(body);
                else break;
            }
        }
        catch (Exception e)
        {
            Dispose();
            throw new SmartWireException(
                $"the session sent data after the end of the answer, so the driver closed the connection: {e.Message}", e);
        }
        return err;
    }

    /// <summary>#816: the sink of the running query, or null.</summary>
    private IRowSink? _sink;
    /// <summary>#816: a data reader streams the running query.</summary>
    internal volatile bool StreamOpen;
    internal const string ReaderOpenError =
        "connection busy: a data reader is open on this connection; read it to the end or close it before you run another command";
    /// <summary>#816: the busy error, with the reason when a reader holds the connection.</summary>
    internal SmartWireException Busy() => new(StreamOpen || OpenReader is not null ? ReaderOpenError : BusyError);

    /// <summary>#816: the stream of the open data reader. It keeps the
    /// connection busy until the reader reaches its end or is closed, also
    /// when the whole answer is already in the reader's buffer (as the
    /// ADO.NET providers do). Only the reader's own producer thread may run
    /// a statement then (the ROLLBACK after a cancelled BEGIN or COMMIT).</summary>
    internal RowStream? OpenReader { get => Volatile.Read(ref _openReader); set => Volatile.Write(ref _openReader, value); }
    private RowStream? _openReader;

    internal void CheckNoReader()
    {
        if (OpenReader is { } o && !o.IsProducerHere)
            throw new SmartWireException(ReaderOpenError);
    }

    internal void ClaimReader(RowStream s)
    {
        if (Interlocked.CompareExchange(ref _openReader, s, null) is not null)
            throw new SmartWireException(ReaderOpenError);
    }

    internal void ReaderEnded(RowStream s) => Interlocked.CompareExchange(ref _openReader, null, s);
    internal static bool IsBusy(SmartWireException e) => e.Message is BusyError or ReaderOpenError;

    private const string LateDrainClose =
        "the drain deadline closed the connection just as the cancelled statement ended; the connection is closed";

    /// <summary>Mark the run as ended (under _runLock, so the watchdog can no
    /// longer fire) and tell whether the watchdog already closed the socket.</summary>
    private bool EndRunClosedByWatchdog()
    {
        lock (_runLock) { _running = false; return _drainTimedOut; }
    }

    private readonly IoGate _gate = new();
    /// <summary>Held for one send-and-read; the connection holds it around
    /// its transaction tracking too. #1016: a lock that an async statement
    /// can hold across its awaits (see IoGate).</summary>
    internal IoGate Gate => _gate;
    internal const string BusyError =
        "connection busy: another statement runs on this connection; use one connection per thread";
    /// <summary>The last query's reply was read (or drained) to its 'Z'.</summary>
    private bool _inStep = true;
    /// <summary>Test seam: runs after the 'Z' read, before the in-step mark.</summary>
    internal Action? AfterZHook;
    /// <summary>#1016 test seam: runs just after the in-step mark of 'Z'.</summary>
    internal Action? AfterInStepHook;

    /// <summary>True after Dispose (or a close on an out-of-step reply).</summary>
    internal bool IsClosed => _tcp is null && !_streamOnly;

    // ---- #102: cancel ---------------------------------------------------------

    public int Port;
    /// <summary>Backend process id and secret key from the 'K' message.</summary>
    internal int BackendPid, BackendKey;
    internal bool HasBackendKey;
    private readonly object _runLock = new();
    private long _runId;
    private bool _running;

    /// <summary>The id that the next Query() call gets. A timer that
    /// captures it cancels only that statement.</summary>
    private bool _cancelTlsWarned;
    /// <summary>Test seam: treat the session as TLS.</summary>
    internal bool TlsForTest;
    internal bool IsTlsSession => TlsForTest || _s is System.Net.Security.SslStream;

    internal long NextRunId { get { lock (_runLock) return _runId + 1; } }

    /// <summary>Test seam: sends the 16-byte CancelRequest.</summary>
    internal Action<string, int, byte[]> CancelSender = SendCancelPacket;

    /// <summary>
    /// Send a CancelRequest for the running statement: only while a
    /// statement of THIS connection runs (runId null = any statement of this
    /// connection, else only that one), and only with this connection's pid
    /// and key. Returns false when nothing was sent.
    /// </summary>
    internal const string NoKeyError = "query_timeout is set but the server sent no cancel key, so the driver cannot enforce it";

    /// <summary>9.6.2-9.6.4: cancel only run <paramref name="runId"/>, while it
    /// runs. The run id, pid and key are read under the lock; the socket is
    /// opened and written outside it, so a slow host never blocks the end of
    /// the statement or the next execute.</summary>
    internal bool CancelRunning(long runId) => CancelRunning(runId, false);

    /// <summary>9.9.3: <paramref name="onHeldFail"/> runs when the driver
    /// held the cancel and its later send failed. The caller clears its
    /// "timeout fired" or "cancelled" mark there, so a later error of the
    /// statement is not reported as a timeout or a cancel.</summary>
    internal bool CancelRunning(long runId, Action onHeldFail) => CancelRunning(runId, false, onHeldFail);

    /// <summary>9.10.1: <paramref name="now"/> sends at once (a drain that
    /// must end before its 'Z'). Else the cancel goes out at once only when
    /// a cancel of this run already went out or an external-table load sends
    /// its file; otherwise the driver holds it (see Hold) and returns true.
    /// A held cancel is void when the reader reads the 'Z'.</summary>
    internal bool CancelRunning(long runId, bool now, Action? onHeldFail = null)
    {
        string host; int port; byte[] packet; bool warn;
        lock (_runLock)
        {
            // #1016: never after the complete answer ('Z' read, see QueryCoreA).
            if (!_running || runId != _runId || _inStep) return false;
            if (!HasBackendKey) throw new SmartWireException(NoKeyError);
            // 9.10.1 rule 5: only one cancel send runs for one statement.
            if (_sendInFlightRun == runId) return true;
            // 9.10.1 rule 1: a reader that waits on the server (in a read,
            // no received byte) gets the cancel at once, on this thread. A
            // send failure then reaches the caller as an error (9.9.3).
            if (!now && !_cancelSent && !_extSending && HoldCancels && !ReaderWaitsOnServer())
            {
                if (_heldRun != runId) Hold(runId, onHeldFail);
                return true;
            }
            ClearHeld();
            (host, port, packet, warn) = PrepareSend(runId);
        }
        DoSend(runId, host, port, packet, warn, throwOnError: true);
        return true;
    }

    /// <summary>Test seam: false sends every cancel at once (the old rule),
    /// so a test can show what the hold prevents.</summary>
    internal bool HoldCancels = true;

    // 9.10.1 bounds of a held cancel. Settable for tests.
    internal static TimeSpan HeldProbe = TimeSpan.FromMilliseconds(5);
    internal static long HeldMaxBytes = 8L << 20;
    internal static TimeSpan HeldMaxReading = TimeSpan.FromSeconds(1);
    internal static TimeSpan HeldCap = TimeSpan.FromSeconds(30);
    /// <summary>9.10.1: the wait for a late 'E' and its 'Z' in a transaction.</summary>
    internal static TimeSpan LateWait = TimeSpan.FromMilliseconds(500);

    // The held cancel (guarded by _runLock). 0 = none.
    private long _heldRun;
    private long _heldBytes;
    private System.Diagnostics.Stopwatch? _heldReading;
    private Timer? _heldCapTimer, _heldProbeTimer;
    private bool _readerPaused;
    private long _sendInFlightRun;
    /// <summary>9.10.1: an external-table load sends its file now.</summary>
    private volatile bool _extSending;

    /// <summary>Hold the cancel of run <paramref name="runId"/> (under _runLock).</summary>
    private void Hold(long runId, Action? onFail)
    {
        ClearHeld();
        _heldRun = runId;
        _heldFail = onFail;
        _heldBytes = 0;
        // Only the time that the reader spends reading counts for the 1 s
        // bound; a reader that waits for the caller (a full data reader
        // buffer) is covered by the 30 s timer.
        _heldReading = new System.Diagnostics.Stopwatch();
        if (!_readerPaused) _heldReading.Start();
        _heldCapTimer = new Timer(_ => SendHeld(runId, $"{HeldCap.TotalSeconds:0.###} s passed after the cancel request"),
            null, HeldCap, Timeout.InfiniteTimeSpan);
        if (_readerInRead) ArmWaitProbe(runId);
    }

    /// <summary>The reader is in a read now (under _runLock). If the same
    /// read still waits after the probe time and the socket holds no byte,
    /// the reader waits on the server: send the held cancel. If bytes came,
    /// the reader takes them, and its next fill probes.</summary>
    private void ArmWaitProbe(long runId)
    {
        long seq = Interlocked.Read(ref _readSeq);
        _heldProbeTimer?.Dispose();
        _heldProbeTimer = new Timer(_ =>
        {
            // A read task that has ended holds received bytes.
            if (!_readerInRead || Interlocked.Read(ref _readSeq) != seq || _curRead is { IsCompleted: true }) return;
            if (SocketHasBytes())
            {
                // Received, but the read has not taken them yet: look again.
                lock (_runLock)
                    if (_heldRun == runId)
                        try { _heldProbeTimer?.Change(HeldProbe, Timeout.InfiniteTimeSpan); } catch (ObjectDisposedException) { /* the hold ended */ }
                return;
            }
            SendHeld(runId, $"the reader waited on the server for {HeldProbe.TotalMilliseconds:0} ms");
        }, null, HeldProbe, Timeout.InfiniteTimeSpan);
    }

    /// <summary>The reader is in a read that has not ended, and the socket
    /// holds no received byte: the reader waits on the server.</summary>
    private bool ReaderWaitsOnServer()
        => _readerInRead && _curRead is not { IsCompleted: true } && !SocketHasBytes();

    /// <summary>Runs when the send of the held cancel fails (9.9.3).</summary>
    private Action? _heldFail;

    /// <summary>The socket of the session holds bytes that no read has taken.</summary>
    private bool SocketHasBytes()
    {
        try { return _tcp is { } tcp && tcp.Client.Poll(0, System.Net.Sockets.SelectMode.SelectRead); }
        catch (Exception) { return false; } // a closed socket: the read fails by itself
    }

    /// <summary>Void the held cancel (under _runLock).</summary>
    private void ClearHeld()
    {
        _heldRun = 0;
        _heldFail = null;
        _heldReading = null;
        _heldCapTimer?.Dispose(); _heldCapTimer = null;
        _heldProbeTimer?.Dispose(); _heldProbeTimer = null;
    }

    /// <summary>#816 data reader: the producer waits for the caller (true)
    /// or reads again (false). The 1 s bound of a held cancel stops then.</summary>
    internal void ReaderPaused(bool paused)
    {
        lock (_runLock)
        {
            _readerPaused = paused;
            if (_heldReading is { } sw) { if (paused) sw.Stop(); else sw.Start(); }
        }
    }

    /// <summary>Send the held cancel of <paramref name="runId"/> now, if it
    /// is still held. The send runs on a pool thread, so the reader goes on
    /// reading; a failure is a WARNING (9.9.3).</summary>
    private void SendHeld(long runId, string why)
    {
        string host; int port; byte[] packet; bool warn; Action? onFail;
        lock (_runLock)
        {
            if (_heldRun != runId || !_running || runId != _runId || _inStep) return;
            onFail = _heldFail;
            ClearHeld();
            (host, port, packet, warn) = PrepareSend(runId);
        }
        SessionSettings.Debug?.Invoke($"smartwire: the held cancel request goes out: {why}");
        ThreadPool.UnsafeQueueUserWorkItem(_ => DoSend(runId, host, port, packet, warn, throwOnError: false, onFail), null);
    }

    /// <summary>9.10 step 4: a drain that must end before its 'Z' sends a
    /// held cancel first, on this thread.</summary>
    private void SendHeldNow(long runId)
    {
        bool held;
        lock (_runLock) held = _heldRun == runId && runId != 0;
        if (!held) return;
        try { CancelRunning(runId, true); }
        catch (Exception e)
        {
            string w = $"smartwire: WARNING - the held cancel request failed before the close: {e.Message}";
            Console.Error.WriteLine(w);
            SessionSettings.Debug?.Invoke(w);
        }
    }

    /// <summary>Take the address and packet of a cancel send and count it
    /// in flight (under _runLock).</summary>
    private (string, int, byte[], bool) PrepareSend(long runId)
    {
        string host; int port; bool warn = false;
        // F2 addendum 4: the connected peer address (no DNS lookup;
        // round-robin DNS could reach another server).
        if (_peer is { } peer)
        {
            var ip = peer.Address.IsIPv4MappedToIPv6 ? peer.Address.MapToIPv4() : peer.Address;
            host = ip.ToString(); port = peer.Port;
        }
        else { host = Host; port = Port; }
        var packet = CancelPacket(BackendPid, BackendKey);
        if (IsTlsSession && !_cancelTlsWarned) { _cancelTlsWarned = true; warn = true; }
        // F2 addendum 2: Query() does not return until this cancel is
        // applied, so a late cancel cannot hit the next statement.
        _cancelsInFlight++;
        _sendInFlightRun = runId;
        // Set before the send: the server error can arrive, and an
        // exception filter (first pass, before Query's finally) can read
        // the flag, before the send returns.
        _cancelSent = true;
        return (host, port, packet, warn);
    }

    private void DoSend(long runId, string host, int port, byte[] packet, bool warn, bool throwOnError, Action? onFail = null)
    {
        try
        {
            if (warn)
            {
                // Measured on NPS 7.2 and 11.2: a TLS-first cancel socket
                // hangs (NPS does TLS only inside its own handshake), and a
                // plaintext CancelRequest works on a TLS session.
                const string w = "smartwire: WARNING - this session uses TLS, but the cancel request goes in "
                    + "plaintext on a new socket. An observer on the network learns this session's cancel key "
                    + "and can cancel its statements. No query data is exposed.";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
            try { CancelSender(host, port, packet); }
            catch (Exception e)
            {
                lock (_runLock) if (runId == _runId) _cancelSent = false;
                var err = e is SmartWireException ? e
                    : new SmartWireException($"cancel: cannot send the cancel request to {host}:{port}: {e.Message}", e);
                if (throwOnError) throw err;
                // The caller forgets its timeout or cancel mark first.
                try { onFail?.Invoke(); } catch (Exception) { /* a mark only */ }
                // 9.9.3: a held cancel that fails is a WARNING; the statement runs on.
                string w = $"smartwire: WARNING - the held cancel request could not be sent, so the statement runs on: {err.Message}";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
                return;
            }
            StartDrainWatchdog(runId);
        }
        finally
        {
            lock (_runLock)
            {
                _cancelsInFlight--;
                if (_sendInFlightRun == runId) _sendInFlightRun = 0;
                Monitor.PulseAll(_runLock);
                // #1016: wake an async call that waits for the cancels.
                if (_cancelsInFlight == 0) { _cancelsIdle?.TrySetResult(); _cancelsIdle = null; }
            }
        }
    }

    /// <summary>
    /// F2 addendum 4: Close or Dispose while a statement runs on another
    /// thread. Cancel it, let that thread drain to 'Z' (the drain deadline
    /// still applies), and close only then. NPS 7.2 restarts when a client
    /// closes its socket under a running statement.
    /// </summary>
    public void CloseAfterDrain() => CloseAfterDrainA(false).GetAwaiter().GetResult();

    /// <summary>#1016: CloseAfterDrain that waits for the drain without a thread.</summary>
    internal ValueTask CloseAfterDrainAsync() => CloseAfterDrainA(true);

    private async ValueTask CloseAfterDrainA(bool async)
    {
        ClosePending = true;
        long runId = 0;
        lock (_runLock) if (_running) runId = _runId;
        // #816 (owner decision 2026-12-09): the running statement streams to
        // an open data reader. Close ends that stream early, so it drains
        // only and sends NO cancel. The DrainTimeout watchdog bounds a
        // silent server; a live server sends on until 'Z'.
        if (runId != 0 && OpenReader is { } reader && !reader.IsProducerHere)
        {
            reader.Discard = true;
            StartIdleDrain();
            // PR #839 review: a bounded wait. The watchdog closes the socket
            // after DrainTimeout with no data; the margin covers the end of
            // the producer. A server that still trickles past it is closed
            // under (with a warning), as in the cancel path below.
            var holdWait = DrainTimeout + TimeSpan.FromSeconds(5);
            bool held = async ? await _gate.TryAcquireAsync(holdWait).ConfigureAwait(false) : _gate.TryAcquire(holdWait);
            if (held) _gate.Entered(async);
            if (!held)
            {
                SendHeldNow(runId); // 9.10.1: a held cancel goes out before the close
                string w = $"smartwire: WARNING - close: the drain of the open data reader did not end within {DrainTimeout.TotalSeconds:0.###} s + 5 s; closing under it";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
            try
            {
                Dispose();
                // PR #839 review: the DrainTimeout expiry must reach the
                // caller of Close, not only the reader's end error.
                lock (_runLock)
                    if (_idleTimedOut) CloseDrainError = new SmartWireException(IdleDrainError(DrainTimeout));
            }
            finally { if (held) _gate.Exit(); }
            return;
        }
        if (runId != 0)
        {
            // #1016: the cancel send dials a new socket and reads it to EOF
            // (up to 5 s). An async close does that on a pool thread, so the
            // caller of CloseAsync does not wait for it.
            try { if (async) await Task.Run(() => CancelRunning(runId)).ConfigureAwait(false); else CancelRunning(runId); }
            catch (Exception e)
            {
                string w = $"smartwire: WARNING - close during a statement: the cancel request failed: {e.Message}";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
        }
        // The run ends within the cancel deadline plus the drain deadline
        // (the drain watchdog closes at worst); wait for that.
        var gotWait = CancelDrainBound + CancelConnectTimeout + TimeSpan.FromSeconds(2);
        bool got = async ? await _gate.TryAcquireAsync(gotWait).ConfigureAwait(false) : _gate.TryAcquire(gotWait);
        if (got) _gate.Entered(async);
        if (!got)
        {
            SendHeldNow(runId); // 9.10.1: a held cancel goes out before the close
            string w = "smartwire: WARNING - close: the running statement did not end after the cancel and the drain deadline; closing under it";
            Console.Error.WriteLine(w);
            SessionSettings.Debug?.Invoke(w);
        }
        try { Dispose(); }
        finally { if (got) _gate.Exit(); }
    }

    /// <summary>PR #194 review: Close() runs. The server rolls back an open
    /// transaction when the session ends, so no ROLLBACK is sent then.</summary>
    internal volatile bool ClosePending;

    /// <summary>#816, PR #839 review: Close drained an open data reader and
    /// the DrainTimeout passed. Connection.Close throws it after the close.</summary>
    internal SmartWireException? CloseDrainError;

    /// <summary>Cancel requests sent or in progress (guarded by _runLock).</summary>
    private int _cancelsInFlight;
    private bool _cancelSent;

    /// <summary>#982: a cancel request is still in progress. The statement
    /// can have ended before the server applied the cancel; the cancel can
    /// then reach the next statement on this session, so the connection
    /// pool must not lend such a session to another connection.</summary>
    internal bool CancelPending { get { lock (_runLock) return _cancelsInFlight > 0; } }

    /// <summary>True when the driver sent a CancelRequest during the last
    /// Query() call.</summary>
    internal bool LastCancelled { get { lock (_runLock) return _cancelSent; } }

    /// <summary>F2 addendum 2 and 3: wait (with _runLock held) until no
    /// cancel request is in progress, at most 5 s. Each cancel request has
    /// one 5 s deadline for its dial, write and EOF read.</summary>
    /// <summary>#1016: completed when no cancel request is in progress (guarded by _runLock).</summary>
    private TaskCompletionSource? _cancelsIdle;

    /// <summary>#1016: WaitForCancels for an async call: the same 5 s bound,
    /// with no thread held. Call it without _runLock.</summary>
    private async ValueTask WaitForCancelsAsync()
    {
        var end = DateTime.UtcNow + CancelConnectTimeout;
        while (true)
        {
            Task idle;
            lock (_runLock)
            {
                if (_cancelsInFlight == 0) return;
                idle = (_cancelsIdle ??= new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)).Task;
            }
            var left = end - DateTime.UtcNow;
            if (left <= TimeSpan.Zero || await Task.WhenAny(idle, Task.Delay(left)).ConfigureAwait(false) != idle)
            {
                lock (_runLock) if (_cancelsInFlight == 0) return;
                string w = "smartwire: WARNING - a cancel request did not end in time; it can still reach the next statement";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
                return;
            }
        }
    }

    private void WaitForCancels()
    {
        var end = DateTime.UtcNow + CancelConnectTimeout;
        while (_cancelsInFlight > 0)
        {
            var left = end - DateTime.UtcNow;
            if (left <= TimeSpan.Zero || !Monitor.Wait(_runLock, left))
            {
                if (_cancelsInFlight == 0) break;
                string w = "smartwire: WARNING - a cancel request did not end in time; it can still reach the next statement";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
                break;
            }
        }
    }

    /// <summary>Run <paramref name="sql"/> and cancel it when it runs longer
    /// than <paramref name="deadline"/> (the cancel drain then bounds it).
    /// The driver uses it for the ROLLBACK after a cancelled BEGIN or COMMIT.</summary>
    internal NpsResult? QueryWithDeadline(string sql, TimeSpan deadline) => QueryWithDeadlineA(sql, deadline, false).GetAwaiter().GetResult();

    internal async ValueTask<NpsResult?> QueryWithDeadlineA(string sql, TimeSpan deadline, bool async)
    {
        long runId = NextRunId;
        using var t = new Timer(_ =>
        {
            try { CancelRunning(runId); }
            catch (Exception e)
            {
                string w = $"smartwire: WARNING - the deadline of '{sql}' expired but the cancel could not be sent: {e.Message}";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }
        }, null, deadline, Timeout.InfiniteTimeSpan);
        return await QueryA(sql, null, async).ConfigureAwait(false);
    }

    /// <summary>#188: how long the driver reads to 'Z' after a cancel before
    /// it closes the connection. Settable for tests.</summary>
    internal static TimeSpan CancelDrainBound = TimeSpan.FromSeconds(10);

    private Timer? _drainTimer;
    private Timer? _resendTimer;
    private bool _drainTimedOut;

    /// <summary>#816 (owner decision 2026-12-09): the no-data limit of the
    /// drain after an early end of a streamed result (connection-string key
    /// DrainTimeout, seconds, default 60). The limit starts again at each
    /// message from the server, so a slow but live answer never fails.</summary>
    internal TimeSpan DrainTimeout = TimeSpan.FromSeconds(60);
    private Timer? _idleTimer;
    private volatile bool _idleArmed;
    private bool _idleTimedOut;

    internal static string IdleDrainError(TimeSpan t) =>
        $"the server sent no data for {t.TotalSeconds:0.###} s (DrainTimeout) while the driver read the rest of the "
      + "answer after an early end of the data reader, so the driver closed the connection; the server may still "
      + "run the statement, and it rolls back an open transaction";

    /// <summary>
    /// #816: the caller ended a streamed result early (reader Close or
    /// Dispose, or Connection.Close). The producer reads the rest and drops
    /// it. This sends NO cancel: an early end only drains (owner decision
    /// 2026-12-09; a cancel is only for an explicit cancel and the query
    /// timeout). When the server sends nothing for DrainTimeout, the
    /// watchdog closes the socket, and the blocked read fails.
    /// </summary>
    internal void StartIdleDrain()
    {
        lock (_runLock)
        {
            if (!_running || _inStep || _idleTimer is not null) return;
            long runId = _runId;
            _idleArmed = true;
            _idleTimer = new Timer(_ =>
            {
                // 9.10.1: a held cancel goes out before the close.
                SendHeldNow(runId);
                lock (_runLock)
                {
                    if (!_running || runId != _runId || _inStep) return;
                    _idleTimedOut = true;
                    try { _s.Dispose(); } catch (Exception) { /* closing */ }
                    try { _tcp?.Dispose(); } catch (Exception) { /* closing */ }
                }
                string w = "smartwire: WARNING - " + IdleDrainError(DrainTimeout);
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }, null, DrainTimeout, Timeout.InfiniteTimeSpan);
        }
    }

    /// <summary>#816: a message came from the server: the no-data limit of
    /// an early-end drain starts again.</summary>
    private void IdleRestart()
    {
        if (!_idleArmed) return;
        lock (_runLock)
        {
            if (_idleTimer is null) { _idleArmed = false; return; }
            _idleTimer.Change(DrainTimeout, Timeout.InfiniteTimeSpan);
        }
    }

    /// <summary>
    /// #188: after the CancelRequest the running Query() reads on to 'Z'
    /// (the server ends the statement with "Query was cancelled"), so the
    /// connection stays usable. NPS 7.2 aborts and restarts when a client
    /// closes its socket while a query runs, so the socket is closed only
    /// when that drain does not end within CancelDrainBound. Closing the
    /// socket ends the blocked read; Query() then reports the closed
    /// connection.
    /// </summary>
    private void StartDrainWatchdog(long runId)
    {
        lock (_runLock)
        {
            if (!_running || runId != _runId || _drainTimer is not null) return;
            // F2 addendum 4: a cancel can be lost (sent before the backend
            // starts the statement, or ignored). At half the deadline, send
            // it once more; close only at the full deadline.
            _resendTimer = new Timer(_ =>
            {
                lock (_runLock)
                    if (!_running || runId != _runId || _inStep) return;
                string w = "smartwire: WARNING - the server has not ended the cancelled statement after "
                    + $"{CancelDrainBound.TotalSeconds / 2:0.#} s; sending the cancel request once more";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
                try { CancelRunning(runId); }
                catch (Exception e)
                {
                    string w2 = $"smartwire: WARNING - the second cancel request failed: {e.Message}";
                    Console.Error.WriteLine(w2);
                    SessionSettings.Debug?.Invoke(w2);
                }
            }, null, CancelDrainBound / 2, Timeout.InfiniteTimeSpan);
            _drainTimer = new Timer(_ =>
            {
                lock (_runLock)
                {
                    if (!_running || runId != _runId || _inStep) return;
                    _drainTimedOut = true;
                    try { _s.Dispose(); } catch (Exception) { /* closing */ }
                    try { _tcp?.Dispose(); } catch (Exception) { /* closing */ }
                }
                string w = $"smartwire: WARNING - the server did not end the cancelled statement within {CancelDrainBound.TotalSeconds:0} s; closing the connection";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }, null, CancelDrainBound, Timeout.InfiniteTimeSpan);
        }
    }

    internal static byte[] CancelPacket(int pid, int key) => Cat(I32(16), I32(80877102), I32(pid), I32(key));

    /// <summary>9.6.3: connect timeout of the cancel socket.</summary>
    internal static readonly TimeSpan CancelConnectTimeout = TimeSpan.FromSeconds(5);

    private static void SendCancelPacket(string host, int port, byte[] packet)
    {
        // 9.9.3: every failure is a SmartWireException, and the socket is
        // closed on every path (using).
        // F2 addendum 3: ONE deadline for the dial, the write and the EOF
        // read, so the cancel cannot use up the drain deadline.
        var end = DateTime.UtcNow + CancelConnectTimeout;
        bool literal = System.Net.IPAddress.TryParse(host, out var addr);
        using var tcp = literal ? new TcpClient(addr!.AddressFamily) : new TcpClient();
        try
        {
            var dial = literal ? tcp.ConnectAsync(addr!, port) : tcp.ConnectAsync(host, port);
            if (!dial.Wait(CancelConnectTimeout))
                throw new SmartWireException($"cancel: connect to {host}:{port} timed out after {CancelConnectTimeout.TotalSeconds:0} s");
            tcp.NoDelay = true;
            var s = tcp.GetStream();
            s.WriteTimeout = Math.Max(1, (int)Math.Ceiling((end - DateTime.UtcNow).TotalMilliseconds));
            s.Write(packet);
            s.Flush();
            // F2 addendum 2 (as libpq): the server closes the cancel socket
            // after it has applied the cancel. Read to EOF within the same
            // deadline, so the caller cannot send its next statement before
            // the cancel lands (a late cancel would fail that statement).
            var buf = new byte[64];
            while (true)
            {
                int left = (int)Math.Ceiling((end - DateTime.UtcNow).TotalMilliseconds);
                if (left <= 0) { CancelEofTimeout(host, port); break; }
                s.ReadTimeout = left;
                int n;
                try { n = s.Read(buf, 0, buf.Length); }
                catch (IOException e) when (e.InnerException is SocketException { SocketErrorCode: SocketError.TimedOut })
                { CancelEofTimeout(host, port); break; }
                catch (IOException) { break; }  // a reset also ends the request
                if (n == 0) break;
            }
        }
        catch (Exception e) when (e is not SmartWireException)
        {
            var cause = e is AggregateException ae ? ae.InnerException ?? e : e;
            throw new SmartWireException($"cancel: cannot send the cancel request to {host}:{port}: {cause.Message}", cause);
        }
    }

    private static void CancelEofTimeout(string host, int port)
    {
        string w = $"smartwire: WARNING - the server at {host}:{port} did not close the cancel socket within {CancelConnectTimeout.TotalSeconds:0} s";
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
    }

    /// <summary>NOTICE texts of the last statement (SHOW answers with one).</summary>
    public List<string> LastNotices { get; } = new();

    /// <summary>#155: one entry per statement of the last query text, in
    /// server order ("SELECT 1; SELECT 2" gives two result sets, and
    /// "INSERT ...; SELECT ..." keeps the INSERT count).</summary>
    public List<NpsStatementResult> LastResults { get; } = new();

    /// <summary>#155: every command tag of the last query text, in order.
    /// 'Z' has no transaction-status byte on NPS, so the connection follows
    /// the transaction state from these tags (BEGIN, COMMIT, ROLLBACK).</summary>
    public List<string> LastTags { get; } = new();

    /// <summary>#282: one entry per COMMIT tag of the last query text whose
    /// statement got a NOTICE with "COMMIT ignored" (the notice text). NPS
    /// 7.2 and 11.2 answer the COMMIT of an aborted transaction so, with the
    /// tag COMMIT, and they roll back.</summary>
    public List<string> LastIgnoredCommits { get; } = new();
    /// <summary>#282: the "COMMIT ignored" notice of the statement that runs
    /// now; reset at each 'C' and 'E', so it belongs to one statement.</summary>
    private string? _stmtCommitIgnored;

    /// <summary>#155: true when a statement of the last query text got the
    /// tag "*ABORT STATE*": the server ignored it, because an earlier
    /// statement of the transaction failed.</summary>
    public bool SawAbortState { get; private set; }

    /// <summary>#155: true once the last Query() wrote its SQL to the
    /// server. False after a client-side refusal: the server state did not
    /// change, so the transaction state must not change either.</summary>
    internal bool LastSent { get; private set; }

    /// <summary>Review of PR #279: the connection clears LastSent before
    /// each tracked send. A failure before Query() (a test hook, a client
    /// check) then never reads as "sent", with the flag of the statement
    /// before.</summary>
    internal void ClearLastSent() => LastSent = false;

    /// <summary>#155: the last Query() failed with a client-side refusal
    /// (LocalDataDir) at 'Z': the stream is in step, and the server did not
    /// fail the statement, so a transaction is not failed by it.</summary>
    internal bool LastRefusedInStep { get; private set; }
    internal const int MaxNotices = 100;
    /// <summary>#155: at most this many characters of notices per statement.</summary>
    internal const int MaxNoticeChars = 1024 * 1024;
    private long _noticeChars;

    /// <summary>9.7 and #155: keep the newest notices of one statement, at
    /// most MaxNotices and MaxNoticeChars; drop the oldest.</summary>
    private void AddNotice(byte[] body)
    {
        string n = Encoding.UTF8.GetString(body).TrimEnd('\0').Trim();
        if (n.Length > MaxNoticeChars) n = n[^MaxNoticeChars..];
        LastNotices.Add(n);
        if (n.Contains("COMMIT ignored", StringComparison.OrdinalIgnoreCase)) _stmtCommitIgnored = n; // #282
        _noticeChars += n.Length;
        while (LastNotices.Count > MaxNotices || _noticeChars > MaxNoticeChars)
        {
            _noticeChars -= LastNotices[0].Length;
            LastNotices.RemoveAt(0);
        }
    }

    private async ValueTask<NpsResult?> QueryCoreA(string sql, bool async)
    {
        // ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
        if (RemoteSourceRewrite && AnnouncedClientType == 2) sql = RemoteSource.Rewrite(sql)!;   // #107
        var q = Encoding.UTF8.GetBytes(sql);
        var msg = new byte[q.Length + 6];
        msg[0] = (byte)'P';
        msg[1] = msg[2] = msg[3] = msg[4] = 0xFF;
        q.CopyTo(msg, 5);
        // Set before the write: a part of a failed write can reach the server.
        LastSent = true;
        await WriteFlushA(msg, async).ConfigureAwait(false);

        NpsResult? res = null;      // the result set of the current statement
        NpsResult? lastSet = null;  // the return value: the last result set
        LastUpdateCount = -1;
        LastNotices.Clear();
        _noticeChars = 0;
        LastResults.Clear();
        LastTags.Clear();
        LastIgnoredCommits.Clear();
        _stmtCommitIgnored = null;
        SawAbortState = false;
        _extRefused = null; // a refusal belongs to one statement only
        _extLoadFailed = false;
        _parserAbort = false;
        _dbos = null; // descriptor is per-statement
        _charDecodeError = null; // #949: one answer only
        _createdUnload = null;   // #862: one statement only
        Stream? unloadFile = null;
        try
        {
            while (true)
            {
                byte r = await ReadByteA(async).ConfigureAwait(false);
                IdleRestart();
                await ReadNA(4, async).ConfigureAwait(false); // 4-byte marker follows every control byte
                switch ((char)r)
                {
                    case 'Z': // ReadyForQuery: length (always 0) + empty body
                        await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        // A result set with no 'C' tag still belongs to the caller.
                        if (res is not null) LastResults.Add(new NpsStatementResult(res, -1, ""));
                        AfterZHook?.Invoke();
                        // #1016 (late-cancel rule, as #1025): the answer is
                        // complete. Set the mark under _runLock, so that
                        // CancelRunning sends no cancel from now on: a cancel
                        // after 'Z' reaches an idle session and can abort its
                        // open transaction. 9.10.1 rule 3: a held cancel is void.
                        lock (_runLock) { _inStep = true; ClearHeld(); }
                        AfterInStepHook?.Invoke();
                        // #949: a CHAR or VARCHAR value that the selected
                        // encoding cannot decode. The stream is in step and
                        // the server statement did not fail, so the
                        // connection and the transaction go on.
                        if (_charDecodeError is not null)
                        {
                            string why = _charDecodeError;
                            _charDecodeError = null;
                            if (_extRefused is not null) { why += "; the driver also refused: " + _extRefused; _extRefused = null; }
                            LastRefusedInStep = true;
                            // #995: a client-side read error only; the server
                            // statement did not fail.
                            throw new SmartWireException(why, "22021") { DecodeOnly = true };
                        }
                        // Batch B2: a parser abort with no server error. The
                        // stream is in step; the statement did not complete.
                        if (_parserAbort && _extRefused is null)
                        {
                            _parserAbort = false;
                            throw new SmartWireException("external table: cancelled by server (parser abort)");
                        }
                        // GH #5: the server is ready again, so the connection is
                        // back in sync and a recorded containment refusal can now
                        // be surfaced as this statement's failure.
                        if (_extRefused is not null)
                        {
                            string why = _extRefused;
                            _extRefused = null;
                            // #155: a client-side refusal with the stream in
                            // step; the server statement did not fail.
                            LastRefusedInStep = true;
                            throw new SmartWireException(why);
                        }
                        return lastSet;
                    case 'I':
                        // EmptyQueryResponse. Measured on NPS 7.2 and 11.2
                        // (#155): 'I' + marker + int32 length 1 + NUL, then
                        // 'Z'. Read the body and go on to 'Z'. A return here
                        // left 'Z' in the stream, so every later statement
                        // read the answer of the statement before it.
                        await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        break;
                    case 'T': // row descriptor
                    {
                        var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        // A 'T' with no 'C' before it: keep the earlier set.
                        if (res is not null) LastResults.Add(new NpsStatementResult(res, -1, ""));
                        res = lastSet = Malformed("'T' row descriptor", () =>
                        {
                            var p = new Cursor(body);
                            int n = p.I16();
                            if (n < 0) throw new ArgumentException($"{n} columns");
                            var t = new NpsResult();
                            for (int i = 0; i < n; i++)
                            {
                                string name = p.CStr();
                                int oid = p.I32();
                                p.I16(); p.I32(); p.U8(); // typlen, atttypmod, format
                                t.Columns.Add(new NpsColumn(name, oid));
                            }
                            return t;
                        });
                        if (async && _sink is RowStream rsT) await rsT.RoomAsync().ConfigureAwait(false);
                        _sink?.Set(res);
                        break;
                    }
                    case 'D': // PG-style row: null bitmap (MSB first) + len-prefixed values
                    {
                        var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        if (res is null) throw new SmartWireException("'D' before 'T'");
                        int n = res.Columns.Count;
                        var cur = res;
                        Func<string?[]> decode = () => Malformed("'D' data row", () =>
                        {
                            var p = new Cursor(body);
                            var bm = p.Take((n + 7) / 8);
                            var row = new string?[n];
                            for (int i = 0; i < n; i++)
                            {
                                bool present = ((bm[i / 8] >> (7 - i % 8)) & 1) != 0;
                                if (!present) { row[i] = null; continue; }
                                int inclLen = p.I32(); // includes its own 4 bytes
                                // On our UTF-8 session every 'D'-format value is UTF-8.
                                // #995: strict, so invalid bytes are an error, never U+FFFD.
                                // #1063: a JSON, JSONB or JSONPATH value comes in
                                // LATIN9 or UTF-8 on this path too.
                                row[i] = cur.Columns[i].Oid is OidJson or OidJsonb or OidJsonpath
                                    ? CharVarchar.DecodeJson(JsonEncoding, p.Take(inclLen - 4), i)
                                    : CharVarchar.Utf8(p.Take(inclLen - 4), i, "a text-format");
                                if (cur.Columns[i].Oid is 2568 or 2552) row[i] = BinaryText(row[i]!);
                            }
                            return row;
                        });
                        // #995: after a decode error, read the rest of the
                        // answer; a buffered answer keeps no more rows of it
                        // (as for 'Y'). A streaming reader gets them all: it
                        // throws at the refused row, and a caller that skips
                        // that set with NextResult must get the next sets whole.
                        if (_charDecodeError is not null && _sink is null) break;
                        // #1016: an async reader waits for room without a thread.
                        if (async && _sink is RowStream rsD) await rsD.RoomAsync().ConfigureAwait(false);
                        try
                        {
                            // #816: a streaming reader takes the row; else keep it.
                            if (_sink is { } sk) sk.Row(decode); else res.Rows.Add(decode());
                        }
                        catch (CharDecodeException ce) { DecodeFailed(ce, res); }
                        break;
                    }
                    case 'X': // dbos tuple descriptor (real-table scans)
                    {
                        var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        _dbos = Malformed("'X' dbos descriptor", () => DbosDesc.Parse(body, CharVarcharEncoding, JsonEncoding));
                        break;
                    }
                    case 'Y': // dbos data tuple
                    {
                        var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        if (res is null) throw new SmartWireException("'Y' before 'T'");
                        if (_dbos is null) throw new SmartWireException("'Y' before 'X'");
                        var desc = _dbos;
                        int cols = res.Columns.Count;
                        Func<string?[]> decodeY = () => Malformed("'Y' dbos tuple", () => desc.DecodeTuple(body, cols));
                        // #949: after a decode error, read the rest of the
                        // answer; a buffered answer keeps no more rows of it.
                        // #995: a streaming reader gets them all (see 'D').
                        if (_charDecodeError is not null && _sink is null) break;
                        if (async && _sink is RowStream rsY) await rsY.RoomAsync().ConfigureAwait(false);
                        try
                        {
                            if (_sink is { } sk) sk.Row(decodeY); else res.Rows.Add(decodeY());
                        }
                        catch (CharDecodeException ce) { DecodeFailed(ce, res); }
                        break;
                    }
                    case 'C': // CommandComplete: tag like "INSERT 0 5"
                    {
                        // #155: 'C' ends one statement of the query text.
                        string tag = Encoding.UTF8.GetString(await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false)).TrimEnd('\0').Trim();
                        // #862: this statement completed; its unload file is a
                        // good result. An error of a later statement must not
                        // remove it.
                        _createdUnload = null;
                        ParseCommandTag(tag);
                        LastTags.Add(tag);
                        // #282: a "COMMIT ignored" notice of this statement
                        // turns its COMMIT tag into a rollback.
                        if (tag == "COMMIT" && _stmtCommitIgnored is not null)
                            LastIgnoredCommits.Add(_stmtCommitIgnored);
                        _stmtCommitIgnored = null;
                        if (tag == "*ABORT STATE*") SawAbortState = true;
                        LastResults.Add(new NpsStatementResult(res, LastUpdateCount, tag));
                        _sink?.Done(LastUpdateCount);
                        res = null;
                        break;
                    }
                    case 'E':
                    {
                        // Server error. Drain to ReadyForQuery BEFORE throwing
                        // or the connection desyncs one message per statement.
                        var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        string emsg = Encoding.UTF8.GetString(body).TrimEnd('\0').Trim();
                        _stmtCommitIgnored = null; // #282: the notice belongs to one statement
                        await DrainToReadyA(async).ConfigureAwait(false);
                        // #292: the answer to the EXTAB_SOCK_ERROR frame. The
                        // local reason leads, then the server text. The stream
                        // is in step, so the connection stays open.
                        if (_extLoadFailed && _extRefused is not null)
                        {
                            string local = _extRefused;
                            _extRefused = null;
                            _extLoadFailed = false;
                            throw new SmartWireException($"{local}; server: {emsg}", ErrorRules.SqlStateFor(emsg));
                        }
                        // #949: a decode error of this answer goes into this
                        // error; it must not fail the next statement.
                        if (_charDecodeError is not null)
                        {
                            emsg += "; the driver also refused: " + _charDecodeError;
                            _charDecodeError = null;
                        }
                        // #155: a containment refusal of this statement goes
                        // into this error; it must not fail the next statement.
                        if (_extRefused is not null)
                        {
                            emsg += "; the driver also refused: " + _extRefused;
                            _extRefused = null;
                        }
                        // 9.10.1: a cancel went out and this error is not its
                        // answer: the cancel can still come as a late 'E'.
                        lock (_runLock) if (_cancelSent && !IsCancelText(emsg)) _lateEPossible = true;
                        // #817: NPS sends no SQLSTATE; map the server text.
                        throw new SmartWireException(emsg, ErrorRules.SqlStateFor(emsg));
                    }
                    case 'N': // notice: kept, SHOW answers with one (#102)
                        AddNotice(await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false));
                        break;
                    case 'P': case 'L': // portal / log
                        await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
                        break;
                    // ---- external-table data channel (REMOTESOURCE 'jdbc') --
                    // #1016: these exchanges move data between the socket and
                    // a local file or FIFO with sync I/O, also in an async
                    // call (the thread waits during the transfer only).
                    case 'u':
                        unloadFile = ExtUnloadInit();
                        break;
                    case 'U':
                        if (unloadFile is null) throw new SmartWireException("'U' before 'u'");
                        ExtUnloadData(unloadFile);
                        unloadFile = null; // closed by the handler
                        break;
                    case 'l':
                        // Rule 19: after a cancel the driver serves no file.
                        if (_cancelSent) DrainFileRequest(); else ExtLoadFile();
                        break;
                    case 'x':
                        await ReadNA(4, async).ConfigureAwait(false);
                        // #292: after our EXTAB_SOCK_ERROR frame the server
                        // sends 'x', the log-file exchange 'e', 'E' and 'Z'.
                        // Batch B2 (PARSER ABORT, found live): the server also
                        // sends 'x' when the bad rows of a load reach
                        // MAXERRORS, then 'e', 'E' and 'Z'. The old code
                        // threw here, in the middle of the answer: the rest
                        // stayed in the socket, and a close then can restart
                        // NPS 7.2. Read on to 'Z' in every case: 'E' raises
                        // the server error, and the connection stays usable.
                        _parserAbort = true;
                        break;
                    case 'e':
                        ExtReceiveLogFile();
                        break;
                    default:
                        throw new SmartWireException($"unexpected message type 0x{r:x2}");
                }
            }
        }
        catch (Exception e) when (_createdUnload is not null)
        {
            // #862: the statement failed after the driver created the unload
            // file. Remove it, so a partial file never stays behind as a good
            // result and the retry is not refused by the #656 rule. The
            // original error stays the error; a failed removal is a warning.
            unloadFile?.Dispose();
            unloadFile = null;
            string? warn = RemoveCreatedUnload();
            if (warn is null) throw;
            Console.Error.WriteLine("smartwire: " + warn);
            SessionSettings.Debug?.Invoke("smartwire: " + warn);
            if (e is SmartWireException swe)
                throw new SmartWireException($"{swe.Message}; {warn}", swe.SqlState, swe);
            throw;
        }
        finally
        {
            unloadFile?.Dispose(); // never leak the handle on an error path
            _createdUnload = null;
        }
    }

    // ---- #862: remove the unload file of a failed statement ----------------

    /// <summary>The unload file that this statement created by an exclusive
    /// create: its name and its identity (device and inode, or the Windows
    /// volume serial and file index). Null for overwrite mode, a FIFO, a
    /// log/bad/stats file and a refused open.</summary>
    private (string Path, ulong Dev, ulong Ino)? _createdUnload;

    /// <summary>#862 tests: runs before the removal, so a test can swap the name.</summary>
    internal static Action<string>? ExtTestBeforeCleanup;

    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle h, byte[] info);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle h, int cls,
        ref byte info, uint size);
    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "unlinkat", SetLastError = true)]
    private static extern int SysUnlinkAt(int dirfd, string path, int flags);
    [System.Runtime.InteropServices.DllImport("libSystem.dylib", EntryPoint = "fstatat", SetLastError = true)]
    private static extern int MacFstatAt(int dirfd, string path, byte[] buf, int flags);
    [System.Runtime.InteropServices.DllImport("libSystem.dylib", EntryPoint = "fstatat$INODE64", SetLastError = true)]
    private static extern int MacFstatAt64(int dirfd, string path, byte[] buf, int flags);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    private static extern Microsoft.Win32.SafeHandles.SafeFileHandle WinOpenId(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);

    /// <summary>The identity of an open regular file, or null for any other type.</summary>
    private static (ulong Dev, ulong Ino)? HandleId(FileStream fs)
    {
        if (OperatingSystem.IsWindows()) return WinId(fs.SafeFileHandle);
        var st = SessionSettings.HandleStat(fs);
        return (st.Mode & S_IFMT) == S_IFREG ? (st.Dev, st.Ino) : null;
    }

    // BY_HANDLE_FILE_INFORMATION: attributes @0, volume serial @28,
    // file index high @44, low @48. A reparse point is never our file.
    private static (ulong Dev, ulong Ino)? WinId(Microsoft.Win32.SafeHandles.SafeFileHandle h)
    {
        var b = new byte[52];
        if (!GetFileInformationByHandle(h, b)) return null;
        if ((BitConverter.ToUInt32(b, 0) & (0x400 | 0x10)) != 0) return null;   // reparse point or directory
        return (BitConverter.ToUInt32(b, 28), ((ulong)BitConverter.ToUInt32(b, 44) << 32) | BitConverter.ToUInt32(b, 48));
    }

    /// <summary>#862: record the file that an exclusive unload open created.</summary>
    private void RecordCreatedUnload(string path, Stream f)
    {
        if (f is not FileStream fs) return;
        try
        {
            if (HandleId(fs) is { } id) _createdUnload = (path, id.Dev, id.Ino);
        }
        catch (Exception e)
        {
            // No identity: the driver cannot prove later that the name is its
            // own file, so it never removes it. Say so; do not fail the unload.
            Console.Error.WriteLine($"smartwire: WARNING: cannot read the identity of \"{path}\"; a failed unload will not remove it (GH #862): {e.Message}");
        }
    }

    /// <summary>#862: remove the created unload file when the name still
    /// points at it. Returns null on success, else the warning text.
    /// POSIX: the parent directory is opened once; the check (fstatat or
    /// statx with no link follow) and unlinkat both run relative to that
    /// descriptor, so a swap of a parent directory cannot redirect them.
    /// Windows: the name is opened with no reparse follow, the file id is
    /// checked on that handle, and the delete goes by the same handle.
    /// Limit: on POSIX a rename onto the same name in the same directory
    /// between fstatat and unlinkat is not detected; on Windows the delete
    /// happens when the last handle closes.</summary>
    private string? RemoveCreatedUnload()
    {
        var (path, dev, ino) = _createdUnload!.Value;
        _createdUnload = null;
        string mismatch = $"WARNING: the unload file \"{path}\" was not removed: the name no longer points at the file that the driver created (GH #862)";
        try
        {
            ExtTestBeforeCleanup?.Invoke(path);
            if (OperatingSystem.IsWindows())
            {
                // DELETE access, share all, OPEN_EXISTING,
                // FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS.
                using var h = WinOpenId(path, 0x10000, 0x7, IntPtr.Zero, 3, 0x00200000 | 0x02000000, IntPtr.Zero);
                if (h.IsInvalid) return mismatch;
                var id = WinId(h);
                if (id is null || id.Value.Dev != dev || id.Value.Ino != ino) return mismatch;
                byte del = 1;   // FILE_DISPOSITION_INFO { BOOLEAN DeleteFile }
                if (!SetFileInformationByHandle(h, 4 /* FileDispositionInfo */, ref del, 1))
                    return $"WARNING: the unload file \"{path}\" was not removed: Windows error {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()} (GH #862)";
                return null;
            }
            bool mac = OperatingSystem.IsMacOS();
            string full = Path.GetFullPath(path);
            string parent = Path.GetDirectoryName(full) ?? "/", name = Path.GetFileName(full);
            int cloexec = mac ? 0x1000000 : 0x80000;
            int dfd = SysOpen(parent, cloexec, 0);   // O_RDONLY
            if (dfd < 0)
                return $"WARNING: the unload file \"{path}\" was not removed: cannot open its directory, errno {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()} (GH #862)";
            try
            {
                var st = new byte[256];
                ulong d, i; int mode;
                if (mac)
                {
                    const int AT_SYMLINK_NOFOLLOW_MAC = 0x20;
                    int rc = System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture
                             == System.Runtime.InteropServices.Architecture.Arm64
                        ? MacFstatAt(dfd, name, st, AT_SYMLINK_NOFOLLOW_MAC) : MacFstatAt64(dfd, name, st, AT_SYMLINK_NOFOLLOW_MAC);
                    if (rc != 0) return mismatch;
                    // macOS struct stat (64-bit inodes): st_dev i32 @0, st_mode u16 @4, st_ino u64 @8.
                    d = BitConverter.ToUInt32(st, 0); i = BitConverter.ToUInt64(st, 8); mode = BitConverter.ToUInt16(st, 4);
                }
                else
                {
                    const int AT_SYMLINK_NOFOLLOW = 0x100;
                    if (SysStatx(dfd, name, AT_SYMLINK_NOFOLLOW, 0x7FF, st) != 0) return mismatch;
                    // The same encoding as SessionSettings.LinuxStat (HandleStat).
                    d = ((ulong)BitConverter.ToUInt32(st, 136) << 32) | BitConverter.ToUInt32(st, 140);
                    i = BitConverter.ToUInt64(st, 32); mode = BitConverter.ToUInt16(st, 28);
                }
                if ((mode & S_IFMT) != S_IFREG || d != dev || i != ino) return mismatch;
                if (SysUnlinkAt(dfd, name, 0) != 0)
                    return $"WARNING: the unload file \"{path}\" was not removed: errno {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()} (GH #862)";
                return null;
            }
            finally { SysClose(dfd); }
        }
        catch (Exception x)
        {
            return $"WARNING: the unload file \"{path}\" was not removed: {x.Message} (GH #862)";
        }
    }

    /// <summary>#949, #995: record a value that the decoder refused. The
    /// statement fails at 'Z', after the answer is read to its end. A
    /// streaming reader gets a mark at the place of the row: the caller
    /// sees the error only when Read() comes to that row, so a reader that
    /// is closed before it does not throw for a row that it never read.</summary>
    private void DecodeFailed(CharDecodeException ce, NpsResult res)
    {
        string col = ce.Column < res.Columns.Count
            ? $"{ce.Column + 1} ({res.Columns[ce.Column].Name})" : $"{ce.Column + 1}";
        // The first refused value names the error.
        _charDecodeError ??= $"column {col}: {ce.Message}";
        _sink?.RowFailed();
    }

    /// <summary>#52: run a decoder over a server-supplied body. An offset,
    /// length or count that points outside the body is a malformed message,
    /// reported as SmartWireException, never IndexOutOfRange/Overflow.</summary>
    private static TR Malformed<TR>(string what, Func<TR> decode)
    {
        try { return decode(); }
        catch (Exception e) when (e is IndexOutOfRangeException or ArgumentException
                                  or OverflowException or OutOfMemoryException)
        {
            throw new SmartWireException($"malformed server message: {what}: {e.Message}", e);
        }
    }

    /// <summary>After a server error: consume the stream up to ReadyForQuery
    /// so the connection stays usable for the next statement.</summary>
    private async ValueTask DrainToReadyA(bool async)
    {
        while (true)
        {
            byte r = await ReadByteA(async).ConfigureAwait(false);
            IdleRestart();
            await ReadNA(4, async).ConfigureAwait(false);
            // DRAIN TYPES (contract 7.5 rules 14 and 16): 'x', 'e' and 'l' have
            // their own layouts, not a length body. Read as a length body,
            // the 4-byte field of 'x' or the directory length of 'e' would
            // put the drain out of step, and a close then can restart NPS 7.2 (#188).
            if (r == 'x') { await ReadNA(4, async).ConfigureAwait(false); continue; }
            if (r == 'e') { DrainLogFrame(); continue; }
            if (r == 'l') { DrainFileRequest(); continue; }
            // Every message here has a length, 'I' too (#155, measured).
            var body = await ReadNA(await ReadI32A(async).ConfigureAwait(false), async).ConfigureAwait(false);
            if (r == 'N') AddNotice(body); // #155: keep a notice after the error
            if (r == 'Z') { lock (_runLock) { _inStep = true; ClearHeld(); } return; } // #1016, 9.10.1: no cancel after 'Z'
        }
    }

    /// <summary>An 'e' frame in a drain: read the whole log exchange and
    /// write it nowhere. The statement already failed or was cancelled.</summary>
    private void DrainLogFrame()
    {
        ReadN(ReadI32());
        ReadCString("external table log");
        ReadI32();
        while (true)
        {
            int n = ReadI32();
            if (n == 0) break;
            ReadN(n);
        }
    }

    /// <summary>LATE FILE REQUEST (contract 7.5 rule 19): the server asks for
    /// a file after the statement failed or was cancelled. Answer with the
    /// error frame, never with data, and read on to 'Z'.</summary>
    private void DrainFileRequest()
    {
        ReadN(4); // fixed pad
        ReadCString("external table load");
        ReadN(4); // host version
        _s.Write(I32(1)); // client version = 1
        _s.Flush();
        ReadN(4); // format
        ReadI32(); // block size
        _s.Write(ExtErrorFrame);
        _s.Flush();
    }

    private void ParseCommandTag(string tag)
    {
        // Tags look like "INSERT <oid> <rows>", "UPDATE <rows>", "DELETE <rows>".
        var parts = tag.TrimEnd('\0').Split(' ', StringSplitOptions.RemoveEmptyEntries);
        LastUpdateCount = -1;
        if (parts.Length >= 3 && parts[0] == "INSERT" && long.TryParse(parts[2], out var ins))
            LastUpdateCount = ins;
        else if (parts.Length >= 2 && (parts[0] == "UPDATE" || parts[0] == "DELETE")
                 && long.TryParse(parts[1], out var upd))
            LastUpdateCount = upd;
    }

    // ---- external tables ----------------------------------------------------
    // The appliance streams table data over THIS socket; the client
    // reads/writes the local file named in the SQL's DATAOBJECT clause.

    /// <summary>
    /// GH #5: optional allowlist for external-table local file paths. Null (the
    /// default) leaves behaviour unchanged.
    /// </summary>
    /// <remarks>
    /// Honest threat model: the path arrives in the appliance's external-table
    /// handshake, echoed from the caller's own DATAOBJECT clause, so under the
    /// normal trust model it is not attacker-controlled and this is NOT a live
    /// vulnerability. It is defence-in-depth against a COMPROMISED OR SPOOFED
    /// appliance — a real scenario precisely because certificate verification is
    /// off by default, which lets a man-in-the-middle choose these paths.
    /// </remarks>
    public string? LocalDataDir { get; set; }

    /// <summary>
    /// #42: the caller requires Kerberos (connection string <c>Kerberos=true</c>).
    /// Set before <see cref="Connect"/>. With it, a bare AUTH_OK that did not
    /// follow a completed mutual Kerberos exchange is refused, also for callers
    /// that rely on the ambient ticket cache and give no KerberosUsername.
    /// </summary>
    public bool RequireKerberos { get; set; }

    /// <summary>#107: see RemoteSource. Default true.</summary>
    public bool RemoteSourceRewrite { get; set; } = true;

    /// <summary>
    /// A containment refusal recorded mid-statement. It cannot be thrown where it
    /// happens: the external-table channel is mid-conversation, and abandoning it
    /// leaves the connection one message out of phase for every later statement —
    /// the same desync trap as surfacing a server 'E' without draining to 'Z'.
    /// So the refusal is recorded, the protocol carried to its normal end with the
    /// data discarded, and the statement failed once the server is ready again.
    /// </summary>
    private string? _extRefused;

    private void ExtRefuse(string message)
    {
        _extRefused ??= message;   // keep the FIRST reason
    }

    // ---- batch B2: the file guard of the bulk load ---------------------------

    /// <summary>CATALOG-AND-LOAD.md section 7: during a load statement of the
    /// load helper, the server may read ONLY the helper's own file, and may
    /// write its log files only into the private work directory of that
    /// file. Any other file and any unload is refused, and the statement
    /// fails after 'Z'. Null when no load runs.</summary>
    private string? _loadFile, _loadDir;
    private bool _loadServed;

    /// <summary>Start the guard for one load statement. <paramref name="file"/>
    /// is the full path that the INSERT names.</summary>
    internal void LoadExpect(string file)
    {
        _loadFile = file;
        _loadDir = Path.GetDirectoryName(file);
        _loadServed = false;
    }

    /// <summary>End the guard. True when the server read the helper's file
    /// to its end (the driver sent DONE).</summary>
    internal bool LoadExpectEnd()
    {
        bool served = _loadServed;
        _loadFile = _loadDir = null;
        _loadServed = false;
        return served;
    }

    /// <summary>Windows: the path without a \\?\ or \\?\UNC\ prefix. A
    /// prefixed path skips the normalisation of GetFullPath ('..' stays), and
    /// the server cannot read such a path in SQL text.</summary>
    internal static string NoVerbatim(string path) =>
        path.StartsWith(@"\\?\UNC\", StringComparison.Ordinal) ? @"\\" + path[8..]
        : path.StartsWith(@"\\?\", StringComparison.Ordinal) ? path[4..]
        : path;

    /// <summary>WINDOWS CONTAINMENT: strip the prefix, resolve, strip again.</summary>
    internal static string NormalFullPath(string path) => NoVerbatim(Path.GetFullPath(NoVerbatim(path)));

    /// <summary>The full form of a path that the server names, for the
    /// guard's comparison; null when the path cannot be resolved.</summary>
    private static string? FullOrNull(string path)
    {
        try { return NormalFullPath(path); }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException or System.Security.SecurityException) { return null; }
    }

    /// <summary>
    /// Resolve a server-supplied external-table path and confirm it stays inside
    /// LocalDataDir. Returns null when the path is refused.
    /// </summary>
    /// <remarks>
    /// Compares CANONICAL paths. A string-prefix test is worthless: it passes
    /// "..", an absolute path, a symlink pointing out, and a sibling directory
    /// that merely shares the prefix ("/allowedevil" vs "/allowed"). The path
    /// often does not exist yet (an unload creates it), so the DIRECTORY is
    /// canonicalised and the file name re-attached.
    /// </remarks>
    /// <summary>Test seam: the containment check of a server path; the
    /// resolved path, or null with the refusal in <paramref name="refused"/>.</summary>
    internal string? CheckExtPathForTest(string candidate, out string? refused)
    {
        _extRefused = null;
        string? r = CheckedExtTabPath(candidate);
        refused = _extRefused;
        _extRefused = null;
        return refused is null ? r : null;
    }

    private string? CheckedExtTabPath(string candidate)
    {
        if (LocalDataDir is null) return candidate;   // unset: unchanged

        // WINDOWS CONTAINMENT (review of #1126): GetFullPath does not remove
        // '..' from a \\?\ path, so "\\?\C:\root\..\x" stayed "inside" a root
        // given as "\\?\C:\root". Every path is checked in its normalised
        // form only: the prefix goes before the resolve and again after it.
        candidate = NoVerbatim(candidate);
        string root;
        try { root = NormalFullPath(LocalDataDir); }
        catch (Exception e)
        {
            ExtRefuse($"external-table containment: LocalDataDir \"{LocalDataDir}\" cannot be resolved: {e.Message}");
            return null;
        }
        // Resolve symlinks where the framework can, so a link out of the
        // allowlist cannot smuggle a path past a purely lexical comparison.
        try { root = Path.TrimEndingDirectorySeparator(NoVerbatim(new DirectoryInfo(root).ResolveLinkTarget(true)?.FullName ?? root)); }
        catch { /* not a link, or unresolvable: use the lexical form */ }

        // #466: a relative name resolves against LocalDataDir, not the process
        // working directory. All drivers use the same rule.
        if (!Path.IsPathRooted(candidate)) candidate = Path.Combine(root, candidate);
        string resolved;
        try
        {
            string? dir = Path.GetDirectoryName(candidate);
            string name = Path.GetFileName(candidate);
            if (string.IsNullOrEmpty(name) || name == "." || name == "..")
            {
                ExtRefuse($"external-table path refused: the server asked for \"{candidate}\", "
                        + "whose final component is not a file name");
                return null;
            }
            string dirFull = NormalFullPath(string.IsNullOrEmpty(dir) ? "." : dir);
            try { dirFull = NoVerbatim(new DirectoryInfo(dirFull).ResolveLinkTarget(true)?.FullName ?? dirFull); }
            catch { /* not a link */ }
            resolved = Path.Combine(dirFull, name);
        }
        catch (Exception e)
        {
            ExtRefuse($"external-table path refused: the server asked for \"{candidate}\", "
                    + $"which cannot be resolved: {e.Message}");
            return null;
        }

        // TrimEndingDirectorySeparator keeps a bare root ("/"), so add the
        // separator only when it is not already there: "/" must not become "//".
        string trimmed = Path.TrimEndingDirectorySeparator(root);
        string rootPrefix = Path.EndsInDirectorySeparator(trimmed) ? trimmed : trimmed + Path.DirectorySeparatorChar;
        if (resolved != Path.TrimEndingDirectorySeparator(root) && !resolved.StartsWith(rootPrefix, StringComparison.Ordinal))
        {
            ExtRefuse($"external-table path refused: the server asked for \"{candidate}\", which "
                    + $"resolves to \"{resolved}\", outside the configured LocalDataDir "
                    + $"\"{root}\". This is the GH #5 containment check; it fires when an "
                    + "appliance (or something impersonating one) names a path outside the allowlist.");
            return null;
        }
        _extRoot = Path.TrimEndingDirectorySeparator(root);
        return resolved;
    }

    // ---- #51: open the final component without following a link -----------

    /// <summary>The canonical LocalDataDir of the last containment check.</summary>
    private string _extRoot = "";

    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern int SysOpen(string path, int flags, int mode);

    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "openat", SetLastError = true)]
    private static extern int SysOpenAt(int dirfd, string path, int flags, int mode);

    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "close", SetLastError = true)]
    private static extern int SysClose(int fd);

    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "fcntl", SetLastError = true)]
    private static extern int SysFcntl(int fd, int cmd, int arg);

    /// <summary>#656 review: O_NONBLOCK on the Linux architectures that .NET
    /// supports. A write open of a FIFO with no reader then fails with ENXIO
    /// instead of a wait without end.</summary>
    private const int O_NONBLOCK = 0x800, ENXIO = 6;

    /// <summary>#859 review: open(2) is variadic. On Apple arm64 the mode
    /// argument goes on the stack, not in a register. Six dummy register
    /// arguments fill x2-x7, so the mode lands in the first stack slot.</summary>
    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "open", SetLastError = true)]
    private static extern int MacArm64Open(string path, int flags, long r2, long r3, long r4, long r5, long r6, long r7, long mode);

    // Runtime dependency: SystemNative_FcntlSetIsNonBlocking is an export of
    // libSystem.Native, the native shim that ships with every .NET runtime
    // (System.Net.Sockets and System.IO.Pipes use it). It is not a public
    // API. If a future runtime drops it, the call throws EntryPointNotFound,
    // the unload open fails with that error, and nothing is written.
    [System.Runtime.InteropServices.DllImport("libSystem.Native", EntryPoint = "SystemNative_FcntlSetIsNonBlocking", SetLastError = true)]
    private static extern int SysNativeSetNonBlocking(IntPtr fd, int isNonBlocking);

    /// <summary>#859 review: O_NONBLOCK of the platform. macOS uses 0x4, not
    /// the Linux 0x800. A wrong value leaves the descriptor non-blocking, and a
    /// FIFO write larger than the pipe buffer then fails with EAGAIN.</summary>
    internal static int PlatformNonBlock => OperatingSystem.IsMacOS() ? 0x4 : O_NONBLOCK;

    /// <summary>#656 review: put a descriptor back in blocking mode after the
    /// non-blocking open, so the writes to a FIFO wait for the reader.</summary>
    private static void ClearNonBlock(int fd)
    {
        if (OperatingSystem.IsMacOS())
        {
            // #859 review: fcntl is variadic. On Apple arm64 a variadic
            // argument goes on the stack, so a P/Invoke fcntl(int, int, int)
            // passes garbage as the F_SETFL flags. The .NET runtime's own
            // native shim sets the flag with a fixed signature.
            if (SysNativeSetNonBlocking((IntPtr)fd, 0) != 0)
                throw new IOException($"cannot clear O_NONBLOCK: errno {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()}");
            return;
        }
        int fl = SysFcntl(fd, 3 /* F_GETFL */, 0);
        if (fl < 0 || SysFcntl(fd, 4 /* F_SETFL */, fl & ~PlatformNonBlock) < 0)
            throw new IOException($"cannot clear O_NONBLOCK: errno {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()}");
    }

    /// <summary>#859: true runs the Linux descriptor path. A Linux test sets
    /// ForcePortableOpen to run the off-Linux path on a Linux host.</summary>
    internal static bool ForcePortableOpen;
    private static bool UseLinuxOpen => OperatingSystem.IsLinux() && !ForcePortableOpen;

    /// <summary>#859 tests: runs just before the off-Linux write open, so a
    /// test can put a link at the name in the race window.</summary>
    internal static Action<string>? ExtTestBeforeOpen;

    [System.Runtime.InteropServices.DllImport("libSystem.dylib", EntryPoint = "fstat", SetLastError = true)]
    private static extern int MacFstat(int fd, byte[] buf);
    [System.Runtime.InteropServices.DllImport("libSystem.dylib", EntryPoint = "fstat$INODE64", SetLastError = true)]
    private static extern int MacFstat64(int fd, byte[] buf);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint GetFileType(Microsoft.Win32.SafeHandles.SafeFileHandle h);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    private static extern Microsoft.Win32.SafeHandles.SafeFileHandle WinCreateFile(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandleEx(Microsoft.Win32.SafeHandles.SafeFileHandle h, int cls,
        byte[] info, uint size);

    /// <summary>#859 review (Windows): open with FILE_FLAG_OPEN_REPARSE_POINT,
    /// so a symlink or junction made after the IsLink check is opened itself,
    /// not followed. A handle with the reparse attribute is then refused.</summary>
    private static FileStream? WindowsOpenWrite(string path, bool exclusive, out string? refused)
    {
        refused = null;
        const uint GENERIC_WRITE = 0x40000000, FILE_SHARE_READ = 0x1, CREATE_NEW = 1, OPEN_ALWAYS = 4;
        const uint FILE_ATTRIBUTE_NORMAL = 0x80, FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        var h = WinCreateFile(path, GENERIC_WRITE, FILE_SHARE_READ, IntPtr.Zero,
            exclusive ? CREATE_NEW : OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, IntPtr.Zero);
        if (h.IsInvalid)
        {
            int err = System.Runtime.InteropServices.Marshal.GetLastPInvokeError();
            h.Dispose();
            if (err is 80 or 183 && exclusive) { refused = ExistsRefusal(path); return null; }  // FILE_EXISTS, ALREADY_EXISTS
            if (err == 5) throw new UnauthorizedAccessException($"Access to the path '{path}' is denied.");
            throw new IOException($"cannot open '{path}': Windows error {err}");
        }
        // FILE_ATTRIBUTE_TAG_INFO: FileAttributes u32, ReparseTag u32 (class 9).
        var info = new byte[8];
        bool ok = GetFileInformationByHandleEx(h, 9, info, 8);
        uint attrs = BitConverter.ToUInt32(info, 0);
        if (!ok || (attrs & 0x400 /* REPARSE_POINT */) != 0 || GetFileType(h) != 1 /* FILE_TYPE_DISK */)
        {
            h.Dispose();
            refused = !ok ? $"cannot check the opened file \"{path}\" (GH #859)"
                    : (attrs & 0x400) != 0 ? $"\"{path}\" is a symbolic link or junction; the driver does not follow a link for a write (GH #859)"
                    : $"\"{path}\" is not a regular file or a FIFO (GH #859)";
            return null;
        }
        return new FileStream(h, FileAccess.Write);
    }

    /// <summary>
    /// #859: the write open off Linux. It replaces a FileStream open by name
    /// on a pool thread with a 10 s deadline. That open followed a link that
    /// appeared after the IsLink check, accepted a device, and left one pool
    /// thread blocked for each FIFO with no reader.
    /// macOS (and Linux under the test flag): open(2) with O_NOFOLLOW and
    /// O_NONBLOCK, so a link is refused in the kernel and a FIFO with no
    /// reader fails at once with ENXIO. No thread waits. Then fstat on the
    /// OPENED descriptor must give a regular file or a FIFO.
    /// Windows: no FIFO at a file path, so the open does not block. CreateFileW
    /// with FILE_FLAG_OPEN_REPARSE_POINT does not follow a link; the opened
    /// handle must have no reparse attribute and be a disk file.
    /// macOS has no Linux-style FIFO check by name (IsFifo), so an existing
    /// FIFO under the default (exclusive) unload is refused as an existing
    /// file; with UnloadOverwrite=true a FIFO with a reader still works.
    /// Other platforms: refused, because the driver cannot check them.
    /// The caller truncates only after this check.
    /// </summary>
    internal static FileStream? PortableOpenWrite(string path, bool exclusive, out string? refused)
    {
        refused = null;
        ExtTestBeforeOpen?.Invoke(path);
        if (OperatingSystem.IsWindows()) return WindowsOpenWrite(path, exclusive, out refused);
        bool mac = OperatingSystem.IsMacOS(), linux = OperatingSystem.IsLinux();
        if (!mac && !linux)
            throw new SmartWireException(
                $"LocalDataDir: no safe external-table write open is known for {System.Runtime.InteropServices.RuntimeInformation.OSDescription} (GH #859)");
        // macOS: O_WRONLY 0x1, O_NONBLOCK 0x4, O_NOFOLLOW 0x100, O_CREAT 0x200,
        // O_EXCL 0x800, O_CLOEXEC 0x1000000; ELOOP is 62. ENXIO, EEXIST and
        // F_GETFL/F_SETFL have the same values as on Linux.
        int flags = mac ? 0x1 | 0x4 | 0x100 | 0x200 | 0x1000000 | (exclusive ? 0x800 : 0)
                        : LinuxFlags(true, exclusive);
        int eloop = mac ? 62 : ELOOP;
        int fd = mac && System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture
                        == System.Runtime.InteropServices.Architecture.Arm64
            ? MacArm64Open(path, flags, 0, 0, 0, 0, 0, 0, Convert.ToInt64("666", 8))
            : SysOpen(path, flags, Convert.ToInt32("666", 8));
        if (fd < 0)
        {
            int errno = System.Runtime.InteropServices.Marshal.GetLastPInvokeError();
            if (errno == eloop) { refused = $"\"{path}\" is a symbolic link; the driver does not follow a link for a write (GH #859)"; return null; }
            if (errno == ENXIO) { refused = NoReaderRefusal(path); return null; }
            if (errno == EEXIST && exclusive) { refused = ExistsRefusal(path); return null; }
            if (errno == 2) throw new FileNotFoundException($"Could not find file '{path}'.", path);
            if (errno == 13) throw new UnauthorizedAccessException($"Access to the path '{path}' is denied.");
            throw new IOException($"cannot open '{path}': errno {errno}");
        }
        int type;
        try
        {
            ClearNonBlock(fd);
            if (mac)
            {
                var st = new byte[256];
                int rc = System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture
                         == System.Runtime.InteropServices.Architecture.Arm64 ? MacFstat(fd, st) : MacFstat64(fd, st);
                // macOS struct stat (64-bit inodes): st_mode u16 at offset 4.
                type = rc == 0 ? BitConverter.ToUInt16(st, 4) & S_IFMT : 0;
            }
            else type = FdType(fd);
        }
        catch { SysClose(fd); throw; }
        if (type != S_IFREG && type != S_IFIFO)
        {
            // Never truncate or write a device; fail closed when fstat fails.
            SysClose(fd);
            refused = $"\"{path}\" is not a regular file or a FIFO (GH #859)";
            return null;
        }
        return new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle((IntPtr)fd, true), FileAccess.Write);
    }

    private static string NoReaderRefusal(string path) =>
        $"the unload file \"{path}\" is a FIFO with no reader; start the reader first (GH #656)";

    /// <summary>Tests: runs after the #122 walk opened the root, so a test can
    /// swap a directory in the race window.</summary>
    internal static Action? ExtTestAfterRoot;

    [System.Runtime.InteropServices.DllImport("libc", EntryPoint = "statx", SetLastError = true)]
    private static extern int SysStatx(int dirfd, string path, int flags, uint mask, byte[] buf);

    private const int ELOOP = 40, EEXIST = 17;
    private const ushort S_IFMT = 0xF000, S_IFREG = 0x8000, S_IFIFO = 0x1000;

    /// <summary>Linux open(2) flags. O_NOFOLLOW is 0x20000 on x86/x64 and
    /// 0x8000 on the asm-generic ABI (arm64); the other flags are shared.</summary>
    /// <summary>#656: the write flags with no O_CREAT, for the FIFO reopen.</summary>
    private static int LinuxReopenFlags() => LinuxFlags(true) & ~0x40;

    /// <summary>#656: the S_IFMT type of an open descriptor, or 0.</summary>
    private static int FdType(int fd)
    {
        var st = new byte[256];
        return SysStatx(fd, "", 0x1000 /* AT_EMPTY_PATH */, 0x1 /* STATX_TYPE */, st) == 0
            ? BitConverter.ToUInt16(st, 28) & S_IFMT : 0;
    }

    private static int LinuxFlags(bool write, bool exclusive = false)
    {
        // O_NOFOLLOW differs per Linux architecture. Map the known ones and
        // fail closed on any other: a wrong value would silently follow links.
        var arch = System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture;
        int noFollow = arch switch
        {
            System.Runtime.InteropServices.Architecture.X64
                or System.Runtime.InteropServices.Architecture.X86
                or System.Runtime.InteropServices.Architecture.S390x
                or System.Runtime.InteropServices.Architecture.LoongArch64 => 0x20000,
            System.Runtime.InteropServices.Architecture.Arm
                or System.Runtime.InteropServices.Architecture.Arm64
                or System.Runtime.InteropServices.Architecture.Ppc64le => 0x8000,
            _ => throw new SmartWireException(
                $"LocalDataDir: O_NOFOLLOW is not known for architecture {arch}; refusing the external-table file"),
        };
        const int O_WRONLY = 0x1, O_CREAT = 0x40, O_CLOEXEC = 0x80000;
        const int O_EXCL = 0x80;   // #656: create only, never open an existing file
        return (write ? O_WRONLY | O_CREAT | O_NONBLOCK : 0) | (write && exclusive ? O_EXCL : 0)
             | O_CLOEXEC | noFollow; // #466: no append; #656 review: no hang on a FIFO
    }

    /// <summary>
    /// #51: open a contained path (LocalDataDir is set) so that a link at the
    /// final component is refused, and check the OPENED file: a FIFO passes; a
    /// regular file must have link count 1, so a hard link to a file outside
    /// the root is refused. For a load (read) the opened file's real path must
    /// also stay inside the root. Returns the stream, or the refusal reason.
    /// </summary>
    /// <remarks>
    /// Linux: open(O_NOFOLLOW) closes the check/open race for the final
    /// component; statx(AT_EMPTY_PATH) on the descriptor gives the type and the
    /// link count; /proc/self/fd gives the real path. Other platforms: .NET
    /// has no public no-follow open or link count, so the final component is
    /// checked for a link (ReparsePoint/LinkTarget) before and after the open.
    /// That leaves a short race window and no hard-link check there.
    /// </remarks>
    private FileStream? OpenContained(string path, bool write, out string? refused, bool exclusive = false,
                                      bool allowFifo = true, bool fifoOnly = false)
    {
        refused = null;
        if (!UseLinuxOpen)
        {
            // (#122) No descriptor walk here: a write below a subdirectory of
            // the root would open by name and follow a directory swapped for a
            // symlink or junction. Refuse it; a file directly in the root and
            // every load (checked below) stay allowed.
            // Batch B2: the server log of a bulk load goes into the load's own
            // work directory, which the driver made directly in the root with
            // a random name. Without this exception the log of every load
            // with LocalDataDir was skipped on Windows and macOS, so the load
            // could not name its bad rows. A work directory that becomes a
            // link during the open is refused after it (the same check, and
            // the same short window, as for the final component below).
            bool loadWork = write && InLoadWorkDir(path);
            if (write && BelowSubdir(path) && !loadWork)
            {
                refused = "the file is below a subdirectory of LocalDataDir, and this platform has no "
                        + "safe descriptor walk for a write there; write the file directly in LocalDataDir (GH #122)";
                return null;
            }
            // #656: for an exclusive write a link is a name that exists.
            if (IsLink(path)) { refused = write && exclusive ? ExistsRefusal(path) : "the final component is a symbolic link"; return null; }
            if (write && exclusive && File.Exists(path))
            {
                if (!allowFifo || !IsFifo(path)) { refused = ExistsRefusal(path); return null; }
                exclusive = false;
            }
            FileStream? fs = write ? PortableOpenWrite(path, exclusive, out refused) : File.OpenRead(path);
            if (fs is null) return null;
            if (IsLink(path)) { fs.Dispose(); refused = "the final component became a symbolic link"; return null; }
            if (loadWork && !PlainDir(_loadDir!)) { fs.Dispose(); refused = "the work directory of the load became a link"; return null; }
            // #466: an unload replaces the file, truncated after the checks.
            if (write && fs.CanSeek) fs.SetLength(0);
            return fs;
        }

        string real = "";
        int fd = OpenBeneath(path, write, out refused, out int openErrno, exclusive, fifoOnly);
        if (refused is not null) return null;
        if (fd < 0)
        {
            int errno = openErrno;
            if (errno == ELOOP) { refused = "the final component is a symbolic link"; return null; }
            if (errno == ENXIO && write) { refused = NoReaderRefusal(path); return null; }
            if (errno == EEXIST && exclusive)
            {
                // #656: O_EXCL found a name. A FIFO still opens (a reader
                // waits on it); any other entry, a link included, is refused.
                if (allowFifo && IsFifo(path)) return OpenContained(path, write, out refused, exclusive: false, fifoOnly: true);
                refused = ExistsRefusal(path);
                return null;
            }
            if (errno == 2) throw new FileNotFoundException($"Could not find file '{path}'.", path);
            if (errno == 13) throw new UnauthorizedAccessException($"Access to the path '{path}' is denied.");
            throw new IOException($"cannot open '{path}': errno {errno}");
        }
        if (write) { try { ClearNonBlock(fd); } catch { SysClose(fd); throw; } }
        var handle = new Microsoft.Win32.SafeHandles.SafeFileHandle((IntPtr)fd, ownsHandle: true);
        try
        {
            var st = new byte[256];
            const int AT_EMPTY_PATH = 0x1000;
            const uint STATX_TYPE = 0x1, STATX_NLINK = 0x4;
            if (SysStatx(fd, "", AT_EMPTY_PATH, STATX_TYPE | STATX_NLINK, st) != 0)
                throw new IOException($"cannot stat '{path}': errno {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()}");
            uint nlink = BitConverter.ToUInt32(st, 16);
            ushort mode = BitConverter.ToUInt16(st, 28);
            bool fifo = (mode & S_IFMT) == S_IFIFO, regular = (mode & S_IFMT) == S_IFREG;
            if (fifoOnly && !fifo)
                refused = ExistsRefusal(path);   // #656: the reopen must find the FIFO
            else if (!fifo && !regular)
                refused = "the opened file is neither a regular file nor a FIFO";
            else if (regular && nlink != 1)
                refused = $"the opened file has {nlink} hard links (a hard link may point outside LocalDataDir)";
            else
            {
                // The real path of the OPENED descriptor, for loads and writes
                // alike: a parent directory swapped after the name check shows up
                // here (#51).
                real = new FileInfo($"/proc/self/fd/{fd}").LinkTarget ?? "";
                string rp = _extRoot.EndsWith('/') ? _extRoot : _extRoot + "/";
                if (real != _extRoot && !real.StartsWith(rp, StringComparison.Ordinal))
                    refused = $"the opened file resolves to \"{real}\", outside LocalDataDir \"{_extRoot}\"";
            }
            if (refused is not null)
            {
                handle.Dispose();
                // No cleanup by path: a delete by name after the check could
                // remove a file swapped in by someone else. A refused write open
                // can leave an empty file; nothing is written to it.
                return null;
            }
            var stream = new FileStream(handle, write ? FileAccess.Write : FileAccess.Read);
            // #466 (owner decision): an unload replaces the file. Append made a
            // repeated export duplicate the rows. The truncate comes after the
            // checks, so a refused file (a hard link) keeps its content.
            if (write && stream.CanSeek) stream.SetLength(0);
            return stream;
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    /// <summary>Batch B2: the path is directly in the work directory of the
    /// running load, and that directory is directly in the root. The path
    /// comes from CheckedExtTabPath with its directory links resolved, so a
    /// work directory that is a link already fails here.</summary>
    private bool InLoadWorkDir(string path)
    {
        if (_loadDir is not { } d) return false;
        string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
        return dir is not null && Path.TrimEndingDirectorySeparator(dir) == Path.TrimEndingDirectorySeparator(d)
            && Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(d)) is { } parent
            && Path.TrimEndingDirectorySeparator(parent) == Path.TrimEndingDirectorySeparator(_extRoot);
    }

    /// <summary>A directory that exists and is no link or reparse point.</summary>
    private static bool PlainDir(string dir)
    {
        var di = new DirectoryInfo(dir);
        return di.Exists && di.LinkTarget is null && (di.Attributes & FileAttributes.ReparsePoint) == 0;
    }

    /// <summary>(#122) True when the directory of path is not the canonical root.</summary>
    private bool BelowSubdir(string path)
    {
        string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
        return dir is null || Path.TrimEndingDirectorySeparator(dir) != Path.TrimEndingDirectorySeparator(_extRoot);
    }

    /// <summary>
    /// (#122) Linux: open path by a walk from a descriptor of the canonical
    /// root. Each directory is opened relative to its parent with O_NOFOLLOW
    /// and must be a directory; then the leaf is opened the same way. A
    /// directory swapped for a symlink after the name check fails here,
    /// before anything is created outside the root. Returns the descriptor,
    /// or -1 with err set to the errno, or -1 with refused set.
    /// </summary>
    private int OpenBeneath(string path, bool write, out string? refused, out int err, bool exclusive = false, bool fifoOnly = false)
    {
        refused = null;
        err = 0;
        string full = Path.GetFullPath(path);
        string dir = Path.GetDirectoryName(full) ?? "/";
        string rel = Path.GetRelativePath(_extRoot, dir);
        if (rel == ".." || rel.StartsWith("../", StringComparison.Ordinal) || Path.IsPathRooted(rel))
        {
            refused = $"\"{full}\" does not lie below LocalDataDir \"{_extRoot}\" (GH #122)";
            return -1;
        }
        int dirFlags = LinuxFlags(false);   // O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        int dfd = SysOpen(_extRoot, dirFlags, 0);
        if (dfd < 0) { err = System.Runtime.InteropServices.Marshal.GetLastPInvokeError(); return -1; }
        try
        {
            ExtTestAfterRoot?.Invoke();
            if (rel != ".")
            {
                foreach (string comp in rel.Split('/', StringSplitOptions.RemoveEmptyEntries))
                {
                    int next = SysOpenAt(dfd, comp, dirFlags, 0);
                    if (next < 0)
                    {
                        err = System.Runtime.InteropServices.Marshal.GetLastPInvokeError();
                        if (err == ELOOP || err == 20 /* ENOTDIR */)
                            refused = $"a directory on the path \"{full}\" is a symbolic link or no longer lies inside LocalDataDir (GH #122)";
                        return -1;
                    }
                    SysClose(dfd);
                    dfd = next;
                    var st = new byte[256];
                    const int AT_EMPTY_PATH = 0x1000;
                    const uint STATX_TYPE = 0x1;
                    if (SysStatx(dfd, "", AT_EMPTY_PATH, STATX_TYPE, st) != 0
                        || (BitConverter.ToUInt16(st, 28) & S_IFMT) != 0x4000 /* S_IFDIR */)
                    {
                        refused = $"a component of the path \"{full}\" is not a directory (GH #122)";
                        return -1;
                    }
                }
            }
            int leaf = SysOpenAt(dfd, Path.GetFileName(full), fifoOnly ? LinuxReopenFlags() : LinuxFlags(write, exclusive), Convert.ToInt32("666", 8));
            if (leaf < 0) err = System.Runtime.InteropServices.Marshal.GetLastPInvokeError();
            return leaf;
        }
        finally
        {
            SysClose(dfd);
        }
    }

    private static bool IsLink(string path)
    {
        var fi = new FileInfo(path);
        if (fi.LinkTarget is not null) return true;   // also a dangling link
        return fi.Exists && (fi.Attributes & FileAttributes.ReparsePoint) != 0;
    }

    /// <summary>#656: allow an unload to replace a client file that exists.
    /// The default (false) refuses the unload and keeps the file unchanged.</summary>
    public bool UnloadOverwrite { get; set; }

    /// <summary>#656: when the unload name is taken, write
    /// NAME.YYYYMMDD-HHMMSS (local time), then .2, .3. Off by default.
    /// UnloadOverwrite wins when both are set.</summary>
    public bool UnloadTimestamp { get; set; }

    /// <summary>The clock for UnloadTimestamp; a test can fix it.</summary>
    internal static Func<DateTime> ClockNow = () => DateTime.Now;

    /// <summary>#656: the refusal text for an unload file that exists.</summary>
    private const string ExistsMark = "exists already; the driver does not overwrite";

    private static string ExistsRefusal(string path) =>
        $"the unload file \"{path}\" exists already; the driver does not overwrite an existing file. "
        + "Remove the file, choose a new name, or set UnloadOverwrite=true or UnloadTimestamp=true in the connection string (GH #656)";

    /// <summary>#656: true when path names a FIFO (a link is not followed).
    /// Only Linux can tell; elsewhere an existing name is never a FIFO.</summary>
    private static bool IsFifo(string path)
    {
        if (!OperatingSystem.IsLinux()) return false;
        var st = new byte[256];
        const int AT_FDCWD = -100, AT_SYMLINK_NOFOLLOW = 0x100;
        const uint STATX_TYPE = 0x1;
        return SysStatx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW, STATX_TYPE, st) == 0
            && (BitConverter.ToUInt16(st, 28) & S_IFMT) == S_IFIFO;
    }

    /// <summary>Open an unload/log target. Unset LocalDataDir: unchanged. A
    /// #51 refusal records the reason and returns Stream.Null, so the bytes go
    /// nowhere and the statement fails at ReadyForQuery.
    /// #656: with exclusive set (an unload, UnloadOverwrite false), the file is
    /// created with CreateNew / O_EXCL. The server names the file, so a plain
    /// create could replace any client file the user can write.</summary>
    private Stream OpenExtWrite(string target, bool exclusive = false, bool allowFifo = true)
    {
        if (LocalDataDir is null)
        {
            if (exclusive)
            {
                try { return new FileStream(target, FileMode.CreateNew, FileAccess.Write); }
                catch (IOException) when (File.Exists(target) || IsLink(target))
                {
                    if (!allowFifo || !IsFifo(target))
                    {
                        ExtRefuse($"external-table path refused: {ExistsRefusal(target)}");
                        return Stream.Null;
                    }
                    // #656 review: reopen with no create, no truncate and no
                    // link follow; the OPENED handle must be the FIFO.
                    int ffd = SysOpen(target, LinuxReopenFlags(), 0);
                    if (ffd < 0 && System.Runtime.InteropServices.Marshal.GetLastPInvokeError() == ENXIO)
                    {
                        ExtRefuse($"external-table path refused: {NoReaderRefusal(target)}");
                        return Stream.Null;
                    }
                    if (ffd < 0 || FdType(ffd) != S_IFIFO)
                    {
                        if (ffd >= 0) SysClose(ffd);
                        ExtRefuse($"external-table path refused: {ExistsRefusal(target)}");
                        return Stream.Null;
                    }
                    ClearNonBlock(ffd);
                    return new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle((IntPtr)ffd, true), FileAccess.Write);
                }
            }
            // #466: an unload replaces the file (a FIFO is not truncated).
            // #656 (coordinator decision): never through a final symlink,
            // also with UnloadOverwrite=true. The option replaces the file
            // itself, never the target of a link.
            const string linkRefusal = "is a symbolic link; the driver does not follow a link for a write, also with UnloadOverwrite=true (GH #656)";
            if (IsLink(target))
            {
                ExtRefuse($"external-table path refused: \"{target}\" {linkRefusal}");
                return Stream.Null;
            }
            FileStream plain;
            if (UseLinuxOpen)
            {
                int fd = SysOpen(target, LinuxFlags(true), Convert.ToInt32("666", 8));   // O_NOFOLLOW closes the race
                if (fd < 0)
                {
                    int errno = System.Runtime.InteropServices.Marshal.GetLastPInvokeError();
                    if (errno == ELOOP)
                    {
                        ExtRefuse($"external-table path refused: \"{target}\" {linkRefusal}");
                        return Stream.Null;
                    }
                    if (errno == ENXIO)
                    {
                        ExtRefuse($"external-table path refused: {NoReaderRefusal(target)}");
                        return Stream.Null;
                    }
                    if (errno == 13) throw new UnauthorizedAccessException($"Access to the path '{target}' is denied.");
                    throw new IOException($"cannot open '{target}': errno {errno}");
                }
                ClearNonBlock(fd);
                int type = FdType(fd);
                if (type != S_IFREG && type != S_IFIFO)
                {
                    // #656 review: never truncate or write a device.
                    SysClose(fd);
                    ExtRefuse($"external-table path refused: \"{target}\" is not a regular file or a FIFO (GH #656)");
                    return Stream.Null;
                }
                plain = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle((IntPtr)fd, true), FileAccess.Write);
            }
            else
            {
                var opened = PortableOpenWrite(target, exclusive: false, out string? why0);
                if (opened is null)
                {
                    ExtRefuse($"external-table path refused: {why0}");
                    return Stream.Null;
                }
                plain = opened;
                if (IsLink(target))
                {
                    plain.Dispose();
                    ExtRefuse($"external-table path refused: \"{target}\" {linkRefusal}");
                    return Stream.Null;
                }
            }
            if (plain.CanSeek) plain.SetLength(0);
            return plain;
        }
        FileStream? fs;
        string? why;
        try { fs = OpenContained(target, write: true, out why, exclusive, allowFifo); }
        catch (Exception e) when (e is not IOException and not UnauthorizedAccessException)
        {
            why = $"the LocalDataDir check could not run: {e.GetType().Name}: {e.Message}";
            fs = null;
        }
        if (fs is not null) return fs;
        ExtRefuse($"external-table path refused: \"{target}\": {why} (#51 LocalDataDir check)");
        return Stream.Null;
    }

    /// <summary>'u' — unload init: preamble (ignored), reserved, path. Open
    /// the file for append and ack with 4 zero bytes.</summary>
    private Stream ExtUnloadInit()
    {
        ReadN(10);
        ReadN(16);
        int fnLen = ReadI32();
        // Path may arrive NUL-terminated with the NUL counted in the length —
        // strip it or the OS rejects the path.
        string path = Encoding.UTF8.GetString(ReadN(fnLen)).TrimEnd('\0').Trim();
        // Refused: keep speaking the protocol — ack and stream as usual — but send
        // the bytes nowhere, so nothing lands outside the allowlist. The statement
        // fails at 'Z'.
        // Stream.Null, not a temp file: a refusal must not leave litter on disk.
        string? target;
        if (_loadFile is not null)
        {
            // Batch B2: a load of the helper's own file writes no client
            // file. An unload that the server asks for in that statement gets
            // nothing written (Stream.Null), and the statement fails at 'Z'.
            ExtRefuse($"unload refused: the server asked to write \"{path}\" during a load from the driver's own temporary file; that statement writes no client file");
            target = null;
        }
        else target = CheckedExtTabPath(path);
        string? before = _extRefused;
        Stream f = target is null
            ? Stream.Null
            : OpenExtWrite(target, exclusive: !UnloadOverwrite);
        string? opened = target;
        if (target is not null && !UnloadOverwrite && UnloadTimestamp && before is null
            && _extRefused is not null && _extRefused.Contains(ExistsMark, StringComparison.Ordinal))
        {
            // #656 (owner decision): with UnloadTimestamp=true a taken name
            // gives NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, each opened
            // exclusively with no link follow (a FIFO name is taken).
            // UnloadOverwrite wins: this code runs only for an exclusive open.
            _extRefused = null;
            string stamped = $"{target}.{ClockNow().ToString("yyyyMMdd-HHmmss", System.Globalization.CultureInfo.InvariantCulture)}";
            const int MaxSuffix = 1000;
            for (int n = 1; n <= MaxSuffix; n++)
            {
                string candidate = n == 1 ? stamped : $"{stamped}.{n}";
                f = OpenExtWrite(candidate, exclusive: true, allowFifo: false);
                if (_extRefused is not null && _extRefused.Contains(ExistsMark, StringComparison.Ordinal))
                {
                    _extRefused = null;
                    if (n == MaxSuffix) ExtRefuse($"\"{stamped}\" and the names .2 to .{MaxSuffix} exist already (GH #656)");
                    continue;
                }
                if (_extRefused is null)
                {
                    opened = candidate;
                    string w = $"WARNING: the unload file \"{target}\" exists already; the driver wrote the rows to \"{candidate}\" (UnloadTimestamp, GH #656)";
                    Console.Error.WriteLine("smartwire: " + w);
                    SessionSettings.Debug?.Invoke("smartwire: " + w);
                    AddNotice(Encoding.UTF8.GetBytes(w));
                }
                break;
            }
        }
        // #862: only an exclusive create of a regular file is recorded (a
        // FIFO has no regular identity; overwrite mode did not create it).
        if (opened is not null && !UnloadOverwrite && _extRefused is null && before is null)
            RecordCreatedUnload(opened, f);
        _s.Write(new byte[] { 0, 0, 0, 0 });
        _s.Flush();
        return f;
    }

    /// <summary>'U' — unload data blocks until DONE; ERROR carries two
    /// u16-length-prefixed strings surfaced verbatim.</summary>
    private void ExtUnloadData(Stream f)
    {
        ReadN(4); // leading pad, per reference implementation
        try
        {
            while (true)
            {
                int status = ReadI32();
                if (status == EXTAB_SOCK_DATA)
                {
                    int n = ReadI32();
                    f.Write(ReadN(n));
                }
                else if (status == EXTAB_SOCK_DONE) return;
                else if (status == EXTAB_SOCK_ERROR)
                {
                    string emsg = ReadPrefixed16();
                    string eobj = ReadPrefixed16();
                    throw new SmartWireException($"external table unload failed: {emsg} ({eobj})");
                }
                else return; // unknown status ends the stream (reference behaviour)
            }
        }
        finally { f.Dispose(); }
    }

    private const int MaxBlockBytes = 64 << 20;
    private const int MaxNameBytes = 64 << 10;

    /// <summary>NUL-terminated name from the server, bounded (#52).</summary>
    private List<byte> ReadCString(string what)
    {
        var name = new List<byte>();
        for (byte b; (b = ReadByte()) != 0;)
        {
            if (name.Count >= MaxNameBytes)
                throw new SmartWireException($"{what}: file name longer than {MaxNameBytes} bytes");
            name.Add(b);
        }
        return name;
    }

    private string ReadPrefixed16()
    {
        var b = ReadN(2);
        int n = (b[0] << 8) | b[1];
        return Encoding.UTF8.GetString(ReadN(n));
    }

    /// <summary>'l' — load: stream the named client-side file up in
    /// DATA-framed blocks of the server's block size, then DONE.</summary>
    private void ExtLoadFile()
    {
        ReadN(4); // fixed pad
        var name = ReadCString("external table load");
        ReadN(4); // host version
        _s.Write(I32(1)); // client version = 1
        _s.Flush();
        ReadN(4); // format (unused)
        int blockSize = ReadI32();
        // #52: the server picks the block size; bound it before new byte[].
        if (blockSize <= 0 || blockSize > MaxBlockBytes)
            throw new SmartWireException($"external table load: server block size {blockSize} is out of range");
        string path = Encoding.UTF8.GetString(name.ToArray());
        if (_loadFile is { } expected && FullOrNull(path) != expected)
        {
            // Batch B2: the load helper wrote exactly one file for this
            // statement. Any other file that the server names is refused,
            // also when LocalDataDir is not set: a server must not read
            // other client files through the helper.
            ExtLoadRefused(path, $"the load helper sent the file \"{expected}\", and the server asked for \"{path}\"");
            return;
        }
        string? loadFrom = CheckedExtTabPath(path);
        if (loadFrom is null)
        {
            // Refused by LocalDataDir. Send ERROR, never DONE: DONE reads as an
            // empty file and an autocommit load would commit 0 rows (#51).
            ExtLoadRefused(path, _extRefused ?? "external-table path refused by LocalDataDir");
            return;
        }
        // A file that cannot be opened or read (#29) is answered with
        // EXTAB_SOCK_ERROR, never DONE (DONE reads as an empty file). The reply
        // loop then reads the server answer and keeps the connection (#292).
        FileStream file;
        try
        {
            if (LocalDataDir is null) file = File.OpenRead(loadFrom);
            else
            {
                // #51: a link or an escaping real path is answered with
                // EXTAB_SOCK_ERROR, never DONE, like an unreadable file.
                FileStream? opened;
                string? why;
                try { opened = OpenContained(loadFrom, write: false, out why); }
                catch (Exception e) when (e is not IOException and not UnauthorizedAccessException)
                {
                    // statx missing (musl < 1.2.5), ENOSYS (kernel < 4.11), no
                    // /proc, or an unknown architecture: the check cannot run,
                    // so refuse (fail closed) and keep the protocol in step.
                    ExtLoadRefused(path, $"the LocalDataDir check could not run: {e.GetType().Name}: {e.Message}");
                    return;
                }
                if (opened is null)
                {
                    ExtLoadRefused(path, $"refused by the LocalDataDir check (#51): {why}");
                    return;
                }
                file = opened;
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            ExtLoadFailed(path, e);
            return;
        }
        // 9.10.1 rule 1: the reader does not read while the file goes out,
        // so a cancel now goes out at once.
        _extSending = true;
        try
        {
            using (file)
            {
                var buf = new byte[blockSize];
                while (true)
                {
                    int off = 0;
                    try
                    {
                        while (off < blockSize)
                        {
                            int n = file.Read(buf, off, blockSize - off);
                            if (n == 0) break;
                            off += n;
                        }
                    }
                    catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                    {
                        ExtLoadFailed(path, e);
                        return;
                    }
                    if (off > 0)
                    {
                        _s.Write(I32(EXTAB_SOCK_DATA));
                        _s.Write(I32(off));
                        _s.Write(buf, 0, off);
                    }
                    if (off < blockSize) break; // short block = EOF
                }
            }
            _s.Write(I32(EXTAB_SOCK_DONE));
            _s.Flush();
            // Batch B2: the load helper checks that the server read its file.
            if (_loadFile is not null) _loadServed = true;
        }
        finally { _extSending = false; }
    }

    /// <summary>(#51) A load refused by LocalDataDir. The server gets the
    /// fixed 12-byte EXTAB_SOCK_ERROR frame only: the detailed reason
    /// (resolved path, the root) would let a hostile server probe the client
    /// file system. The local reason stays in the local error, which the
    /// statement raises when the server answers (#292).</summary>
    private void ExtLoadRefused(string path, string localReason)
    {
        _extRefused = $"external table load refused: {localReason}";
        SendExtErrorFrame();
    }

    /// <summary>#292: the whole EXTAB_SOCK_ERROR frame: int32 status 2, then
    /// int16 2 "ER" and int16 2 "OR". Measured live on NPS 11.2 and 7.2: the
    /// server reads exactly 8 bytes after the status, whatever their length
    /// fields say. A longer frame (message and file name) made it read the
    /// rest as a new command ('Socket command type g unknown') and end the
    /// session.</summary>
    internal static readonly byte[] ExtErrorFrame =
        { 0, 0, 0, 2, 0, 2, (byte)'E', (byte)'R', 0, 2, (byte)'O', (byte)'R' };

    private bool _extLoadFailed;
    /// <summary>Batch B2: the server sent 'x' (parser abort) in this answer.</summary>
    private bool _parserAbort;
    private bool _loadGuardFired;

    /// <summary>(#29, #292) The client file cannot be opened or read. Send the
    /// 12-byte EXTAB_SOCK_ERROR frame and record the local reason. The caller
    /// returns to the reply loop, which reads the server answer ('x', 'e',
    /// 'E', 'Z') and raises the local reason with the server text. The
    /// connection stays open.</summary>
    private void ExtLoadFailed(string path, Exception cause)
    {
        // .NET's own text for a missing file ("Could not find file ...") has no
        // OS error text, so lead with the POSIX wording the other drivers send.
        string why = cause switch
        {
            FileNotFoundException or DirectoryNotFoundException => $"No such file or directory ({cause.Message})",
            UnauthorizedAccessException => $"Permission denied ({cause.Message})",
            _ => cause.Message,
        };
        _extRefused = $"external table load failed: {why} (file '{path}')";
        SendExtErrorFrame();
    }

    private void SendExtErrorFrame()
    {
        _extLoadFailed = true;
        _s.Write(ExtErrorFrame);
        _s.Flush();
        StartLoadGuard();
    }

    /// <summary>#292: the server may not answer the frame (a stuck load).
    /// Send a cancel request at half of CancelDrainBound and at the full time,
    /// then close the connection (the #188 order: cancel first, close last).
    /// The guard acts only for its own statement and only while the reply is
    /// not read to 'Z'. Query() stops its timers at its end.</summary>
    private void StartLoadGuard()
    {
        long runId;
        lock (_runLock)
        {
            if (!_running || _drainTimer is not null) return;
            runId = _runId;
            _resendTimer = new Timer(_ => GuardCancel(runId, CancelDrainBound / 2), null, CancelDrainBound / 2, Timeout.InfiniteTimeSpan);
            _drainTimer = new Timer(_ =>
            {
                lock (_runLock) if (!_running || runId != _runId || _inStep) return;
                GuardCancel(runId, CancelDrainBound);
                lock (_runLock)
                {
                    if (!_running || runId != _runId || _inStep) return;
                    _drainTimedOut = true;
                    _loadGuardFired = true;
                    try { _s.Dispose(); } catch (Exception) { /* closing */ }
                    try { _tcp?.Dispose(); } catch (Exception) { /* closing */ }
                }
                string w = $"smartwire: WARNING - the server did not answer the failed external-table load within {CancelDrainBound.TotalSeconds:0} s; closing the connection (a close under a running statement can restart NPS 7.2, #188)";
                Console.Error.WriteLine(w);
                SessionSettings.Debug?.Invoke(w);
            }, null, CancelDrainBound, Timeout.InfiniteTimeSpan);
        }
    }

    private void GuardCancel(long runId, TimeSpan at)
    {
        lock (_runLock) if (!_running || runId != _runId || _inStep) return;
        string w = $"smartwire: WARNING - the server has not answered the failed external-table load after {at.TotalSeconds:0.#} s; sending a cancel request";
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
        // 9.10.1: the guard closes after this send, so it never holds.
        try { CancelRunning(runId, true); }
        catch (Exception e)
        {
            string w2 = $"smartwire: WARNING - the cancel request failed: {e.Message}";
            Console.Error.WriteLine(w2);
            SessionSettings.Debug?.Invoke(w2);
        }
    }

    private static byte[] CapExtStr(string s)
    {
        var b = Encoding.UTF8.GetBytes(s);
        return b.Length > 32767 ? b[..32767] : b;
    }

    /// <summary>'e' — receive a load log file (.nzlog/.nzbad/.nzstats) as
    /// length-prefixed blocks terminated by a zero length.</summary>
    private void ExtReceiveLogFile()
    {
        int dirLen = ReadI32();
        string dir = Encoding.UTF8.GetString(ReadN(dirLen)).TrimEnd('\0').Trim();
        var name = ReadCString("external table log");
        int logType = ReadI32();
        string suffix = logType switch { 1 => ".nzlog", 2 => ".nzbad", 3 => ".nzstats", _ => ".log" };
        string file = Encoding.UTF8.GetString(name.ToArray()) + suffix;
        string path = Path.Combine(dir, file);
        // #518: the server sends the log after it has committed the load. A
        // refused or failed log write made the statement fail, and a caller
        // that retried loaded the rows two times. The log is advisory: with
        // LocalDataDir set it goes to the same file name inside LocalDataDir
        // (the server's default directory /tmp is outside it), and a log that
        // cannot be written is skipped with a WARNING and a notice, as in
        // Python #230 and Go #333. A refusal must NOT return early: the log
        // stream is in flight, so the driver drains it to the terminator.
        Stream f = Stream.Null;
        string? skipped = null;
        string? keep = _extRefused;
        string? loadRefusal = null;
        _extRefused = null;
        try
        {
            if (_loadDir is not null)
            {
                // Batch B2: during a load of the helper's file the server
                // writes its log files only into the private work directory
                // (the LOGDIR of the statement). Another place is refused:
                // the stream goes to Stream.Null, and the statement fails at
                // 'Z', so the load fails and its transaction rolls back.
                string? full = FullOrNull(path);
                bool inside = full is not null && file.IndexOfAny(new[] { '/', '\\' }) < 0
                    && file is not ("." or "..") && Path.GetDirectoryName(full) == _loadDir;
                if (inside) path = full!;
                else
                {
                    loadRefusal = $"external table: the server asked to write the log file \"{path}\" outside the work directory \"{_loadDir}\" of the load; the driver refuses it";
                    ExtRefuse(loadRefusal);
                }
            }
            else if (LocalDataDir is not null)
            {
                string bare = Path.GetFileName(file.Replace('\\', '/'));
                path = Path.Combine(LocalDataDir, bare);
                if (bare.Length == 0 || bare is "." or "..")
                    ExtRefuse($"the server log file name \"{file}\" has no file name part");
            }
            string? logTo = _extRefused is null ? CheckedExtTabPath(path) : null;
            // #656 (owner decision): a log, bad or stats file opens
            // exclusively and never follows a link. When the name exists, the
            // new log goes to name.2, name.3 and so on: no log is appended
            // to, replaced or lost, and a WARNING names the new file.
            if (logTo is not null)
            {
                const int MaxSuffix = 1000;
                for (int n = 1; n <= MaxSuffix; n++)
                {
                    string candidate = n == 1 ? logTo : $"{logTo}.{n}";
                    f = OpenExtWrite(candidate, exclusive: true, allowFifo: false);   // a FIFO name is taken
                    if (_extRefused is not null && _extRefused.Contains(ExistsMark, StringComparison.Ordinal))
                    {
                        _extRefused = null;
                        if (n == MaxSuffix) ExtRefuse($"\"{logTo}\" and the names .2 to .{MaxSuffix} exist already (GH #656)");
                        continue;
                    }
                    if (_extRefused is null && n > 1)
                    {
                        string w = $"WARNING: the server log file \"{logTo}\" exists already; the driver wrote the new log to \"{candidate}\" (GH #656)";
                        Console.Error.WriteLine("smartwire: " + w);
                        SessionSettings.Debug?.Invoke("smartwire: " + w);
                        AddNotice(Encoding.UTF8.GetBytes(w));
                    }
                    break;
                }
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or NotSupportedException or ArgumentException)
        {
            ExtRefuse($"{e.GetType().Name}: {e.Message}");
        }
        if (_extRefused is not null) { skipped = _extRefused; f = Stream.Null; }
        _extRefused = keep;
        if (loadRefusal is not null) ExtRefuse(loadRefusal);   // batch B2: this one fails the statement
        using (f)
        {
            while (true)
            {
                int n = ReadI32();
                if (n == 0) break;
                var block = ReadN(n);
                if (skipped is not null) continue;
                try { f.Write(block); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                {
                    skipped = $"{e.GetType().Name}: {e.Message}";
                }
            }
        }
        if (skipped is not null)
        {
            // Review of PR #1122: a log that the load guard refuses fails the
            // statement, so the usual "result does not change" would be false.
            string w = loadRefusal is not null
                ? $"WARNING: the driver refused the server load log \"{path}\": {skipped}. The load fails."
                : $"WARNING: the driver skipped the server load log \"{path}\": {skipped}. The load result does not change.";
            Console.Error.WriteLine("smartwire: " + w);
            SessionSettings.Debug?.Invoke("smartwire: " + w);
            AddNotice(Encoding.UTF8.GetBytes(w));
        }
    }

    public void Dispose()
    {
        try { _s.Dispose(); } catch { /* closing */ }
        _tcp?.Dispose();
        _tcp = null;
        _lateEPossible = false;
        _streamOnly = false; // a test stream is closed too
    }

    // ---- helpers -------------------------------------------------------------

    /// <summary>Big-endian cursor over a message body.</summary>
    private sealed class Cursor
    {
        private readonly byte[] _b;
        private int _p;
        public Cursor(byte[] b) => _b = b;
        public byte U8() => _b[_p++];
        public short I16() { var v = (short)((_b[_p] << 8) | _b[_p + 1]); _p += 2; return v; }
        public int I32()
        {
            int v = (_b[_p] << 24) | (_b[_p + 1] << 16) | (_b[_p + 2] << 8) | _b[_p + 3];
            _p += 4; return v;
        }
        public string CStr()
        {
            int start = _p;
            while (_b[_p] != 0) _p++;
            var s = Encoding.UTF8.GetString(_b, start, _p - start);
            _p++;
            return s;
        }
        public byte[] Take(int n)
        {
            if (n < 0 || n > _b.Length - _p)
                throw new ArgumentOutOfRangeException(nameof(n), $"length {n} exceeds the message body");
            var s = new byte[n];
            Array.Copy(_b, _p, s, 0, n);
            _p += n;
            return s;
        }
    }
}
