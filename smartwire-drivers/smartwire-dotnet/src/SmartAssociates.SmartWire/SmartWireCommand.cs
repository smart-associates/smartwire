using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Text;

namespace SmartAssociates.SmartWire;

/// <summary>
/// A SQL command. Parameters use <c>@name</c> placeholders bound by safe
/// client-side interpolation — NPS's simple-query channel has no server-side
/// bind protocol. Rendering rules are the security boundary:
/// strings are single-quoted with every embedded quote doubled (on NPS a
/// backslash is a literal character, so quote-doubling is the complete
/// injection defence); numbers/booleans go in bare; null becomes NULL;
/// dates/times become typed literals matching the ISO DateStyle set at
/// connect. Placeholders inside string literals, double-quoted identifiers
/// and -- or block comments in the SQL are untouched (GH #80).
/// </summary>
public sealed class SmartWireCommand : DbCommand
{
    private SmartWireConnection? _conn;
    private readonly SmartWireParameterCollection _params = new();

    public SmartWireCommand() { }
    public SmartWireCommand(SmartWireConnection conn) => _conn = conn;
    public SmartWireCommand(string commandText, SmartWireConnection conn)
    { CommandText = commandText; _conn = conn; }

    [System.Diagnostics.CodeAnalysis.AllowNull]
    public override string CommandText { get; set; } = "";
    private int? _timeout;

    /// <summary>
    /// Seconds before the driver cancels the statement; 0 = no limit (#102).
    /// The default is the connection's session query_timeout
    /// (<see cref="SmartWireConnection.SessionQueryTimeout"/>, 0 when not
    /// set), NOT the ADO.NET convention of 30 s: a statement never gets a
    /// limit that no one configured. A value set here replaces the session
    /// value for this command. On expiry the driver sends a CancelRequest and
    /// the command throws a SmartWireException that says the query timeout
    /// expired; the connection stays usable.
    /// </summary>
    public override int CommandTimeout
    {
        get => _timeout ?? _conn?.SessionQueryTimeout ?? 0;
        set
        {
            if (value < 0 || value > MaxTimeout)
                throw new ArgumentOutOfRangeException(nameof(value), value, $"CommandTimeout must be 0..{MaxTimeout} seconds");
            _timeout = value;
        }
    }
    private const int MaxTimeout = int.MaxValue / 1000;
    /// <summary>Text (the default) or StoredProcedure. With StoredProcedure,
    /// CommandText is the name of a procedure (NAME or SCHEMA.NAME; a part in
    /// double quotes may hold any character except NUL) and the driver runs
    /// <c>CALL name(@p1, @p2)</c> with the parameters in the order of the
    /// collection, bound as values. NPS has no OUT parameters: only Input is
    /// accepted. The value that the procedure returns is the result set.
    /// TableDirect is not supported.</summary>
    public override CommandType CommandType { get; set; } = CommandType.Text;
    public override bool DesignTimeVisible { get; set; }
    public override UpdateRowSource UpdatedRowSource { get; set; }
    protected override DbConnection? DbConnection
    {
        get => _conn;
        set => _conn = (SmartWireConnection?)value;
    }
    protected override DbParameterCollection DbParameterCollection => _params;
    /// <summary>#982: the typed parameters (AddWithValue), as other ADO.NET providers give.</summary>
    public new SmartWireParameterCollection Parameters => _params;
    /// <summary>#982: the typed reader (GetSqlDecimal, GetBigInteger, Notices).</summary>
    public new SmartWireDataReader ExecuteReader() => (SmartWireDataReader)ExecuteDbDataReader(CommandBehavior.Default);
    public new SmartWireDataReader ExecuteReader(CommandBehavior behavior) => (SmartWireDataReader)ExecuteDbDataReader(behavior);
    protected override DbTransaction? DbTransaction { get; set; }

    private SmartWireConnection Conn =>
        _conn ?? throw new SmartWireException("command has no connection");

    /// <summary>The NOTICE texts of this command's last execution (#155):
    /// the EXPLAIN plan, a SHOW answer, GROOM progress. At most 100.</summary>
    public IReadOnlyList<string> Notices { get; private set; } = Array.Empty<string>();

    /// <summary>CATALOG-AND-LOAD.md section 6: the command tag of the last
    /// statement of this command's last execution that the server completed,
    /// for example <c>INSERT 0 5</c>, <c>UPDATE 3</c> or <c>SELECT</c> (the tag
    /// of a SELECT has no count). Null before the first execution, and when
    /// the first statement failed. When a later statement of a text fails,
    /// the value keeps the tag of the last statement that completed. For a
    /// reader, the tag is there when the last row is read or the reader is
    /// closed. <see cref="DbDataReader.RecordsAffected"/> and ExecuteNonQuery
    /// give the count of the INSERT, UPDATE and DELETE statements.</summary>
    public string? StatusMessage { get; private set; }

