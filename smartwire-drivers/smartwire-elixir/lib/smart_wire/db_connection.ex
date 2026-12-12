defmodule SmartWire.Query do
  @moduledoc """
  A SQL text for the `DBConnection` layer (#987). `statement` holds `?`
  placeholders; the driver binds the parameters by client-side literals (NPS
  has no server-side binds on this channel), with the rules of
  `SmartWire.query_params/3`: quotes doubled, a NUL byte refused before any
  byte is sent.
  """
  defstruct statement: nil, name: "", mark_dirty: false

  @type t :: %__MODULE__{statement: String.t(), name: String.t()}

  defimpl String.Chars do
    def to_string(%{statement: s}), do: s
  end
end

if Code.ensure_loaded?(DBConnection) do
  defimpl DBConnection.Query, for: SmartWire.Query do
    def parse(%{statement: s} = q, _opts) when is_binary(s), do: q
    def parse(%{mark_dirty: true} = q, _opts), do: q

    def parse(q, _opts),
      do: raise(ArgumentError, "the statement of #{inspect(q)} must be a binary")

    def describe(q, _opts), do: q

    # The parameters go to handle_execute/4, which builds the literals.
    def encode(_q, params, _opts) when is_list(params), do: params

    def encode(_q, params, _opts),
      do: raise(ArgumentError, "the parameters must be a list, got #{inspect(params)}")

    def decode(_q, result, _opts), do: result
  end

  defmodule SmartWire.Protocol do
    @moduledoc """
    The `DBConnection` behaviour of SmartWire (#987). Use it through
    `SmartWire.DB`, or directly with `DBConnection.start_link(SmartWire.Protocol, opts)`.

    Rules:

    - Every statement runs in a short-lived process of its own. When the
      caller exits during a statement, that process still reads the answer to
      its end, and `disconnect/2` cancels the statement and waits for it
      before it closes the socket: a close under a running query restarts NPS
      7.2 (#188).
    - Transactions: use `DBConnection.transaction/3`. A BEGIN, COMMIT,
      ROLLBACK, START, END or ABORT statement in a query is refused with no
      send. A query that still leaves a transaction open outside a
      `DBConnection` transaction is rolled back and is an error, so a pooled
      session never goes back to the pool in a transaction.
    - A statement that can change the session (SET, RESET, ALTER SESSION,
      CALL, EXEC, EXECUTE, CREATE TEMP, SELECT ... INTO TEMP, or any keyword
      that the driver does not know) makes the session "changed". The driver
      closes such a session after the statement, or at the end of its
      `DBConnection` transaction, and the pool opens a new one: the next
      borrower never gets a changed session. Statements of the
      `:after_connect` function do not count; put session settings there.
    - Values are typed (see `SmartWire.Types`). With `types: :text` every
      value is the text that `SmartWire.query/2` gives.
    """
    @behaviour DBConnection

    require Logger
    alias SmartWire.{Error, Query, Result}

    defstruct [:conn, :owner, managed: false, dirty: false, discard: nil, types: :elixir]

    # The options of the DB layer itself.
    @own_keys [:types, :statement_timeout]

    @doc false
    def own_keys, do: @own_keys

    @impl true
    def connect(opts) do
      # (#534) connect/1 of the core refuses unknown keys; DBConnection gives
      # its own pool options here too, so only the core keys go on.
      core =
        opts
        |> Keyword.take(SmartWire.connect_keys() -- [:timeout])
        |> Keyword.put(:timeout, Keyword.get(opts, :statement_timeout, 30_000))

      types = Keyword.get(opts, :types, :elixir)

      cond do
        types not in [:elixir, :text] ->
          {:error, %Error{message: "types must be :elixir or :text, got #{inspect(types)}"}}

        true ->
          case SmartWire.connect(core) do
            {:ok, c} -> {:ok, %__MODULE__{conn: c, owner: self(), types: types}}
            {:error, m} -> {:error, %Error{message: m}}
          end
      end
    rescue
      e -> {:error, e}
    end

    @impl true
    def checkout(s), do: {:ok, s}

    @impl true
    def ping(%{discard: why} = s) when why != nil, do: {:disconnect, discard_error(why), s}

    def ping(s) do
      case run(s, "SELECT 1") do
        {:ok, _} -> {:ok, s}
        {:error, e} -> {:disconnect, e, s}
      end
    end

    @impl true
    def disconnect(_err, %{conn: c}) do
      # SmartWire.close/1 cancels a statement that still runs in another
      # process and waits for its end before the close (#188, #816).
      try do
        SmartWire.close(c)
      rescue
        e in Error -> Logger.warning("smartwire: close: #{e.message}")
      end

      :ok
    end

    # ---- transactions ----------------------------------------------------

    @impl true
    def handle_begin(_opts, %{discard: why} = s) when why != nil,
      do: {:disconnect_and_retry, discard_error(why), s}

    def handle_begin(_opts, s) do
      case SmartWire.transaction_status(s.conn) do
        :active -> {:transaction, s}
        :failed -> {:error, s}
        :idle ->
          case run(s, "BEGIN") do
            {:ok, r} -> {:ok, r, %{s | managed: true}}
            {:error, e} -> {:disconnect, e, s}
          end
      end
    end

    @impl true
    def handle_commit(_opts, s) do
      case SmartWire.transaction_status(s.conn) do
        :idle -> {:idle, s}
        # DBConnection then calls handle_rollback/2: the server never commits
        # an aborted transaction.
        :failed -> {:error, s}
        :active ->
          case run(s, "COMMIT") do
            {:ok, r} -> {:ok, r, end_tx(s)}
            # (#254) a rolled-back or unknown COMMIT: the caller must see it.
            {:error, e} -> {:disconnect, e, end_tx(s)}
          end
      end
    end

    @impl true
    def handle_rollback(_opts, s) do
      case SmartWire.transaction_status(s.conn) do
        :idle -> {:idle, end_tx(s)}
        _ ->
          case run(s, "ROLLBACK") do
            {:ok, r} -> {:ok, r, end_tx(s)}
            {:error, e} -> {:disconnect, e, end_tx(s)}
          end
      end
    end

    @impl true
    def handle_status(_opts, %{discard: why} = s) when why != nil,
      do: {:disconnect_and_retry, discard_error(why), s}

    def handle_status(_opts, s) do
      case SmartWire.transaction_status(s.conn) do
        :idle -> {:idle, s}
        :active -> {:transaction, s}
        :failed -> {:error, s}
      end
    end

    # ---- queries -----------------------------------------------------------

    @impl true
    def handle_prepare(_q, _opts, %{discard: why} = s) when why != nil,
      do: {:disconnect_and_retry, discard_error(why), s}

    def handle_prepare(q, _opts, s), do: {:ok, q, s}

    @impl true
    def handle_close(_q, _opts, s), do: {:ok, %Result{}, s}

    @impl true
    def handle_execute(_q, _p, _opts, %{discard: why} = s) when why != nil,
      do: {:disconnect_and_retry, discard_error(why), s}

    # (#987) SmartWire.DB.mark_session_dirty/1: the caller knows that the
    # session changed in a way that the driver cannot see (a function with a
    # side effect on the session, for example). Nothing goes to the server.
    def handle_execute(%Query{mark_dirty: true} = q, _params, _opts, s),
      do: {:ok, q, %Result{}, mark_changed(s, true)}

    def handle_execute(%Query{statement: sql} = q, params, opts, s) do
      with {:ok, text} <- bind(sql, params),
           :ok <- refuse_tx_control(text),
           {:ok, conn} <- with_query_timeout(s.conn, opts) do
        changes = SmartWire.changes_session?(text)
        res = run(%{s | conn: conn}, text)
        after_statement(q, text, res, changes, s)
      else
        {:error, e} -> {:error, e, s}
      end
    end

    # (#1073) The :query_timeout option of one call, in seconds, replaces the
    # session value for that call only. 0 means no limit.
    defp with_query_timeout(conn, opts) do
      case Keyword.fetch(opts, :query_timeout) do
        :error -> {:ok, conn}
        # nil is "not given": a caller can pass the option on from its own options.
        {:ok, nil} -> {:ok, conn}
        {:ok, n} -> {:ok, SmartWire.put_query_timeout(conn, n)}
      end
    rescue
      e in ArgumentError -> {:error, %Error{message: e.message <> ". Nothing was sent."}}
    end

    # (#987, brief rule 8) The checks after a statement, in this order: a
    # lost connection, a transaction that a statement opened or ended in
    # place of DBConnection, a changed session.
    defp after_statement(q, _text, res, changes, s) do
      status = SmartWire.transaction_status(s.conn)

      cond do
        not SmartWire.open?(s.conn) ->
          {:disconnect, err_of(res, "the connection is closed"), s}

        not s.managed and status != :idle ->
          rb = run(s, "ROLLBACK")

          note =
            case rb do
              {:ok, _} -> "the driver rolled it back"
              {:error, e} -> "the ROLLBACK failed: #{e.message}"
            end

          e = %Error{message: "the statement left a transaction open outside DBConnection.transaction/3; " <>
                                note <> " (SQLSTATE 25000)", sqlstate: "25000"}

          if match?({:ok, _}, rb), do: {:error, e, s}, else: {:disconnect, e, s}

        s.managed and status == :idle ->
          {:disconnect,
           %Error{message: "the statement ended the transaction of DBConnection.transaction/3; " <>
                             "the driver closes the session (SQLSTATE 25000)", sqlstate: "25000"}, s}

        true ->
          s = mark_changed(s, changes)

          case res do
            {:ok, r} -> {:ok, q, decode(r, s), s}
            {:error, e} -> {:error, e, s}
          end
      end
    end

    # The session changed. In the :after_connect function the change is the
    # wanted setup. Outside a DBConnection
    # transaction the driver closes the session now: the answer is read to
    # its 'Z', so the close cannot hit a running query. In a transaction it
    # closes at the end of the transaction.
    defp mark_changed(s, false), do: s

    defp mark_changed(s, true) do
      cond do
        setup?(s) -> s
        s.managed -> %{s | dirty: true}
        true -> discard(s)
      end
    end

    # The :after_connect function runs in a task that the connection process
    # starts (DBConnection.Task), so its $callers list holds that process.
    defp setup?(%{owner: owner}), do: self() == owner or owner in (Process.get(:"$callers") || [])

    defp end_tx(%{dirty: true} = s), do: discard(%{s | managed: false, dirty: false})
    defp end_tx(s), do: %{s | managed: false}

    @discard_why "a statement changed the session (SET, CALL, CREATE TEMP and similar), so the driver " <>
                   "closed it and did not give it to the next borrower"

    defp discard(s) do
      try do
        SmartWire.close(s.conn)
      rescue
        _ -> :ok
      end

      %{s | discard: @discard_why, managed: false, dirty: false}
    end

    # A planned close, not a fault: DBConnection logs it at info level.
    defp discard_error(why), do: %DBConnection.ConnectionError{message: why, severity: :info}

    # ---- cursors (DBConnection.stream/4) ------------------------------------

    @impl true
    def handle_declare(_q, _p, _opts, %{discard: why} = s) when why != nil,
      do: {:disconnect, discard_error(why), s}

    def handle_declare(%Query{statement: sql} = q, params, opts, s) do
      with {:ok, text} <- bind(sql, params),
           :ok <- refuse_tx_control(text),
           :ok <- refuse_change(text),
           {:ok, conn} <- with_query_timeout(s.conn, opts) do
        try do
          # DBConnection keeps the cursor of the declare for every fetch, but
          # the stream state changes at each step: it lives in the process
          # dictionary of the process that holds the lease, under its ref.
          cur = SmartWire.cursor_open(conn, text, batch_size: opts[:max_rows] || opts[:batch_size] || 1000)
          Process.put({__MODULE__, :cur, cur.ref}, {cur, nil})
          {:ok, q, cur.ref, s}
        rescue
          e in Error -> {:error, e, s}
        end
      else
        {:error, e} -> {:error, e, s}
      end
    end

    @impl true
    def handle_fetch(_q, ref, _opts, s) do
      {cur, cols} = Process.get({__MODULE__, :cur, ref}) || raise(Error, message: "the stream is closed")
      {kind, items, cur} = SmartWire.cursor_next(cur)
      {cols, rows} = typed_items(items, cols, s)
      Process.put({__MODULE__, :cur, ref}, {cur, cols})
      {kind, %Result{columns: cols || [], rows: rows, num_rows: length(rows)}, s}
    rescue
      e in Error ->
        if SmartWire.open?(s.conn), do: {:error, e, s}, else: {:disconnect, e, s}
    end

    @impl true
    def handle_deallocate(_q, ref, _opts, s) do
      case Process.delete({__MODULE__, :cur, ref}) do
        {cur, _} -> SmartWire.cursor_close(cur)
        nil -> :ok
      end

      {:ok, %Result{}, s}
    rescue
      e in Error -> {:disconnect, e, s}
    end

    # A stream must not change the session: its end is not a statement end
    # that the driver can see. Run such a statement with execute.
    defp refuse_change(text) do
      if SmartWire.changes_session?(text),
        do: {:error, %Error{message: "a stream cannot run a statement that changes the session (SET, CALL, " <>
                                   "CREATE TEMP and similar); run it with a query. Nothing was sent."}},
        else: :ok
    end

    defp typed_items(items, cols, s) do
      {cols, rows} =
        Enum.reduce(items, {cols, []}, fn
          {:columns, c}, {_, acc} -> {c, acc}
          row, {c, acc} -> {c, [typed(row, c, s) | acc]}
        end)

      {cols, Enum.reverse(rows)}
    end

    # ---- helpers -------------------------------------------------------------

    defp bind(sql, []), do: {:ok, sql}

    defp bind(sql, params) do
      {:ok, SmartWire.interpolate(sql, params)}
    rescue
      e in Error -> {:error, e}
    end

    @tx_words ~w(BEGIN START COMMIT END ROLLBACK ABORT)

    defp refuse_tx_control(text) do
      case SmartWire.statement_keywords(text) do
        kws when is_list(kws) ->
          if Enum.any?(kws, &(&1 in @tx_words)),
            do: {:error, %Error{message: "a transaction statement (BEGIN, COMMIT, ROLLBACK and similar) is refused " <>
                                         "here; use DBConnection.transaction/3. Nothing was sent (SQLSTATE 25000)",
                                sqlstate: "25000"}},
            else: :ok

        # Not certain: the check after the statement decides.
        :unknown ->
          :ok
      end
    end

    # One statement in a process of its own: an exit of the caller does not
    # stop the read of the answer (#188). The process ends in bounded time:
    # the statement timeout and the drain deadline bound every read.
    defp run(s, sql) do
      parent = self()
      ref = make_ref()
      {pid, mon} = spawn_monitor(fn -> send(parent, {ref, SmartWire.run_multi(s.conn, sql)}) end)

      receive do
        {^ref, res} ->
          Process.demonitor(mon, [:flush])

          case res do
            {:ok, results} -> {:ok, SmartWire.pick(results)}
            {:error, %Error{} = e} -> {:error, e}
          end

        {:DOWN, ^mon, :process, ^pid, why} ->
          {:error, %Error{message: "the statement process stopped: #{inspect(why)}"}}
      end
    end

    defp decode(%Result{} = r, s) do
      rows = Enum.map(r.rows, &typed(&1, r.columns, s))
      n = if r.columns == [], do: max(r.update_count, 0), else: length(rows)
      %{r | rows: rows, num_rows: n}
    end

    defp typed(row, _cols, %{types: :text}), do: row
    defp typed(row, cols, _s), do: SmartWire.Types.decode_row(row, cols)

    defp err_of({:error, e}, _), do: e
    defp err_of(_, m), do: %Error{message: m}
  end

  defmodule SmartWire.DB do
    @moduledoc """
    SmartWire through `DBConnection` (#987): a pool, transactions, streams
    and typed values.

        {:ok, pool} = SmartWire.DB.start_link(host: "nps", database: "SALES",
                                              user: "u", password: "p", pool_size: 5)
        {:ok, r} = SmartWire.DB.query(pool, "SELECT id, amount FROM t WHERE id = ?", [7])
        {:ok, _} = SmartWire.DB.transaction(pool, fn conn ->
          SmartWire.DB.query!(conn, "INSERT INTO t VALUES (?, ?)", [8, Decimal.new("1.50")])
        end)

    Options: every option of `SmartWire.connect/1` except `:timeout`, every
    `DBConnection` start option, `:statement_timeout` (ms; the `:timeout` of
    the core driver: after it the driver cancels the statement and drains
    the answer, default 30000) and `:types` (`:elixir`, the default, or
    `:text`). `query/4` and `stream/4` take `query_timeout: seconds` for one
    call; it replaces the `query_timeout` session setting (#1073). An unknown option raises `ArgumentError` (#534).

    `DBConnection`'s own `:timeout` (default 15000 ms) bounds the whole call.
    Set it above `:statement_timeout` plus 20 s, so that the cancel and drain
    of the driver end first. When it fires anyway, the pool disconnects, and
    the driver cancels the statement and waits for its end before the close.
    """

    alias SmartWire.Query

    def start_link(opts) do
      check_keys!(opts)
      DBConnection.start_link(SmartWire.Protocol, opts)
    end

    def child_spec(opts) do
      check_keys!(opts)
      DBConnection.child_spec(SmartWire.Protocol, opts)
    end

    @doc false
    def check_keys!(opts) do
      known =
        SmartWire.connect_keys() ++ SmartWire.Protocol.own_keys() ++
          DBConnection.available_start_options() ++ DBConnection.available_connection_options()

      case for({k, _} <- opts, k not in known, do: k) do
        [] -> :ok
        bad -> raise ArgumentError, "unknown SmartWire.DB option(s): #{inspect(bad)}; nothing was started"
      end
    end

    @doc "Run `sql` with `?` parameters. `{:ok, %SmartWire.Result{}}` or `{:error, exception}`."
    def query(conn, sql, params \\ [], opts \\ []) do
      case DBConnection.prepare_execute(conn, %Query{statement: sql}, params, opts) do
        {:ok, _q, r} -> {:ok, r}
        {:error, _} = e -> e
      end
    end

    @doc "As `query/4`, but it raises on error."
    def query!(conn, sql, params \\ [], opts \\ []) do
      case query(conn, sql, params, opts) do
        {:ok, r} -> r
        {:error, e} -> raise e
      end
    end

    @doc """
    Tell the driver that the session changed in a way that it cannot see: a
    function or a procedure with a side effect on the session, for example.
    The driver closes the session after the call, or at the end of its
    `transaction/3`, and the pool opens a new one: the next borrower never
    gets the changed session. Nothing goes to the server.

    Call it on the connection of `transaction/3` or `DBConnection.run/3`,
    after the statement that changed the session. A call on the pool itself
    marks any one idle session, which is not useful.
    """
    def mark_session_dirty(conn, opts \\ []) do
      case DBConnection.execute(conn, %Query{mark_dirty: true}, [], opts) do
        {:ok, _q, _r} -> :ok
        {:error, _} = e -> e
      end
    end

    defdelegate transaction(conn, fun, opts \\ []), to: DBConnection
    defdelegate rollback(conn, reason), to: DBConnection

    @doc """
    A stream of `%SmartWire.Result{}` batches (`:max_rows` rows, default
    1000). Call it inside `transaction/3` or `DBConnection.run/3`. An early
    end reads the rest of the answer and drops it, with no cancel (#816).
    """
    def stream(conn, sql, params \\ [], opts \\ []),
      do: DBConnection.stream(conn, %Query{statement: sql}, params, opts)
  end
end
