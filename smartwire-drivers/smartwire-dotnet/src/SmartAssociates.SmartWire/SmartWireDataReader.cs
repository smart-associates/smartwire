using System.Collections;
using System.Data;
using System.Data.Common;
using System.Data.SqlTypes;
using System.Globalization;
using System.Numerics;
using System.Runtime.ExceptionServices;
using System.Threading.Channels;
using SmartAssociates.SmartWire.Protocol;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #816: the bounded buffer between the producer thread (which runs the
/// statement and reads the socket) and the data reader. The producer blocks
/// when the buffer is full, so the socket is read only as fast as the caller
/// reads rows, and memory stays flat. After a cancel request for the run, or
/// after the reader is closed, the producer drops the rest and reads the
/// socket on to the server's 'Z' at full speed: the socket is never closed
/// under a running answer (NPS 7.2 restarts then, #188), and the drain
/// deadline of #188 is never used up by a slow or idle caller.
/// </summary>
internal sealed class RowStream : IRowSink
{
    internal const int Capacity = 1024;
    private readonly Channel<object> _ch;
    private readonly WireProtocol? _wire;
    private long _affected = -1;
    internal volatile bool Discard;
    /// <summary>A row or result set was dropped because a cancel was sent.</summary>
    internal volatile bool DroppedAfterCancel;
    internal Exception? EndError;
    internal readonly ManualResetEventSlim Finished = new();
    internal readonly ManualResetEventSlim Started = new();
    internal volatile int ProducerThreadId = -1;

    /// <summary>#1016: the stream whose producer runs in the current call
    /// flow. An async producer has no thread of its own, so the thread id
    /// cannot tell it.</summary>
    internal static readonly AsyncLocal<RowStream?> CurrentProducer = new();

    /// <summary>The current code runs in this stream's producer (its thread,
    /// or its async call flow). Only the producer may run a statement while
    /// the reader holds the connection.</summary>
    internal bool IsProducerHere =>
        ProducerThreadId == Environment.CurrentManagedThreadId || ReferenceEquals(CurrentProducer.Value, this);

    /// <summary>#1016: completes when the producer has ended (as Finished).</summary>
    private readonly TaskCompletionSource _finishedTask = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal Task FinishedTask => _finishedTask.Task;

    internal RowStream(WireProtocol? wire, bool unbounded = false)
    {
        _wire = wire;
        _ch = unbounded
            ? Channel.CreateUnbounded<object>(new UnboundedChannelOptions { SingleReader = true, SingleWriter = true })
            : Channel.CreateBounded<object>(new BoundedChannelOptions(Capacity) { SingleReader = true, SingleWriter = true });
    }

    internal ChannelReader<object> Reader => _ch.Reader;
    internal WireProtocol? Wire => _wire;
    /// <summary>The sum of the INSERT, UPDATE and DELETE counts so far, else -1.</summary>
    internal long Affected => Interlocked.Read(ref _affected);

    private bool Dropping()
    {
        if (Discard) return true;
        if (_wire is { LastCancelled: true }) { DroppedAfterCancel = true; return true; }
        return false;
    }

    private void Put(object ev)
    {
        if (_ch.Writer.TryWrite(ev)) return;
        // PR #821 review: the query timeout counts only the time spent
        // waiting for the server, never the time the producer waits for the
        // caller (as SqlClient). Pause the timeout while the buffer is full.
        Clock?.Pause();
        _wire?.ReaderPaused(true); // 9.10.1: the 1 s read bound of a held cancel stops too
        try
        {
            while (!_ch.Writer.TryWrite(ev))
            {
                if (Dropping()) return;
                // Wake every 100 ms to see a cancel or a close of the reader.
                using var cts = new CancellationTokenSource(100);
                try { _ch.Writer.WaitToWriteAsync(cts.Token).AsTask().Wait(); }
                catch (AggregateException) { /* the 100 ms passed */ }
            }
        }
        finally { Clock?.Resume(); _wire?.ReaderPaused(false); }
    }