    /// <summary>The sum of the INSERT, UPDATE and DELETE counts of every
    /// statement in the text (#155: "INSERT ...; SELECT ..." keeps the
    /// INSERT count); -1 when no statement has a count.</summary>
    public override int ExecuteNonQuery() => NonQueryCount(AffectedRows(Run(Render())));

    /// <summary>#1043: ADO.NET gives -1 when no statement has a count (a
    /// SELECT, DDL, BEGIN), as SmartWireBatch does. Before, the command gave
    /// 0, which says "no row changed" and is a different fact.</summary>
    internal static int NonQueryCount(long n) => n < 0 ? -1 : (int)Math.Min(n, int.MaxValue);

    /// <summary>The first column of the first row of the first result set
    /// (#155: of the first, not the last, as ADO.NET defines it).</summary>
    public override object? ExecuteScalar() => ScalarOf(Run(Render()));

    /// <summary>The first column of the first row of the first result set.</summary>
    internal static object? ScalarOf(List<Protocol.NpsStatementResult> results)
    {
        var r = results.Select(s => s.ResultSet).FirstOrDefault(s => s is not null);
        // #438: a SQL NULL is DBNull.Value, as ADO.NET defines it; only "no
        // row" is null. Before, both were null, and every value was text.
        if (r is not { Rows.Count: > 0 } || r.Columns.Count == 0) return null;
        return r.Rows[0][0] is { } text ? SmartWireDataReader.Typed(text, r.Columns[0].Oid) : DBNull.Value;
    }

    /// <summary>#982: run the rendered text and give the answer of every
    /// statement (for <see cref="SmartWireBatch"/>).</summary>
    internal List<Protocol.NpsStatementResult> RunAll() => Run(Render());

    /// <summary>#982, #1016: RunAll with real async socket I/O and the token cancel of #743.</summary>
    internal Task<List<Protocol.NpsStatementResult>> RunAllAsync(CancellationToken ct)
    {
        string sql;
        try { sql = Render(); } catch (Exception e) { return Task.FromException<List<Protocol.NpsStatementResult>>(e); }
        return RunTokenAsync(() => RunA(sql, null, true), ct);
    }

    /// <summary>A reader over every result set of the text, in order
    /// (#155: NextResult). A text with no result set (INSERT, EXPLAIN,
    /// SHOW) gives a reader with FieldCount 0; its notices are in
    /// <see cref="SmartWireDataReader.Notices"/>.</summary>
    // #816: the reader held the whole result: this method read every row
    // into a list before it returned. Now a producer thread runs the
    // unchanged statement path (transaction tracking, timeout, cancel,
    // drain) with a row sink, and the reader takes the rows from a bounded
    // buffer. The producer holds the connection lock until the server's
    // 'Z', so a second command on the connection gets a clear busy error
    // (ReaderOpenError). The method returns at the first result set (or the
    // end), so an error before the first row still throws here.
    protected override DbDataReader ExecuteDbDataReader(CommandBehavior behavior)
    {
        string sql = Render();
        var run = s_asyncRun.Value ?? new System.Runtime.CompilerServices.StrongBox<long>();
        var conn = Conn;
        // Review N6: read the session once. With Pooling=true a Close on
        // another thread can change conn.Wire between two reads, and the
        // reader would then claim a session that is not its own.
        var wire = conn.Wire;
        var sink = new RowStream(wire);
        // PR #821 review: claim the connection in one atomic step.
        wire.CheckNoReader();
        wire.ClaimReader(sink);
        var th = new Thread(() =>
        {
            sink.ProducerThreadId = Environment.CurrentManagedThreadId;
            sink.Started.Set();
            s_asyncRun.Value = run;
            try { Run(sql, sink); }
            catch (Exception e) { sink.EndError = e; }
            finally { sink.ProducerThreadId = -1; sink.Finish(); }
        }) { IsBackground = true, Name = "smartwire-reader" };
        th.Start();
        sink.Started.Wait();
        var reader = new SmartWireDataReader(sink, this, () => TryCancel(Interlocked.Read(ref run.Value)));
        reader.Start(); // waits for the first result set; throws an early error
        // #880: ADO.NET contract. With CloseConnection, closing the reader
        // closes the connection. Set after Start: an error in ExecuteReader
        // itself leaves the connection open, as before.
        reader.CloseConnectionOnClose = (behavior & CommandBehavior.CloseConnection) != 0 ? conn : null;
        return reader;
    }

    private sealed class StopOnDispose(PausableDeadline d) : IDisposable
    {
        public void Dispose() => d.Stop();
    }

    /// <summary>Sum of the counts of the statements that have one, else -1.</summary>
    internal static long AffectedRows(List<Protocol.NpsStatementResult> results)
    {
        long sum = -1;
        foreach (var s in results)
            if (s.UpdateCount >= 0) sum = Math.Max(sum, 0) + s.UpdateCount;
        return sum;
    }

    /// <summary>The run id of this command's statement while it runs (9.6.4).</summary>
    private long _currentRun;

