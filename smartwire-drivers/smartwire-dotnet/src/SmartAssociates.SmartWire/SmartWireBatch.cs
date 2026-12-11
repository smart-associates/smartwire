using System.Data;
using System.Data.Common;
using System.Text;

namespace SmartAssociates.SmartWire;

/// <summary>
/// #982: a batch of commands that runs in one round trip. The driver
/// renders each command with its own parameters, joins the texts with ';'
/// and sends them as one multi-statement text (#155). The statements run in
/// order and the first error stops the batch: measured on NPS 7.2 and 11.2,
/// outside a transaction each statement before the error stays committed
/// and no statement after it runs. In a transaction (<see cref="Transaction"/>
/// or BeginTransaction) the error fails the transaction as for one command.
/// After ExecuteNonQuery or ExecuteScalar, each
/// <see cref="SmartWireBatchCommand.RecordsAffected"/> holds the count of
/// its own statements; it stays -1 (unknown) after an error, after
/// ExecuteReader, and when the server answer does not have one result for
/// each statement.
/// </summary>
public sealed class SmartWireBatch : DbBatch
{
    private SmartWireConnection? _conn;
    private readonly SmartWireBatchCommandCollection _cmds = new();
    private int? _timeout;
    private SmartWireCommand? _running;
    private int[] _stmts = Array.Empty<int>();

    public SmartWireBatch() { }
    public SmartWireBatch(SmartWireConnection connection, SmartWireTransaction? transaction = null)
    { _conn = connection; Transaction = transaction; }

    public new SmartWireBatchCommandCollection BatchCommands => _cmds;
    protected override DbBatchCommandCollection DbBatchCommands => _cmds;

    /// <summary>Seconds before the driver cancels the batch; 0 = no limit.
    /// The default is the session query_timeout of the connection, as for
    /// <see cref="SmartWireCommand.CommandTimeout"/>.</summary>
    public override int Timeout
    {
        get => _timeout ?? _conn?.SessionQueryTimeout ?? 0;
        set
        {
            if (value < 0 || value > int.MaxValue / 1000)
                throw new ArgumentOutOfRangeException(nameof(value), value, $"Timeout must be 0..{int.MaxValue / 1000} seconds");
            _timeout = value;
        }
    }

    public new SmartWireConnection? Connection { get => _conn; set => _conn = value; }
    protected override DbConnection? DbConnection
    {
        get => _conn;
        set => _conn = (SmartWireConnection?)value;
    }
    protected override DbTransaction? DbTransaction { get; set; }

    protected override DbBatchCommand CreateDbBatchCommand() => new SmartWireBatchCommand();

    /// <summary>Render and join the commands. Each text must be complete:
    /// an unterminated literal, identifier or comment would take the next
    /// command into it, so it is refused before anything is sent.</summary>
    private SmartWireCommand Build()
    {
        var conn = _conn ?? throw new InvalidOperationException("the batch has no connection");
        if (conn.State != ConnectionState.Open) throw new InvalidOperationException("the connection of the batch is not open");
        if (_cmds.Count == 0) throw new InvalidOperationException("the batch has no commands");
        var stmts = new int[_cmds.Count];
        var sb = new StringBuilder();
        for (int i = 0; i < _cmds.Count; i++)
        {
            var bc = _cmds[i];
            bc.RecordsAffectedValue = -1;
            if (bc.CommandType != CommandType.Text)
                throw new NotSupportedException($"batch command {i}: CommandType {bc.CommandType} is not supported; use Text");
            if (string.IsNullOrWhiteSpace(bc.CommandText))
                throw new InvalidOperationException($"batch command {i}: CommandText is empty: there is no SQL statement to run");
            SmartWireCommand.Scan(bc.CommandText);
            var one = new SmartWireCommand(bc.CommandText, conn);
            foreach (SmartWireParameter p in bc.Parameters) one.Parameters.Add(p);
            string sql = one.Render();
            stmts[i] = SmartWireConnection.StatementKeywords(sql).Count;
            if (stmts[i] == 0)
                throw new InvalidOperationException($"batch command {i} has no SQL statement (only blanks or comments)");
            sb.Append(sql);
            // A new line ends a trailing -- comment; ';' ends the statement.
            sb.Append(SmartWireConnection.EndsWithSeparator(sql) ? "\n" : "\n;\n");
        }
        _stmts = stmts;
        var cmd = new SmartWireCommand(sb.ToString(), conn) { Transaction = DbTransaction };
        if (_timeout is { } t) cmd.CommandTimeout = t;
        return _running = cmd;
    }

    /// <summary>Give each command the counts of its own statements.</summary>
    private void Assign(List<Protocol.NpsStatementResult> results)
    {
        if (results.Count != _stmts.Sum())
        {
            SessionSettings.Debug?.Invoke($"smartwire: the batch answer has {results.Count} results for {_stmts.Sum()} statements; RecordsAffected of each command stays -1");
            return;
        }
        int at = 0;
        for (int i = 0; i < _cmds.Count; i++)
        {
            _cmds[i].RecordsAffectedValue = (int)Math.Min(SmartWireCommand.AffectedRows(results.GetRange(at, _stmts[i])), int.MaxValue);
            at += _stmts[i];
        }
    }

    /// <summary>Review N4: -1 when no statement of the batch has a count
    /// (only SELECT or DDL), as DbBatch.ExecuteNonQuery of the other
    /// providers. 0 means that a statement with a count changed no row.</summary>
    private static int Total(List<Protocol.NpsStatementResult> results)
        => (int)Math.Min(SmartWireCommand.AffectedRows(results), int.MaxValue);