    /// <summary>#1016: an async producer waits here, with no thread, until
    /// the buffer has room for one more event (or the events are dropped).
    /// The producer is the only writer, so the room stays until its Put.
    /// The query timeout pauses during the wait, as in Put.</summary>
    internal async ValueTask RoomAsync()
    {
        if (Dropping() || _ch.Reader.Count < Capacity) return;
        Clock?.Pause();
        _wire?.ReaderPaused(true); // 9.10.1: the 1 s read bound of a held cancel stops too
        try
        {
            while (!Dropping() && _ch.Reader.Count >= Capacity)
            {
                // Wake every 100 ms to see a cancel or a close of the reader.
                using var cts = new CancellationTokenSource(100);
                try { await _ch.Writer.WaitToWriteAsync(cts.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) { /* the 100 ms passed */ }
            }
        }
        finally { Clock?.Resume(); _wire?.ReaderPaused(false); }
    }

    /// <summary>The query timeout of the running statement, or null.</summary>
    internal volatile PausableDeadline? Clock;
    /// <summary>PR #821 review: Connection.Close ended the session of this
    /// reader; the reader refuses use, so buffered rows never read as a
    /// complete result.</summary>
    internal volatile bool ConnectionClosed;
    /// <summary>The error text when rows were dropped after a query timeout.</summary>
    internal volatile string? DropReason;

    public void Set(NpsResult header) { if (!Dropping()) Put(header); }
    public void Row(Func<string?[]> decode) { if (!Dropping()) Put(decode()); }
    /// <summary>#995: the mark of a row that the decoder refused.</summary>
    internal static readonly object FailedRow = new();
    public void RowFailed() { if (!Dropping()) Put(FailedRow); }
    public void Done(long updateCount)
    {
        if (updateCount < 0) return;
        long cur = Affected;
        Interlocked.Exchange(ref _affected, Math.Max(cur, 0) + updateCount);
    }

    internal void Add(object ev) => _ch.Writer.TryWrite(ev);

    internal void Finish()
    {
        Finished.Set();
        _finishedTask.TrySetResult();
        _ch.Writer.TryComplete();
    }
}

/// <summary>
/// PR #821 review: a one-shot timer that can pause. The query timeout of a
/// streamed statement pauses while the producer waits for the caller to
/// read, so it counts only the time spent waiting for the server.
/// </summary>
internal sealed class PausableDeadline
{
    private readonly Timer _timer;
    private readonly object _lk = new();
    private readonly System.Diagnostics.Stopwatch _sinceResume = System.Diagnostics.Stopwatch.StartNew();
    private long _remainingMs;
    private bool _paused, _stopped;

    internal PausableDeadline(TimerCallback fire, int ms)
    {
        _remainingMs = ms;
        _timer = new Timer(fire, null, ms, Timeout.Infinite);
    }

    internal void Pause()
    {
        lock (_lk)
        {
            if (_paused || _stopped) return;
            _remainingMs -= _sinceResume.ElapsedMilliseconds;
            _paused = true;
            _timer.Change(Timeout.Infinite, Timeout.Infinite);
        }
    }

    internal void Resume()
    {
        lock (_lk)
        {
            if (!_paused || _stopped) return;
            _paused = false;
            _sinceResume.Restart();
            _timer.Change(Math.Max(_remainingMs, 1), Timeout.Infinite);
        }
    }

    internal void Stop()
    {
        lock (_lk) { _stopped = true; _timer.Dispose(); }
    }
}

/// <summary>
/// Forward-only, read-only reader over the result sets of one SQL text, in
/// server order (#155: <see cref="NextResult"/> moves to the next one).
/// #816: the rows come from the socket as Read() advances, through a
/// bounded buffer (<see cref="RowStream"/>); the reader never holds the
/// whole result. Until the reader reaches the end of the last result set or
/// is closed, the connection is busy: another command on it gets a clear
/// error. Close or Dispose before the end reads the rest of the answer and
/// drops it (no cancel, so an open transaction is kept). The wire layer
/// produces every value as a decoded string (or null for SQL NULL); the
/// typed getters parse on demand using the invariant culture.
/// </summary>
public sealed class SmartWireDataReader : DbDataReader
{
    private static readonly NpsResult NoSet = new();
    private readonly RowStream _s;
    private readonly SmartWireCommand? _cmd;
    private readonly Func<bool>? _cancel;
    private readonly IReadOnlyList<string>? _fixedNotices;
    private NpsResult _r = NoSet;
    private string?[]? _cur;
    private object? _peek;
    private bool _ended, _setHadRow, _errorSeen;
    private readonly int? _fixedAffected;

    /// <summary>A reader over result sets that are already in memory.</summary>
    internal SmartWireDataReader(List<NpsResult> sets, int recordsAffected, IReadOnlyList<string> notices)
    {
        _s = new RowStream(null, unbounded: true);
        foreach (var set in sets)
        {
            _s.Add(set);
            foreach (var row in set.Rows) _s.Add(row);
        }
        _s.Finish();
        _fixedAffected = recordsAffected;
        _fixedNotices = notices;
        Start();
    }

    internal SmartWireDataReader(RowStream s, SmartWireCommand cmd, Func<bool> cancel)
    {
        _s = s; _cmd = cmd; _cancel = cancel;
    }

    /// <summary>Move to the first result set; an error before it throws here.</summary>
    internal void Start()
    {
        try
        {
            while (true)
            {
                Take(block: true);
                if (_ended) return;
                if (_peek is NpsResult set) { _r = set; _peek = null; return; }
                _peek = null; // a row before any set: not possible on the wire
            }
        }
        catch
        {
            CloseCore(false);
            throw;
        }
    }

    /// <summary>#1016: Start that waits for the first result set with no thread.</summary>
    internal async ValueTask StartAsync()
    {
        try
        {
            while (true)
            {
                await TakeAsync(default).ConfigureAwait(false);
                if (_ended) return;
                if (_peek is NpsResult set) { _r = set; _peek = null; return; }
                _peek = null;
            }
        }
        catch
        {
            await CloseCoreA(false, true).ConfigureAwait(false);
            throw;
        }
    }