    /// <summary>Run one SQL text through the connection's transaction
    /// tracking (#155) and return the answer of every statement in it.</summary>
    private List<Protocol.NpsStatementResult> Run(string sql, Protocol.IRowSink? sink = null)
        => RunA(sql, sink, false).GetAwaiter().GetResult();

    /// <summary>#1016: Run for one code path; async=true uses real async socket I/O.</summary>
    private async ValueTask<List<Protocol.NpsStatementResult>> RunA(string sql, Protocol.IRowSink? sink, bool async)
    {
        // #155: NPS answers an empty or blank text with EmptyQueryResponse.
        // Refuse it here with a clear error and send nothing.
        if (string.IsNullOrWhiteSpace(sql))
            throw new SmartWireException("CommandText is empty: there is no SQL statement to run");
        // #488: refuse SET DATESTYLE before the send.
        if (SmartWireConnection.SetsDatestyle(sql))
            throw new SmartWireException(SmartWireConnection.DatestyleRefused);
        var conn = Conn;
        // #440: ADO.NET refuses a transaction of another connection. Before,
        // the property was ignored and the statement ran outside it.
        if (DbTransaction is { Connection: { } txConn } && !ReferenceEquals(txConn, conn))
            throw new InvalidOperationException("the command's Transaction belongs to another connection");
        var wire = conn.Wire;
        // 9.6.1: never leave a timeout unenforced in silence
        if (CommandTimeout > 0 && !wire.HasBackendKey)
            throw new SmartWireException(Protocol.WireProtocol.NoKeyError);
        Notices = Array.Empty<string>();
        StatusMessage = null;
        try
        {
            // Copy the results while the connection lock is held.
            return await conn.TrackedA(sql, async s =>
            {
                try
                {
                    await RunTimedA(s, sink, async).ConfigureAwait(false);
                    return new List<Protocol.NpsStatementResult>(wire.LastResults);
                }
                finally
                {
                    // The tags of the statements that completed, also when a
                    // later statement of the text failed.
                    StatusMessage = wire.LastTags.Count > 0 ? wire.LastTags[^1] : null;
                }
            }, async).ConfigureAwait(false);
        }
        finally
        {
            Notices = conn.Notices;
        }
    }

    /// <summary>Run one statement under the timeout (#102). The timer
    /// cancels only the statement that this call starts.</summary>
    private async ValueTask<Protocol.NpsResult?> RunTimedA(string sql, Protocol.IRowSink? sink, bool async)
    {
        var wire = Conn.Wire;
        int timeout = CommandTimeout;
        long runId = wire.NextRunId; // 9.6.2: each run gets a new id
        // #743: tell the async call on this thread which run is its own.
        if (s_asyncRun.Value is { } slot) Interlocked.Exchange(ref slot.Value, runId);
        Interlocked.Exchange(ref _currentRun, runId);
        try
        {
            if (timeout == 0) return await QueryA(wire, sql, sink, async).ConfigureAwait(false);
            int fired = 0;
            TimerCallback onTimeout = _ =>
            {
                // The flag is set before the send: the server error can arrive
                // before CancelRunning returns.
                Volatile.Write(ref fired, 1);
                // PR #821 review: when the server ends with no error but the
                // reader dropped rows, the reader still says "timeout".
                if (sink is RowStream ts)
                    ts.DropReason = $"query timeout expired: the statement ran longer than {timeout} s and the driver cancelled it; the rest of the rows was dropped";
                // 9.9.3: a held cancel whose later send fails clears the flag too.
                try { if (!wire.CancelRunning(runId, () => Volatile.Write(ref fired, 0))) Volatile.Write(ref fired, 0); }
                catch (Exception e)
                {
                    Volatile.Write(ref fired, 0);
                    // 9.9.3: the statement runs on; its later error is not a timeout
                    string w = $"smartwire: WARNING - the query timeout expired but the cancel could not be sent, so the statement runs on: {e.Message}";
                    Console.Error.WriteLine(w);
                    SessionSettings.Debug?.Invoke(w);
                }
            };
            // PR #821 review: a streamed statement pauses the timeout while
            // the reader's buffer is full (see RowStream.Put).
            var clock = new PausableDeadline(onTimeout, timeout * 1000);
            using var stopClock = new StopOnDispose(clock);
            if (sink is RowStream rs) rs.Clock = clock;
            try
            {
                return await QueryA(wire, sql, sink, async).ConfigureAwait(false);
            }
            // A timeout only when the timer fired AND the server reports the
            // cancel: during a failed cancel the flag is set, and an unrelated
            // error must stay itself (9.9.3; found by a JDBC CI run under load).
            // #188: the server did not end the cancelled statement in time,
            // and the driver closed the connection.
            catch (SmartWireException e) when (Volatile.Read(ref fired) == 1 && wire.IsClosed)
            {
                throw new SmartWireException(
                    $"query timeout expired: the statement ran longer than {timeout} s and the driver cancelled it; {e.Message}", "57014", e);
            }
            // #188, measured on NPS 7.2: a cancelled CALL can end with
            // "Current transaction block is aborted" instead. #440, measured
            // on NPS 11.2: a cancelled statement ends with "Transaction rolled
            // back by client", so the caller could not tell a timeout from
            // a real rollback.
            catch (SmartWireException e) when (Volatile.Read(ref fired) == 1 && IsCancelAnswer(e, wire))
            {
                string from = _timeout is null && Conn.SessionQueryTimeoutSource is { } s
                    ? $"session query_timeout from {s}" : "CommandTimeout";
                throw new SmartWireException(
                    $"query timeout expired: the statement ran longer than {timeout} s ({from}) and the driver cancelled it; server: {e.Message}", "57014", e);
            }
        }
        // #440: the same server texts after Cancel() of this run. Before,
        // the caller saw only "Transaction rolled back by client".
        catch (SmartWireException e) when (Interlocked.Read(ref _cancelledRun) == runId && IsCancelAnswer(e, wire))
        {
            // PR #1055 review: say which request cancelled the statement.
            string by = Volatile.Read(ref _cancelledByToken) ? "the cancellation token fired" : "Cancel() was called";
            throw new SmartWireException(
                $"statement cancelled: {by} and the server ended the statement; server: {e.Message}", "57014", e);
        }
        finally { Interlocked.CompareExchange(ref _currentRun, 0, runId); }
    }