    /// <summary>The sum of the INSERT, UPDATE and DELETE counts of the batch; -1 when no statement has a count.</summary>
    public override int ExecuteNonQuery()
    {
        var r = Build().RunAll();
        Assign(r);
        return Total(r);
    }

    /// <summary>The first column of the first row of the first result set of the batch.</summary>
    public override object? ExecuteScalar()
    {
        var r = Build().RunAll();
        Assign(r);
        return SmartWireCommand.ScalarOf(r);
    }

    /// <summary>A reader over every result set of the batch, in order (NextResult).</summary>
    public new SmartWireDataReader ExecuteReader(CommandBehavior behavior = CommandBehavior.Default)
        => (SmartWireDataReader)ExecuteDbDataReader(behavior);

    protected override DbDataReader ExecuteDbDataReader(CommandBehavior behavior) => Build().ExecuteReader(behavior);

    public override async Task<int> ExecuteNonQueryAsync(CancellationToken cancellationToken = default)
    {
        var r = await Build().RunAllAsync(cancellationToken).ConfigureAwait(false);
        Assign(r);
        return Total(r);
    }

    public override async Task<object?> ExecuteScalarAsync(CancellationToken cancellationToken = default)
    {
        var r = await Build().RunAllAsync(cancellationToken).ConfigureAwait(false);
        Assign(r);
        return SmartWireCommand.ScalarOf(r);
    }

    protected override Task<DbDataReader> ExecuteDbDataReaderAsync(CommandBehavior behavior, CancellationToken cancellationToken)
        => ((DbCommand)Build()).ExecuteReaderAsync(behavior, cancellationToken);

    /// <summary>Check every command now (see <see cref="SmartWireCommand.Prepare"/>); nothing is sent.</summary>
    public override void Prepare()
    {
        var cmd = Build();
        if (SmartWireConnection.SetsDatestyle(cmd.CommandText))
            throw new SmartWireException(SmartWireConnection.DatestyleRefused);
    }

    public override Task PrepareAsync(CancellationToken cancellationToken = default)
    {
        if (cancellationToken.IsCancellationRequested) return Task.FromCanceled(cancellationToken);
        Prepare();
        return Task.CompletedTask;
    }

    /// <summary>Cancel the running batch (the same server cancel as SmartWireCommand.Cancel).</summary>
    public override void Cancel() => _running?.Cancel();
}

/// <summary>#982: one command of a <see cref="SmartWireBatch"/>.</summary>
public sealed class SmartWireBatchCommand : DbBatchCommand
{
    private readonly SmartWireParameterCollection _params = new();

    public SmartWireBatchCommand() { }
    public SmartWireBatchCommand(string commandText) => CommandText = commandText;

    [System.Diagnostics.CodeAnalysis.AllowNull]
    public override string CommandText { get; set; } = "";
    public override CommandType CommandType { get; set; } = CommandType.Text;
    internal int RecordsAffectedValue = -1;
    /// <summary>The INSERT, UPDATE and DELETE count of this command's
    /// statements after the batch ran; -1 when unknown (see SmartWireBatch).</summary>
    public override int RecordsAffected => RecordsAffectedValue;
    public new SmartWireParameterCollection Parameters => _params;
    protected override DbParameterCollection DbParameterCollection => _params;
    public override bool CanCreateParameter => true;
    public override DbParameter CreateParameter() => new SmartWireParameter();
}

/// <summary>#982: the commands of a <see cref="SmartWireBatch"/>.</summary>
public sealed class SmartWireBatchCommandCollection : DbBatchCommandCollection
{
    private readonly List<SmartWireBatchCommand> _list = new();

    private static SmartWireBatchCommand Cast(DbBatchCommand c) => c as SmartWireBatchCommand
        ?? throw new InvalidCastException($"a SmartWireBatch holds SmartWireBatchCommand only, not {c?.GetType().Name ?? "null"}");

    public override int Count => _list.Count;
    public override bool IsReadOnly => false;
    public new SmartWireBatchCommand this[int index] { get => _list[index]; set => _list[index] = value; }
    public override void Add(DbBatchCommand item) => _list.Add(Cast(item));
    public override void Clear() => _list.Clear();
    public override bool Contains(DbBatchCommand item) => item is SmartWireBatchCommand c && _list.Contains(c);
    public override void CopyTo(DbBatchCommand[] array, int arrayIndex)
    {
        for (int i = 0; i < _list.Count; i++) array[arrayIndex + i] = _list[i];
    }
    public override IEnumerator<DbBatchCommand> GetEnumerator() => ((IEnumerable<DbBatchCommand>)_list).GetEnumerator();
    public override int IndexOf(DbBatchCommand item) => item is SmartWireBatchCommand c ? _list.IndexOf(c) : -1;
    public override void Insert(int index, DbBatchCommand item) => _list.Insert(index, Cast(item));
    public override bool Remove(DbBatchCommand item) => item is SmartWireBatchCommand c && _list.Remove(c);
    public override void RemoveAt(int index) => _list.RemoveAt(index);
    protected override DbBatchCommand GetBatchCommand(int index) => _list[index];
    protected override void SetBatchCommand(int index, DbBatchCommand batchCommand) => _list[index] = Cast(batchCommand);
}