    /// <summary>#1016: Take(block: true) that waits with no thread.</summary>
    private async ValueTask TakeAsync(CancellationToken ct)
    {
        if (_peek is not null || _ended) { if (_ended) ThrowEnd(); return; }
        while (true)
        {
            if (_s.Reader.TryRead(out var ev)) { _peek = ev; return; }
            if (!await _s.Reader.WaitToReadAsync(ct).ConfigureAwait(false))
            {
                _ended = true;
                ThrowEnd();
                return;
            }
        }
    }

    /// <summary>Fill the one-event look-ahead. At the end, throw the error
    /// of the statement, if any.</summary>
    private void Take(bool block)
    {
        if (_peek is not null || _ended) { if (_ended) ThrowEnd(); return; }
        while (true)
        {
            if (_s.Reader.TryRead(out var ev)) { _peek = ev; return; }
            if (!block) return;
            if (!_s.Reader.WaitToReadAsync().AsTask().GetAwaiter().GetResult())
            {
                _ended = true;
                ThrowEnd();
                return;
            }
        }
    }

    private void ThrowEnd()
    {
        _s.Finished.Wait();
        ReleaseConnection();
        if (_s.EndError is { } e && !Unread(e)) { _errorSeen = true; ExceptionDispatchInfo.Capture(e).Throw(); }
        // A cancel request reached the run and rows were dropped: the end is
        // not the real end of the result, so it must never read as success.
        if (_s.DroppedAfterCancel)
        {
            _errorSeen = true;
            throw new SmartWireException(_s.DropReason
                ?? "statement cancelled: the driver sent a cancel request, and the rest of the rows was dropped", "57014");
        }
    }

    /// <summary>The NOTICE texts of the statement (#155): the EXPLAIN plan,
    /// a SHOW answer. A text with only notices gives FieldCount 0. #816: the
    /// list is complete when the answer has ended (at once for a text with
    /// no result set; else after the last row or Close).</summary>
    public IReadOnlyList<string> Notices =>
        _fixedNotices ?? (_s.Finished.IsSet && _cmd is not null ? _cmd.Notices : Array.Empty<string>());

    /// <summary>The command tag of the last statement of the text, for
    /// example <c>INSERT 0 5</c> (see <see cref="SmartWireCommand.StatusMessage"/>).
    /// Null until the answer has ended: it is there when the last row is
    /// read or the reader is closed.</summary>
    public string? StatusMessage =>
        _s.Finished.IsSet && _cmd is not null ? _cmd.StatusMessage : null;

    public override int FieldCount => _r.Columns.Count;
    public override bool HasRows
    {
        get
        {
            if (_setHadRow) return true;
            if (ReferenceEquals(_r, NoSet) || _closed) return false;
            Take(block: true);
            return _peek is string?[] || ReferenceEquals(_peek, RowStream.FailedRow);
        }
    }
    private bool _closed;
    // #438: IsClosed was always false, and Read() after Close() returned
    // false with no error. A closed reader now says so and refuses use.
    public override bool IsClosed => _closed;

    /// <summary>Read the rest of the answer and drop it. A server error in
    /// the rest that the caller has not seen yet is thrown here.</summary>
    public override void Close() => CloseCore(true);

    /// <summary>#1016: Close that reads the rest of the answer with no thread.</summary>
    public override Task CloseAsync() => CloseCoreA(true, true).AsTask();

    /// <summary>#1016: Dispose that reads the rest of the answer with no
    /// thread. It never throws, as Dispose.</summary>
    public override async ValueTask DisposeAsync()
    {
        await CloseCoreA(false, true).ConfigureAwait(false);
        Dispose(); // the reader is closed now, so this only ends the object
    }

    /// <summary>Dispose never throws: a late server error goes to stderr and
    /// to the debug log. The connection's transaction state has it already.</summary>
    protected override void Dispose(bool disposing)
    {
        if (disposing) CloseCore(false);
        base.Dispose(disposing);
    }

    /// <summary>#880: the connection to close after the reader closes
    /// (CommandBehavior.CloseConnection), else null.</summary>
    internal SmartWireConnection? CloseConnectionOnClose;

    private void CloseCore(bool throwError) => CloseCoreA(throwError, false).GetAwaiter().GetResult();

    private async ValueTask CloseCoreA(bool throwError, bool async)
    {
        if (_closed) return;
        try { await DrainAndReleaseA(throwError, async).ConfigureAwait(false); }
        finally
        {
            // #880: after the reader's own drain (#816/#828: no cancel), so
            // the connection closes in step, also when the rest had an error.
            var conn = CloseConnectionOnClose;
            CloseConnectionOnClose = null;
            if (conn is not null)
            {
                if (async) await conn.CloseAsync().ConfigureAwait(false);
                else conn.Close();
            }
        }
    }