    private static ValueTask<Protocol.NpsResult?> QueryA(Protocol.WireProtocol wire, string sql, Protocol.IRowSink? sink, bool async)
        => async ? wire.QueryAsync(sql, sink) : new ValueTask<Protocol.NpsResult?>(wire.Query(sql, sink));

    /// <summary>The run id that Cancel() sent a cancel request for (#440).</summary>
    private long _cancelledRun;
    /// <summary>The cancel of _cancelledRun came from a cancellation token.</summary>
    private bool _cancelledByToken;

    /// <summary>True when the error is the server's answer to a cancel
    /// request: "Query was cancelled" (NPS 7.2), or, only when a cancel was
    /// sent for this run, "Current transaction block is aborted" (#188, a
    /// CALL on 7.2) or "Transaction rolled back by client" (#440, NPS 11.2).
    /// The last text also ends a failed external-table load, so it counts
    /// only after a cancel.</summary>
    private static bool IsCancelAnswer(SmartWireException e, Protocol.WireProtocol wire)
        => e.Message.Contains("Query was cancelled", StringComparison.Ordinal)
           || (wire.LastCancelled
               && (e.Message.Contains("Current transaction block is aborted", StringComparison.Ordinal)
                   || e.Message.Contains("Transaction rolled back by client", StringComparison.Ordinal)));

    /// <summary>Cancel the current run of THIS command (9.6.4): a
    /// CancelRequest with this connection's pid and key, on a new socket.
    /// Does nothing when this command runs nothing.</summary>
    public override void Cancel() => TryCancel();

    /// <summary>Cancel() that tells whether a cancel request went out.</summary>
    private bool TryCancel() => TryCancel(Interlocked.Read(ref _currentRun));

    /// <summary>Cancel only the given run, and only while it is this
    /// command's current run (#743 review: a late token retry must never
    /// cancel the next statement).</summary>
    private bool TryCancel(long run, bool byToken = false)
    {
        if (_conn is null || run == 0 || Interlocked.Read(ref _currentRun) != run) return false;
        // The mark is set before the send: the server error can arrive
        // before CancelRunning returns (as for the timeout timer).
        Volatile.Write(ref _cancelledByToken, byToken);
        Interlocked.Exchange(ref _cancelledRun, run);
        bool sent = false;
        // 9.9.3: a held cancel whose later send fails clears the mark too.
        try { sent = _conn.Wire.CancelRunning(run, () => Interlocked.CompareExchange(ref _cancelledRun, 0, run)); }
        finally { if (!sent) Interlocked.CompareExchange(ref _cancelledRun, 0, run); }
        return sent;
    }

    // #743: the DbCommand base class ran the Async methods inline, so the
    // caller got the Task only after the statement ended. #743 then ran the
    // sync path on a dedicated thread. #1016: each async method now runs the
    // same code path as the sync method (RunA, TrackedA, QueryA) with real
    // async socket I/O, so no thread waits for the server. The cancel and
    // drain rules of the sync path (#188) apply unchanged: the token sends
    // the server cancel, and the call reads the answer on to 'Z'.
    public override Task<int> ExecuteNonQueryAsync(CancellationToken cancellationToken)
    {
        string sql;
        try { sql = Render(); } catch (Exception e) { return Task.FromException<int>(e); }
        return RunTokenAsync(async () => NonQueryCount(AffectedRows(await RunA(sql, null, true).ConfigureAwait(false))), cancellationToken);
    }