    private async ValueTask DrainAndReleaseA(bool throwError, bool async)
    {
        _closed = true;
        _s.Discard = true;
        // #816: arm the no-data limit of the drain (no cancel is sent).
        // #982: only while this reader's statement runs. After its end, the
        // session can be in a pool and run the statement of another
        // connection, and the limit must not arm for that statement.
        if (!_s.Finished.IsSet) _s.Wire?.StartIdleDrain();
        _peek = null;
        _cur = null;
        // Take the rest of the buffer, so a blocked producer sees the discard.
        await DrainBufferA(async).ConfigureAwait(false);
        if (async) await _s.FinishedTask.ConfigureAwait(false); else _s.Finished.Wait();
        _ended = true;
        ReleaseConnection();
        if (_s.EndError is { } e && !_errorSeen && !Unread(e))
        {
            _errorSeen = true;
            if (throwError) ExceptionDispatchInfo.Capture(e).Throw();
            string w = $"smartwire: WARNING - the statement of a closed data reader failed after the rows that were read: {e.Message}";
            Console.Error.WriteLine(w);
            SessionSettings.Debug?.Invoke(w);
        }
    }

    /// <summary>#816: the reader reached its end or was closed: the
    /// connection takes the next command again.</summary>
    private void ReleaseConnection() => _s.Wire?.ReaderEnded(_s);

    /// <summary>PR #821 review: true once the producer thread has ended.</summary>
    internal bool ProducerDone => _s.Finished.IsSet;

    private void Open()
    {
        if (_closed) throw new InvalidOperationException("the data reader is closed");
        if (_s.ConnectionClosed)
            throw new SmartWireException("the connection of this data reader is closed; the rest of the result is lost");
    }
    /// <summary>The sum of the INSERT, UPDATE and DELETE counts of the text;
    /// -1 when no statement has a count (SELECT only). #816: final after the
    /// last row is read or the reader is closed.</summary>
    public override int RecordsAffected =>
        _fixedAffected ?? (int)Math.Min(_s.Affected, int.MaxValue);
    public override int Depth => 0;

    public override bool Read()
    {
        Open();
        if (ReferenceEquals(_r, NoSet)) return false;
        Take(block: true);
        return Step();
    }

    /// <summary>Read every event to the end of the buffer and drop it.</summary>
    private async ValueTask DrainBufferA(bool async)
    {
        while (async ? await _s.Reader.WaitToReadAsync().ConfigureAwait(false)
                     : _s.Reader.WaitToReadAsync().AsTask().GetAwaiter().GetResult())
            while (_s.Reader.TryRead(out _)) { }
    }

    private bool Step() => StepA(false).GetAwaiter().GetResult();

    private async ValueTask<bool> StepA(bool async)
    {
        if (_peek is string?[] row) { _cur = row; _peek = null; _setHadRow = true; return true; }
        _cur = null;
        if (ReferenceEquals(_peek, RowStream.FailedRow))
        {
            // #995: the caller came to a row that the decoder refused. The
            // statement error (SQLSTATE 22021) comes after the end of the
            // answer, so read the rest and throw it.
            _peek = null;
            _failedRowReached = true;
            await DrainBufferA(async).ConfigureAwait(false);
            _ended = true;
            ThrowEnd();
            throw new SmartWireException("a value of the result could not be decoded", "22021");
        }
        return false;
    }

    /// <summary>#995: Read() came to a row that the decoder refused.</summary>
    private bool _failedRowReached;

    /// <summary>#995: a decode error (SQLSTATE 22021, the server statement
    /// did not fail) of a row that the caller never came to. The caller
    /// read no wrong value, so the error is not thrown; a server error
    /// always is.</summary>
    private bool Unread(Exception e) => e is SmartWireException { DecodeOnly: true } && !_failedRowReached;

    /// <summary>#816: ReadAsync does real I/O. It waits for the next row
    /// without a thread. The token covers the wait: it sends the server
    /// cancel for THIS run only (the #743 run id), and the producer reads
    /// the answer on to 'Z', so the connection stays usable.</summary>
    public override async Task<bool> ReadAsync(CancellationToken cancellationToken)
    {
        Open();
        if (ReferenceEquals(_r, NoSet)) return false;
        if (cancellationToken.IsCancellationRequested)
        {
            if (!_s.Finished.IsSet) _cancel?.Invoke();
            cancellationToken.ThrowIfCancellationRequested();
        }
        Take(block: false);
        if (_peek is null && !_ended)
        {
            using (cancellationToken.Register(() => { try { _cancel?.Invoke(); } catch (Exception e) { Warn(e); } }))
            {
                while (_peek is null && !_ended)
                {
                    if (!await _s.Reader.WaitToReadAsync(cancellationToken).ConfigureAwait(false)) _ended = true;
                    else Take(block: false);
                }
            }
        }
        if (_ended && _peek is null) ThrowEnd();
        return await StepA(true).ConfigureAwait(false);
    }

    private static void Warn(Exception e)
    {
        string w = $"smartwire: WARNING - the cancellation token fired but the cancel could not be sent, so the statement runs on: {e.Message}";
        Console.Error.WriteLine(w);
        SessionSettings.Debug?.Invoke(w);
    }