    public override Task<object?> ExecuteScalarAsync(CancellationToken cancellationToken)
    {
        string sql;
        try { sql = Render(); } catch (Exception e) { return Task.FromException<object?>(e); }
        return RunTokenAsync(async () => ScalarOf(await RunA(sql, null, true).ConfigureAwait(false)), cancellationToken);
    }

    /// <summary>#1016: the typed async reader.</summary>
    public new async Task<SmartWireDataReader> ExecuteReaderAsync(CancellationToken cancellationToken = default)
        => (SmartWireDataReader)await ExecuteDbDataReaderAsync(CommandBehavior.Default, cancellationToken).ConfigureAwait(false);

    public new async Task<SmartWireDataReader> ExecuteReaderAsync(CommandBehavior behavior, CancellationToken cancellationToken = default)
        => (SmartWireDataReader)await ExecuteDbDataReaderAsync(behavior, cancellationToken).ConfigureAwait(false);

    protected override Task<DbDataReader> ExecuteDbDataReaderAsync(CommandBehavior behavior, CancellationToken cancellationToken)
    {
        string sql;
        try { sql = Render(); } catch (Exception e) { return Task.FromException<DbDataReader>(e); }
        return RunTokenAsync(() => ReaderA(sql, behavior), cancellationToken);
    }

    /// <summary>#1016: ExecuteDbDataReader with an async producer. The
    /// producer is an async call, not a thread: it reads the socket with
    /// async I/O and waits for room in the bounded buffer with no thread.
    /// The token of the call covers the wait for the first result set.</summary>
    private async ValueTask<DbDataReader> ReaderA(string sql, CommandBehavior behavior)
    {
        var run = s_asyncRun.Value ?? new System.Runtime.CompilerServices.StrongBox<long>();
        var conn = Conn;
        // Review N6: read the session once (see ExecuteDbDataReader).
        var wire = conn.Wire;
        var sink = new RowStream(wire);
        wire.CheckNoReader();
        wire.ClaimReader(sink);
        _ = ProduceAsync(sql, sink, run);
        var reader = new SmartWireDataReader(sink, this, () => TryCancel(Interlocked.Read(ref run.Value)));
        await reader.StartAsync().ConfigureAwait(false); // an early error throws here
        reader.CloseConnectionOnClose = (behavior & CommandBehavior.CloseConnection) != 0 ? conn : null;
        return reader;
    }

    /// <summary>#1016: the async producer of a streamed result. It never
    /// throws: the error goes to the reader.</summary>
    private async Task ProduceAsync(string sql, RowStream sink, System.Runtime.CompilerServices.StrongBox<long> run)
    {
        // These marks stay in this call flow; the caller does not see them.
        RowStream.CurrentProducer.Value = sink;
        s_asyncRun.Value = run;
        try { await RunA(sql, sink, true).ConfigureAwait(false); }
        catch (Exception e) { sink.EndError = e; }
        finally { sink.Finish(); }
    }

    /// <summary>Test hooks (#743): AsyncCancelHook runs in the token
    /// callback just before the cancel send (true for a timer retry), and
    /// AsyncBodyHook runs before the statement starts. A test uses them to
    /// delay these steps.</summary>
    internal static Action<bool>? AsyncCancelHook;
    internal static Action? AsyncBodyHook;

    /// <summary>The run id of the async call in this call flow (#743).
    /// #1016: an AsyncLocal, because an async call changes threads.</summary>
    private static readonly AsyncLocal<System.Runtime.CompilerServices.StrongBox<long>?> s_asyncRun = new();