    /// <summary>#1016: NextResult that waits with no thread. The token sends
    /// the server cancel for this run, as in ReadAsync; the producer reads
    /// the answer on to 'Z'.</summary>
    public override async Task<bool> NextResultAsync(CancellationToken cancellationToken)
    {
        Open();
        _cur = null;
        if (ReferenceEquals(_r, NoSet)) return false;
        if (cancellationToken.IsCancellationRequested)
        {
            if (!_s.Finished.IsSet) _cancel?.Invoke();
            cancellationToken.ThrowIfCancellationRequested();
        }
        using (cancellationToken.Register(() => { try { _cancel?.Invoke(); } catch (Exception e) { Warn(e); } }))
        {
            while (true)
            {
                await TakeAsync(cancellationToken).ConfigureAwait(false);
                if (_ended && _peek is null) { _r = NoSet; return false; }
                var ev = _peek!;
                _peek = null;
                if (ev is NpsResult set) { _r = set; _setHadRow = false; return true; }
            }
        }
    }

    /// <summary>Move to the next result set of a multi-statement text. The
    /// rest of the current set is read and dropped.</summary>
    public override bool NextResult()
    {
        Open();
        _cur = null;
        if (ReferenceEquals(_r, NoSet)) return false;
        while (true)
        {
            Take(block: true);
            if (_ended && _peek is null) { _r = NoSet; return false; }
            var ev = _peek!;
            _peek = null;
            if (ev is NpsResult set) { _r = set; _setHadRow = false; return true; }
        }
    }

    private string? Cell(int ordinal)
    {
        Open();
        if (_cur is null)
            throw new SmartWireException("no current row (call Read() first)");
        return _cur[ordinal];
    }
    private string Required(int ordinal) =>
        Cell(ordinal) ?? throw new SmartWireException($"column {ordinal} is NULL — check IsDBNull first");

    public override bool IsDBNull(int ordinal) => Cell(ordinal) is null;

    /// <summary>#880: a Nullable&lt;T&gt; gets null for a SQL NULL, as in the
    /// other ADO.NET providers. The base cast of DBNull to int? threw
    /// InvalidCastException. A non-nullable T keeps that error.</summary>
    public override T GetFieldValue<T>(int ordinal)
    {
        if (default(T) is null && Nullable.GetUnderlyingType(typeof(T)) is not null && IsDBNull(ordinal))
            return default!;
        // #982: the exact paths of a NUMERIC(38) that System.Decimal cannot
        // hold. GetValue gives a decimal, so the base method threw for these
        // types (also for string, which every value has).
        if (typeof(T) == typeof(string)) return (T)(object)GetString(ordinal);
        if (typeof(T) == typeof(SqlDecimal)) return (T)(object)GetSqlDecimal(ordinal);
        if (typeof(T) == typeof(BigInteger)) return (T)(object)GetBigInteger(ordinal);
        return base.GetFieldValue<T>(ordinal);
    }

    /// <summary>
    /// #982: the exact value of a NUMERIC column, also NUMERIC(38,s) with
    /// more digits than System.Decimal holds (28-29). SqlDecimal holds 38
    /// digits, the NPS maximum, so no value is rounded. Also for an integer
    /// column. A NULL gives SqlDecimal.Null, as in SqlClient: a SqlTypes
    /// value has its own NULL (review N2).
    /// </summary>
    public SqlDecimal GetSqlDecimal(int ordinal)
    {
        int oid = _r.Columns[ordinal].Oid;
        if (oid is not (1700 or 20 or 23 or 21 or 2500))
            throw new InvalidCastException($"column {ordinal} is {GetDataTypeName(ordinal)}, not a NUMERIC or integer; GetSqlDecimal reads NUMERIC and integer columns only");
        if (IsDBNull(ordinal)) return SqlDecimal.Null;
        string text = Required(ordinal);
        try { return SqlDecimal.Parse(text.Trim()); }
        catch (OverflowException e)
        {
            throw new SmartWireException($"the server text '{text}' is not a NUMERIC value that SqlDecimal holds (38 digits)", "22003", e);
        }
        catch (FormatException e)
        {
            // Review N1: text that is not a number is 22P02 (invalid text
            // representation), as in GetBigInteger; 22003 is for a number
            // that is too large.
            throw new SmartWireException($"the server text '{text}' is not a NUMERIC value", "22P02", e);
        }
    }

    /// <summary>#982: the exact value of a NUMERIC with no fraction (for
    /// example NUMERIC(38,0)) or of an integer column. A value with a
    /// fraction that is not zero throws InvalidCastException: the driver
    /// never drops digits.</summary>
    public BigInteger GetBigInteger(int ordinal)
    {
        string text = Required(ordinal).Trim();
        int oid = _r.Columns[ordinal].Oid;
        if (oid is not (1700 or 20 or 23 or 21 or 2500))
            throw new InvalidCastException($"column {ordinal} is {GetDataTypeName(ordinal)}, not a NUMERIC or integer");
        int dot = text.IndexOf('.');
        if (dot >= 0)
        {
            if (text[(dot + 1)..].Any(c => c != '0'))
                throw new InvalidCastException($"column {ordinal}: the value '{text}' has a fraction, which BigInteger cannot hold; use GetSqlDecimal");
            text = text[..dot];
        }
        if (!BigInteger.TryParse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var v))
            throw new SmartWireException($"the server text '{text}' is not a NUMERIC value", "22P02");
        return v;
    }
    // #438: GetValue returned the text of every column, while GetFieldType
    // said Int32 or DateTime, so GetFieldValue<int> threw InvalidCastException.
    // The value now has the CLR type that GetFieldType gives.
    public override object GetValue(int ordinal)
        => Cell(ordinal) is { } text ? Typed(text, _r.Columns[ordinal].Oid) : DBNull.Value;

    /// <summary>The CLR value of one decoded text for a column OID; the type
    /// is always <see cref="FieldType"/> of the OID.</summary>
    internal static object Typed(string text, int oid)
    {
        var inv = CultureInfo.InvariantCulture;
        try
        {
            return oid switch
            {
                16 => ParseBool(text),
                2500 or 21 => short.Parse(text, NumberStyles.Integer, inv),
                23 => int.Parse(text, NumberStyles.Integer, inv),
                20 => long.Parse(text, NumberStyles.Integer, inv),
                700 => float.Parse(text, NumberStyles.Float, inv),
                701 => double.Parse(text, NumberStyles.Float, inv),
                1700 => ParseDecimalExact(text),
                1082 => ParseDate(text),
                1114 or 1184 => ParseTimestamp(text),
                1083 => ParseTime(text),
                2568 or 2552 => Bytes(text),
                _ => text,
            };
        }
        catch (OverflowException e)
        {
            // A NUMERIC(38) can hold more digits than System.Decimal (28-29).
            // #982: SQLSTATE 22003 (numeric value out of range), and the exact paths.
            throw new SmartWireException(OverflowText(text, FieldType(oid).Name, oid == 1700), "22003", e);
        }
        catch (FormatException) when (text.EndsWith(" BC", StringComparison.Ordinal))
        {
            // #528: System.DateTime has no year before 1 AD.
            throw new SmartWireException($"the value '{text}' is a BC date, which System.DateTime cannot hold; read it with GetString");
        }
        catch (FormatException)
        {
            throw new SmartWireException($"the server text '{text}' is not a valid {FieldType(oid).Name} value");
        }
    }

    /// <summary>#528: the decoder keeps each binary byte as one char
    /// (U+0000..U+00FF), so the bytes come back 1:1. Before, GetValue of a
    /// VARBINARY gave that text, not a byte[].</summary>
    private static byte[] Bytes(string text)
    {
        var b = new byte[text.Length];
        for (int i = 0; i < text.Length; i++)
            b[i] = text[i] <= 0xFF ? (byte)text[i] : throw new FormatException();
        return b;
    }

    private static readonly string[] DateFormats = { "yyyy-MM-dd" };
    private static readonly string[] TimestampFormats = { "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss.FFFFFF" };
    private static readonly string[] TimeFormats = { @"hh\:mm\:ss", @"hh\:mm\:ss\.FFFFFF" };
    private static DateTime ParseDate(string t)
        => DateTime.ParseExact(t, DateFormats, CultureInfo.InvariantCulture, DateTimeStyles.None);
    private static DateTime ParseTimestamp(string t)
        => DateTime.ParseExact(t, TimestampFormats, CultureInfo.InvariantCulture, DateTimeStyles.None);
    private static TimeSpan ParseTime(string t)
        => TimeSpan.ParseExact(t, TimeFormats, CultureInfo.InvariantCulture);
    // #438: any text that was not t/true/1 read as false (also 'o''brien').
    private static bool ParseBool(string t) => t.Trim().ToLowerInvariant() switch
    {
        "t" or "true" or "1" or "y" or "yes" or "on" => true,
        "f" or "false" or "0" or "n" or "no" or "off" => false,
        _ => throw new FormatException(),
    };
    public override int GetValues(object[] values)
    {
        int n = Math.Min(values.Length, FieldCount);
        for (int i = 0; i < n; i++) values[i] = GetValue(i);
        return n;
    }

    public override string GetString(int ordinal) => Required(ordinal);
    public override bool GetBoolean(int ordinal)
    {
        var v = Required(ordinal);
        try { return ParseBool(v); }
        catch (FormatException) { throw new InvalidCastException($"column {ordinal}: the value '{v}' is not a boolean"); }
    }
    public override byte GetByte(int ordinal) => byte.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override short GetInt16(int ordinal) => short.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override int GetInt32(int ordinal) => int.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override long GetInt64(int ordinal) => long.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override float GetFloat(int ordinal) => float.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override double GetDouble(int ordinal) => double.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override decimal GetDecimal(int ordinal)
    {
        string text = Required(ordinal);
        try { return ParseDecimalExact(text); }
        catch (OverflowException e)
        {
            throw new SmartWireException(OverflowText(text, "Decimal", true), "22003", e);
        }
    }