    private async Task<T> RunTokenAsync<T>(Func<ValueTask<T>> body, CancellationToken ct)
    {
        // A token that is already cancelled sends nothing.
        ct.ThrowIfCancellationRequested();
        int done = 0;
        Timer? retry = null;
        var gate = new object();
        // #743: the token sends the same server cancel as Cancel(). The
        // statement may not run yet when the token fires (the run starts
        // inside the connection lock), so retry every 50 ms until the
        // cancel goes out or the call ends. The call then reads the
        // server's error and the ReadyForQuery, so the connection stays
        // usable; the client socket is never closed (#188).
        // #743 review: the run id of THIS call, set when its statement
        // starts. The callback cancels only this run id, so a late
        // retry cannot cancel the next statement of the command (which
        // could also roll back the caller's transaction). The gate is
        // held across the done check and the send, and the call takes
        // the gate before it sets done, so no callback acts after the
        // call ends.
        var myRun = new System.Runtime.CompilerServices.StrongBox<long>();
        void Fire(bool isRetry)
        {
            lock (gate)
            {
                if (done == 1) return;
                AsyncCancelHook?.Invoke(isRetry);
                bool sent;
                try { sent = TryCancel(Interlocked.Read(ref myRun.Value), byToken: true); }
                catch (Exception e)
                {
                    string w = $"smartwire: WARNING - the cancellation token fired but the cancel could not be sent, so the statement runs on: {e.Message}";
                    Console.Error.WriteLine(w);
                    SessionSettings.Debug?.Invoke(w);
                    return;
                }
                // The statement has not started yet: try again in 50 ms.
                if (!sent) (retry ??= new Timer(_ => Fire(true))).Change(50, Timeout.Infinite);
            }
        }
        // PR #1055 review: the token callback runs on the thread that
        // cancels the token (a UI thread, for example). The cancel send dials
        // a new socket and reads it to EOF (up to 5 s), so the callback only
        // queues it on a pool thread. UnsafeRegister and the unsafe queue
        // carry no execution context, so the send never runs with this
        // call's session-lock mark.
        using var reg = ct.UnsafeRegister(_ => ThreadPool.UnsafeQueueUserWorkItem(_ => Fire(false), null), null);
        try
        {
            s_asyncRun.Value = myRun;
            AsyncBodyHook?.Invoke();
            return await body().ConfigureAwait(false);
        }
        // #743: a token cancel is an OperationCanceledException (the Task
        // is Canceled), as ADO.NET callers expect. Before, it was a
        // SmartWireException and the Task was Faulted.
        catch (SmartWireException e) when (ct.IsCancellationRequested
            && e.Message.StartsWith("statement cancelled", StringComparison.Ordinal))
        {
            throw new OperationCanceledException($"the cancellation token cancelled the statement; {e.Message}", e, ct);
        }
        finally
        {
            lock (gate) { done = 1; retry?.Dispose(); }
        }
    }
    /// <summary>
    /// #982: check the command now and keep the scan of its text. NPS has
    /// no server-side prepare on this protocol (parameters bind as SQL
    /// literals on the client), so Prepare does the client-side work early:
    /// it refuses a closed connection, an empty text, SET DATESTYLE, an
    /// unterminated literal, identifier or comment, and a parameter value
    /// with no SQL literal. Each later run of the same CommandText uses the
    /// kept scan. Before, Prepare did nothing, and each of these errors
    /// came only at the first run.
    /// </summary>
    public override void Prepare()
    {
        if (_conn is null) throw new InvalidOperationException("Prepare: the command has no connection");
        if (_conn.State != ConnectionState.Open) throw new InvalidOperationException("Prepare: the connection is not open");
        if (string.IsNullOrWhiteSpace(CommandText))
            throw new InvalidOperationException("Prepare: CommandText is empty: there is no SQL statement to prepare");
        string sqlText = CommandSql();
        if (SmartWireConnection.SetsDatestyle(sqlText))
            throw new SmartWireException(SmartWireConnection.DatestyleRefused);
        var plan = Scan(sqlText);
        foreach (SmartWireParameter p in _params) Literal(p.Value);
        _plan = plan;
    }

    /// <summary>#982: the scan that Prepare kept, for its CommandText only.</summary>
    private Plan? _plan;

    /// <summary>#982: a scanned SQL text: text parts and @name parts.</summary>
    internal sealed record Plan(string Text, List<(string Text, bool IsParam)> Parts);

    /// <summary>#982 test seam: the number of scans made.</summary>
    internal static int ScanCount;
    protected override DbParameter CreateDbParameter() => new SmartWireParameter();