    /// <summary>#982: the text of an overflow error, with the exact paths.</summary>
    private static string OverflowText(string text, string type, bool numeric) => numeric
        ? $"the value '{text}' does not fit in {type} (28-29 digits) and is never rounded; read it exactly with GetSqlDecimal, GetFieldValue<SqlDecimal>, GetFieldValue<BigInteger> (no fraction) or GetString"
        : $"the value '{text}' does not fit in {type}; read it with GetString";

    /// <summary>Parses a NUMERIC text into a decimal and throws
    /// <see cref="OverflowException"/> when the decimal is not exact.</summary>
    // #675: decimal.Parse rounds in silence when the text has more than
    // 28-29 significant digits, so a NUMERIC(38,10) came back with fewer
    // digits and no error. We compare the digits of the result with the
    // digits of the text and refuse a rounded value.
    internal static decimal ParseDecimalExact(string text)
    {
        decimal d = decimal.Parse(text, NumberStyles.Number, CultureInfo.InvariantCulture);
        if (Digits(text) != Digits(d.ToString(CultureInfo.InvariantCulture)))
            throw new OverflowException($"the value '{text}' has more digits than Decimal holds");
        return d;
    }

    // The significant digits and the sign of a plain decimal text, with the
    // position of the point: "-001.2300" and "-1.23" give the same key.
    private static string Digits(string s)
    {
        s = s.Trim();
        bool neg = s.StartsWith('-');
        s = s.TrimStart('+', '-');
        int dot = s.IndexOf('.');
        string ip = (dot < 0 ? s : s[..dot]).TrimStart('0');
        string fp = (dot < 0 ? "" : s[(dot + 1)..]).TrimEnd('0');
        if (ip.Length == 0 && fp.Length == 0) return "0";
        return (neg ? "-" : "") + ip + "." + fp;
    }
    public override DateTime GetDateTime(int ordinal)
    {
        // #438: a TIME has no date. DateTime.Parse added the date of today.
        if (_r.Columns[ordinal].Oid == 1083)
            throw new InvalidCastException($"column {ordinal} is a TIME, which has no date; use GetTimeSpan or GetFieldValue<TimeSpan>");
        int oid = _r.Columns[ordinal].Oid;
        return oid is 1082 or 1114 or 1184 ? (DateTime)Typed(Required(ordinal), oid)
             : DateTime.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    }
    /// <summary>The value of a TIME column (#438).</summary>
    public TimeSpan GetTimeSpan(int ordinal)
        => _r.Columns[ordinal].Oid == 1083 ? ParseTime(Required(ordinal))
         : TimeSpan.Parse(Required(ordinal), CultureInfo.InvariantCulture);
    public override Guid GetGuid(int ordinal) => Guid.Parse(Required(ordinal));
    // #438: an empty string threw IndexOutOfRangeException.
    public override char GetChar(int ordinal)
    {
        var v = Required(ordinal);
        return v.Length > 0 ? v[0] : throw new InvalidCastException($"column {ordinal} is an empty string and has no character");
    }

    public override string GetName(int ordinal) => _r.Columns[ordinal].Name;
    public override int GetOrdinal(string name)
    {
        for (int i = 0; i < _r.Columns.Count; i++)
            if (_r.Columns[i].Name.Equals(name, StringComparison.OrdinalIgnoreCase)) return i;
        throw new SmartWireException($"no such column: {name}");
    }
    public override object this[int ordinal] => GetValue(ordinal);
    public override object this[string name] => GetValue(GetOrdinal(name));

    /// <summary>NPS type name from the PG-style OID in the row descriptor.</summary>
    public override string GetDataTypeName(int ordinal) => _r.Columns[ordinal].Oid switch
    {
        16 => "BOOL", 21 => "INT2", 23 => "INT4", 20 => "INT8",
        700 => "FLOAT4", 701 => "FLOAT8", 1700 => "NUMERIC",
        1082 => "DATE", 1083 => "TIME", 1114 => "TIMESTAMP",
        18 => "CHAR", 1042 => "BPCHAR", 1043 => "VARCHAR",
        2522 => "NCHAR", 2530 => "NVARCHAR", 25 => "TEXT",
        // #438: OIDs that NPS 7.2 and 11.2 send (measured live).
        2500 => "BYTEINT", 1184 => "TIMESTAMP", 1186 => "INTERVAL", 1266 => "TIMETZ",
        2568 => "VARBINARY", 2552 => "ST_GEOMETRY",
        // #1063: the JSON types of NPS 11.2 (measured live).
        2652 => "JSON", 2653 => "JSONB", 2654 => "JSONPATH",
        _ => "OTHER",
    };
    public override Type GetFieldType(int ordinal) => FieldType(_r.Columns[ordinal].Oid);
    /// <summary>The CLR type of a column OID. <see cref="Typed"/> must agree.
    /// NPS sends TIMESTAMP as 1184 and BYTEINT as 2500 (#438). TIME is a
    /// TimeSpan: it has no date. INTERVAL and TIMETZ stay text.</summary>
    internal static Type FieldType(int oid) => oid switch
    {
        16 => typeof(bool),
        2500 or 21 => typeof(short), 23 => typeof(int), 20 => typeof(long),
        700 => typeof(float), 701 => typeof(double), 1700 => typeof(decimal),
        1082 or 1114 or 1184 => typeof(DateTime),
        1083 => typeof(TimeSpan),
        2568 or 2552 => typeof(byte[]),
        _ => typeof(string),
    };