    // A procedure name: NAME or SCHEMA.NAME. A part in double quotes holds any
    // character except NUL, with a doubled quote for a quote. Nothing else may
    // reach the SQL text of a CALL, so "p(); DROP TABLE t" stops before the send.
    private const string ProcPart = "(?:[A-Za-z_][A-Za-z0-9_$]*|\"(?:[^\"\u0000]|\"\")+\")";
    private static readonly System.Text.RegularExpressions.Regex ProcName =
        new(@"\A" + ProcPart + @"(?:\." + ProcPart + @")?\z", System.Text.RegularExpressions.RegexOptions.CultureInvariant);
    private static readonly System.Text.RegularExpressions.Regex ParamIdent =
        new(@"\A[A-Za-z_][A-Za-z0-9_]*\z", System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    /// <summary>The SQL text of the command: CommandText, or for
    /// CommandType.StoredProcedure the CALL of the named procedure with one
    /// @name placeholder for each parameter. Render binds the values.</summary>
    private string CommandSql()
    {
        if (CommandType == CommandType.Text) return CommandText;
        if (CommandType != CommandType.StoredProcedure)
            throw new NotSupportedException($"CommandType {CommandType} is not supported; use Text or StoredProcedure");
        string name = CommandText.Trim();
        if (!ProcName.IsMatch(name))
            throw new SmartWireException(
                $"CommandType.StoredProcedure: '{CommandText}' is not a procedure name (NAME or SCHEMA.NAME; a quoted part may hold any character except NUL)");
        var sb = new StringBuilder("CALL ").Append(name).Append('(');
        int n = 0;
        foreach (SmartWireParameter p in _params)
        {
            if (p.Direction != ParameterDirection.Input)
                throw new NotSupportedException($"CommandType.StoredProcedure: parameter '{p.ParameterName}' is {p.Direction}; NPS has no OUT parameters");
            string pn = p.ParameterName.TrimStart('@');
            if (!ParamIdent.IsMatch(pn))
                throw new SmartWireException($"CommandType.StoredProcedure: parameter {n + 1} has no usable name ('{p.ParameterName}'); give each parameter a name such as @p1");
            if (n++ > 0) sb.Append(", ");
            sb.Append('@').Append(pn);
        }
        return sb.Append(')').ToString();
    }

    /// <summary>Substitute @name parameters for their SQL literals (GH #80).
    /// The scanner skips '...' literals and "..." identifiers (a doubled
    /// quote is an escape), -- comments to end of line and block
    /// comments, so an @name counts only outside all of them. An
    /// unterminated literal, identifier or block comment throws, because a
    /// guess there lets a bound value become SQL.</summary>
    internal string Render()
    {
        string sqlText = CommandSql();
        if (_params.Count == 0) return sqlText;
        // #982: the scan that Prepare kept, when the text is still the same.
        var plan = _plan is { } kept && string.Equals(kept.Text, sqlText, StringComparison.Ordinal)
            ? kept : Scan(sqlText);
        var outp = new StringBuilder(sqlText.Length + 32);
        foreach (var (text, isParam) in plan.Parts)
        {
            if (isParam && _params.Find(text) is { } p) outp.Append(Literal(p.Value));
            else outp.Append(text);
        }
        return outp.ToString();
    }

    /// <summary>#982: split a SQL text into text parts and @name parts with
    /// the rules of Render (GH #80). An @name part counts only outside
    /// literals, identifiers and comments. Throws for an unterminated
    /// literal, identifier or block comment.</summary>
    internal static Plan Scan(string sql)
    {
        Interlocked.Increment(ref ScanCount);
        var parts = new List<(string, bool)>();
        var outp = new StringBuilder(sql.Length);
        void Flush() { if (outp.Length > 0) { parts.Add((outp.ToString(), false)); outp.Clear(); } }
        int n = sql.Length;
        int i = 0;
        while (i < n)
        {
            char ch = sql[i];
            int start = i;
            if (ch == '\'' || ch == '"')
            {
                i++;
                while (true)
                {
                    if (i >= n)
                        throw new SmartWireException(ch == '\''
                            ? "unterminated string literal in SQL text"
                            : "unterminated quoted identifier in SQL text");
                    if (sql[i] == ch)
                    {
                        i++;
                        if (i < n && sql[i] == ch) { i++; continue; }
                        break;
                    }
                    i++;
                }
                outp.Append(sql, start, i - start);
            }
            else if (ch == '-' && i + 1 < n && sql[i + 1] == '-')
            {
                // NPS ends a "--" comment at the first CR or LF. A scan to LF
                // only would bind an @name that the server reads after a
                // bare CR inside a literal (an injection).
                i = SqlText.LineCommentEnd(sql, i);
                outp.Append(sql, start, i - start);
            }
            else if (ch == '/' && i + 1 < n && sql[i + 1] == '*')
            {
                // NPS block comments nest (live on NPS 7.2 and 11.2): the
                // comment ends at the "*/" that matches its own "/*". A
                // scan that stops at the first "*/" would read an @name
                // inside the comment as a parameter.
                int e = SqlText.SkipBlockComment(sql, i);
                if (e < 0) throw new SmartWireException("unterminated block comment in SQL text");
                i = e;
                outp.Append(sql, start, i - start);
            }
            else if (ch == '@')
            {
                int j = i + 1;
                while (j < n && (char.IsLetterOrDigit(sql[j]) || sql[j] == '_')) j++;
                // The part keeps the whole @name. Render puts the literal of
                // the parameter with that name in its place, or keeps the
                // text when no parameter has the name (as before #982).
                Flush();
                parts.Add((sql[i..j], true));
                i = j;
            }
            else
            {
                outp.Append(ch);
                i++;
            }
        }
        Flush();
        return new Plan(sql, parts);
    }

    /// <summary>One bound value → one SQL literal (the security boundary).</summary>
    private static string DoubleCast(double d) =>
        " CAST('" + d.ToString("R", CultureInfo.InvariantCulture) + "' AS DOUBLE PRECISION)";

    internal static string Literal(object? v) => v switch
    {
        null or DBNull => "NULL",
        bool b => b ? "true" : "false",
        // Numbers get a leading space so a sign cannot join the template
        // text: "100-@x" with -1 must not render "100--1", where "--" starts a
        // line comment and drops the rest of the statement (#46).
        sbyte or byte or short or ushort or int or uint or long or ulong
            => " " + Convert.ToString(v, CultureInfo.InvariantCulture),
        // #93: NaN and infinity have no SQL literal; "NaN" / "Infinity" would
        // reach the server as a bare identifier. Refuse them.
        float f when !float.IsFinite(f) => throw new SmartWireException($"NaN and infinity have no SQL literal: {f}"),
        double d when !double.IsFinite(d) => throw new SmartWireException($"NaN and infinity have no SQL literal: {d}"),
        // #677: NPS reads a bare number as NUMERIC first. A double with 17
        // digits and a large or small exponent (1.2345678901234567E+38,
        // double.MaxValue, 2.2250738585072014E-308) then fails with
        // "make_const: numeric value out of range". The cast sends the
        // shortest round-trip text to the float8 input, which reads it back
        // bit for bit. JDBC does the same (#268/#358). A float goes as its
        // exact double value, which a REAL column stores unchanged.
        float f => DoubleCast(f),
        double d => DoubleCast(d),
        decimal m => " " + m.ToString(CultureInfo.InvariantCulture),
        // #439: every value that becomes SQL text uses the invariant culture.
        // The thread culture changed the text before: de-DE sent a date as
        // '03.04.2026', which the server read with day and month swapped, and
        // ar-SA or th-TH sent another calendar (year 1447 or 2569).
        DateOnly d => "DATE '" + d.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture) + "'",
        // #439: keep the fraction (NPS TIME holds microseconds), as DateTime does.
        TimeOnly t => "TIME '" + t.ToString("HH:mm:ss.ffffff", CultureInfo.InvariantCulture) + "'",
        DateTime dt => "TIMESTAMP '" + dt.ToString("yyyy-MM-dd HH:mm:ss.ffffff", CultureInfo.InvariantCulture) + "'",
        // #439: NPS TIMESTAMP has no time zone, and the server drops an
        // offset in timestamp text in silence: it stores another instant.
        // An offset of zero is UTC and has one clock time, so it binds. Any
        // other offset is refused, as the Python driver does (#406).
        DateTimeOffset dto when dto.Offset == TimeSpan.Zero
            => "TIMESTAMP '" + dto.UtcDateTime.ToString("yyyy-MM-dd HH:mm:ss.ffffff", CultureInfo.InvariantCulture) + "'",
        DateTimeOffset dto => throw new NotSupportedException(
            $"a DateTimeOffset parameter with offset {dto.Offset.ToString("c", CultureInfo.InvariantCulture)} has no NPS TIMESTAMP literal: "
            + "NPS TIMESTAMP has no time zone and would drop the offset. Convert it first, for example value.UtcDateTime"),
        // #439: the "c" format is culture invariant ([-][d.]hh:mm:ss[.fffffff]).
        TimeSpan ts => TextLiteral(ts.ToString("c", CultureInfo.InvariantCulture)),
        // #439: a byte[] sent its type name 'System.Byte[]' as text. Send it
        // as a binary hex literal (VARBINARY); a text column refuses it.
        byte[] bytes => "X'" + Convert.ToHexString(bytes) + "'",
        // #439: an enum binds as its number, not as its name.
        Enum e => " " + Convert.ToString(Convert.ChangeType(e, Enum.GetUnderlyingType(e.GetType()), CultureInfo.InvariantCulture), CultureInfo.InvariantCulture),
        string s => TextLiteral(s),
        char c => TextLiteral(c.ToString()),
        Guid g => TextLiteral(g.ToString("D", CultureInfo.InvariantCulture)),
        System.Numerics.BigInteger bi => " " + bi.ToString(CultureInfo.InvariantCulture),
        // #982: a SqlDecimal holds 38 digits exactly, as NUMERIC(38) does.
        // Its text has no culture: digits, '-' and '.'.
        System.Data.SqlTypes.SqlDecimal { IsNull: true } => "NULL",
        System.Data.SqlTypes.SqlDecimal sd => " " + sd.ToString(),
        // #439: an unknown type became ToString() of the thread culture, or
        // its type name. Refuse it: the caller must convert it.
        _ => throw new NotSupportedException(
            $"a parameter of type {v.GetType().FullName} has no SQL literal; convert it to a string, number, DateTime, DateOnly, TimeOnly, TimeSpan or byte[]"),
    };

    /// <summary>
    /// Quote a text value, doubling every embedded quote — and refuse an
    /// embedded NUL (GH #4).
    /// </summary>
    /// <remarks>
    /// The simple-query wire message is the SQL text followed by a single
    /// trailing NUL, so the appliance reads the statement as a C string. A NUL
    /// inside a parameter therefore TRUNCATES the query at that point: the
    /// server executes a prefix of what we built and silently drops the rest,
    /// including any trailing predicate (<c>... WHERE name = '&lt;param&gt;' AND
    /// deleted = false</c>). That is a NUL-truncation injection, not a display
    /// bug, so it is refused rather than escaped — a NUL has no representation
    /// in a Netezza string literal to escape it into.
    /// </remarks>
    internal static string TextLiteral(string s)
    {
        if (s.IndexOf('\0') >= 0)
        {
            throw new ArgumentException(
                "parameter value contains a NUL byte, which would truncate the query on the wire");
        }
        return "'" + s.Replace("'", "''") + "'";
    }
}