    /// <summary>#438: the schema table that DataTable.Load, DbDataAdapter
    /// and ORMs read. The row description gives name and type only, so
    /// size, precision and nullability are unknown (DBNull / true).</summary>
    public override DataTable GetSchemaTable()
    {
        Open();
        var t = new DataTable("SchemaTable");
        t.Columns.Add(SchemaTableColumn.ColumnName, typeof(string));
        t.Columns.Add(SchemaTableColumn.ColumnOrdinal, typeof(int));
        t.Columns.Add(SchemaTableColumn.ColumnSize, typeof(int));
        t.Columns.Add(SchemaTableColumn.NumericPrecision, typeof(short));
        t.Columns.Add(SchemaTableColumn.NumericScale, typeof(short));
        t.Columns.Add(SchemaTableColumn.DataType, typeof(Type));
        t.Columns.Add("DataTypeName", typeof(string));
        t.Columns.Add(SchemaTableColumn.ProviderType, typeof(int));
        t.Columns.Add(SchemaTableColumn.AllowDBNull, typeof(bool));
        t.Columns.Add(SchemaTableColumn.IsLong, typeof(bool));
        t.Columns.Add(SchemaTableOptionalColumn.IsReadOnly, typeof(bool));
        t.Columns.Add(SchemaTableColumn.IsUnique, typeof(bool));
        t.Columns.Add(SchemaTableColumn.IsKey, typeof(bool));
        t.Columns.Add(SchemaTableColumn.BaseColumnName, typeof(string));
        t.Columns.Add(SchemaTableColumn.BaseTableName, typeof(string));
        t.Columns.Add(SchemaTableColumn.BaseSchemaName, typeof(string));
        t.Columns.Add(SchemaTableOptionalColumn.IsAutoIncrement, typeof(bool));
        for (int i = 0; i < FieldCount; i++)
        {
            var r = t.NewRow();
            r[SchemaTableColumn.ColumnName] = GetName(i);
            r[SchemaTableColumn.ColumnOrdinal] = i;
            r[SchemaTableColumn.ColumnSize] = -1;
            r[SchemaTableColumn.NumericPrecision] = DBNull.Value;
            r[SchemaTableColumn.NumericScale] = DBNull.Value;
            r[SchemaTableColumn.DataType] = GetFieldType(i);
            r["DataTypeName"] = GetDataTypeName(i);
            r[SchemaTableColumn.ProviderType] = _r.Columns[i].Oid;
            r[SchemaTableColumn.AllowDBNull] = true;
            r[SchemaTableColumn.IsLong] = false;
            r[SchemaTableOptionalColumn.IsReadOnly] = true;
            r[SchemaTableColumn.IsUnique] = false;
            r[SchemaTableColumn.IsKey] = false;
            r[SchemaTableColumn.BaseColumnName] = GetName(i);
            r[SchemaTableColumn.BaseTableName] = DBNull.Value;
            r[SchemaTableColumn.BaseSchemaName] = DBNull.Value;
            r[SchemaTableOptionalColumn.IsAutoIncrement] = false;
            t.Rows.Add(r);
        }
        return t;
    }

    public override IEnumerator GetEnumerator() => new DbEnumerator(this);

    // Streaming LOB access is out of scope for text-rendered results.
    /// <summary>#528: the bytes of a VARBINARY or ST_GEOMETRY column, by
    /// the ADO.NET contract (a null buffer gives the length).</summary>
    public override long GetBytes(int ordinal, long dataOffset, byte[]? buffer, int bufferOffset, int length)
    {
        if (_r.Columns[ordinal].Oid is not (2568 or 2552))
            throw new InvalidCastException($"column {ordinal} is not binary; GetBytes reads VARBINARY and ST_GEOMETRY only");
        var b = Bytes(Required(ordinal));
        if (buffer is null) return b.Length;
        if (dataOffset < 0 || dataOffset > b.Length) throw new ArgumentOutOfRangeException(nameof(dataOffset));
        int n = (int)Math.Min(length, b.Length - dataOffset);
        Array.Copy(b, dataOffset, buffer, bufferOffset, n);
        return n;
    }
    public override long GetChars(int ordinal, long dataOffset, char[]? buffer, int bufferOffset, int length)
        => throw new NotSupportedException("netezza: GetChars not supported (use GetString)");
}
