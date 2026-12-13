# The other source files of the driver that this file calls. Under Mix the
# compiler has them (Code.ensure_compiled/1 waits for each). A plain
# `elixir script.exs` that loads only this file gets them here, so that such
# a script needs no list of files.
for {mod, file} <- [{SmartWire.Dbos, "smart_wire/dbos.ex"}, {SmartWire.Json, "smart_wire/json.ex"},
                    {SmartWire.Session, "smart_wire/session.ex"},
                    {SmartWire.Kerberos, "smart_wire/kerberos.ex"}] do
  case Code.ensure_compiled(mod) do
    {:module, _} -> :ok
    _ -> Code.require_file(file, __DIR__)
  end
end

defmodule SmartWire do
  @moduledoc """
  Smart Associates pure-Elixir driver for IBM Netezza (NPS).

  Implements the NPS wire protocol directly over `:gen_tcp` (upgraded in
  place by `:ssl` when the appliance negotiates TLS) using only what ships
  with Erlang/OTP — no ODBC, no NIFs, no hex dependencies, builds fully
  offline.

  Ported from Smart Associates' fully-debugged JDBC/Rust/.NET/Perl/Ruby
  drivers and verified live against NPS 7.2 (CP_VERSION 3, MD5 auth) and
  NPS 11.2 (CP_VERSION 5, SHA-256 auth). Every framing rule was confirmed
  by raw wire capture — see the program's PROTOCOL.md.

      {:ok, conn} = SmartWire.connect(host: "nps-host", database: "DEVELOPMENT",
                                    user: "admin", password: "secret")

      {:ok, res} = SmartWire.query(conn, "SELECT id, name FROM customers")
      # res.columns :: [{name, oid}] ; res.rows :: [[String | nil]]

      {:ok, res} = SmartWire.query_params(conn,
        "SELECT * FROM customers WHERE name = ?", ["O'Brien"])

      {:ok, n} = SmartWire.execute(conn, "UPDATE customers SET active = false")

  The connection is a plain struct used from one process at a time (the
  protocol is strictly request/response). Wrap it in your own GenServer or
  pool if you need shared access.
  """

  defmodule Error do
    @moduledoc """
    The server's error text (or a clear client-side message) verbatim.

    `sqlstate` (#817): NPS sends no SQLSTATE, so the driver maps the server
    text with the rows of `error-rules.json` (a copy of the Python driver's
    file), as the Python driver does: the first active row in `rule_order`
    whose `match` is in the text, case ignored. `rule` is the `rule_order`
    of that row. With no match both are nil. The message is never changed.
    """
    defexception [:message, :sqlstate, :rule]

    # WHY compile time: OTP 26 has no JSON module and the driver has no
    # dependencies. The file has one rule per line, so a strict line regex
    # reads it. A row that the regex cannot read stops the compile: a silent
    # short table would map fewer errors and nobody would see it.
    @rules_path Path.join(__DIR__, "smart_wire/error-rules.json")
    @external_resource @rules_path
    @rules_text File.read!(@rules_path)
    @rules (for [_, order, active, match, code] <-
                  Regex.scan(
                    ~r/"rule_order":\s*(\d+),\s*"is_active":\s*(true|false),\s*"match":\s*"((?:[^"\\]|\\.)*)",\s*"sqlstate":\s*"([^"]*)"/,
                    @rules_text
                  ) do
              {String.to_integer(order), active == "true",
               match |> String.replace("\\\"", "\"") |> String.replace("\\\\", "\\") |> String.downcase(),
               code}
            end)
           |> Enum.sort_by(&elem(&1, 0))
    if length(@rules) != length(Regex.scan(~r/"rule_order"/, @rules_text)),
      do: raise("error-rules.json: a row does not have the expected form")

    @doc false
    def rules, do: @rules

    @doc "The `{sqlstate, rule_order}` for a server text, or `{nil, nil}` (#817)."
    def map_sqlstate(text) when is_binary(text) do
      low = String.downcase(text)

      case Enum.find(@rules, fn {_, active, m, _} -> active and String.contains?(low, m) end) do
        {order, _, _, code} -> {code, order}
        nil -> {nil, nil}
      end
    end

    @doc false
    def server(text) do
      {code, rule} = map_sqlstate(text)
      %__MODULE__{message: text, sqlstate: code, rule: rule}
    end
  end

  defmodule Result do
    @moduledoc """
    A decoded result set. `columns` is a list of `{name, type_oid}`; `rows`
    holds lists of `String.t() | nil` (nil = SQL NULL) rendered exactly as
    the appliance's text format. `update_count` carries the affected-row
    count for DML (-1 when the command tag had none). `notices` holds the
    NOTICE texts that the server sent for the statement, oldest first, at
    most the last 100 (#1073, contract 9.7). `command_tag` is the command
    tag of the statement, for example `"INSERT 0 5"` or `"SELECT"` (NPS sends
    no count with SELECT), or `nil` when the server sent none. For the
    result of `query/2` it is the tag of the last statement of the text
    (contract section 6, the status message).
    """
    defstruct columns: [], rows: [], update_count: -1, num_rows: nil, notices: [], command_tag: nil
  end

  defstruct [:transport, :sock, :host, :database, :user, :local_data_dir,
             :unload_overwrite, :unload_timestamp, :port, :peer, :backend, :state, timeout: 30_000,
             drain_timeout: 60_000, char_varchar_encoding: :latin9,
             # (#1063) :auto, :utf8 or :latin9; (#1073) seconds, 0 = no limit
             json_encoding: :auto, query_timeout: 0]

  # ---- HSV2 handshake opcodes / auth codes / the master key ----------------

  @hsv2_client_begin 1
  @hsv2_db 2
  @hsv2_user 3
  @hsv2_remote_pid 6
  @hsv2_client_type 8
  @hsv2_protocol 9
  @hsv2_ssl_negotiate 11
  @hsv2_ssl_connect 12
  @hsv2_64bit_varlena 17
  @hsv2_client_done 1000
  @cp_version_5 5

  require Logger

  # THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
  # client type and the appliance treats us as trusted on EVERY generation —
  # external tables, describes and decoding all work through one code path.
  # This driver announces ODBC (2); use REMOTESOURCE 'odbc' in SQL.
  @client_type_odbc 2

  # (#1024) The CLIENT_VERSION that every SmartWire driver announces.
  @client_version "Release 12.0.5.0"

  @doc false
  def client_version, do: @client_version

  @no_key_msg "query_timeout is set but the server sent no cancel key, so the driver cannot enforce it"
  @max_notices 100

  @auth_req_ok 0
  @auth_req_password 3
  @auth_req_md5 5
  @auth_req_sha256 6

  # external-table block protocol statuses
  @extab_data 1
  @extab_error 2
  @extab_done 3

  # #292: the answer to a load that the client cannot finish. NPS reads exactly
  # 8 bytes after the int32 status, whatever the int16 lengths in them say. A
  # longer frame made the server read byte 13 as a new command ("Socket command
  # type g unknown") and end the session. This frame (status, int16 2 "ER",
  # int16 2 "OR") gets 'x', 'e', 'E', 'Z' and the session stays usable (live,
  # NPS 11.2 and 7.2, as Python PR #306). The server never sees the path or the
  # error text (#51): the local reason stays in the local error.
  @extab_error_frame <<0, 0, 0, 2, 0, 2, "ER", 0, 2, "OR">>

  # (#44) Largest external-table block size the client accepts; matches C.
  @ext_max_block_size 16 * 1024 * 1024

  # ---- public API ------------------------------------------------------------

  # (#534) Every key that connect/1 reads. A key that is not here is a typo or
  # an option of another driver: it was ignored, so `ssl_verfy: "full"` or
  # `securitylevl: 3` connected with no certificate check and no error.
  @connect_keys [:host, :port, :database, :user, :password, :security_level,
                 :require_forward_secrecy, :local_data_dir, :unload_overwrite, :unload_timestamp, :timeout,
                 :drain_timeout, :tcp_keepalive, :tcp_keepalive_idle, :tcp_keepalive_interval,
                 :tcp_keepalive_count,
                 :ssl_verify, :ssl_root_cert, :char_varchar_encoding,
                 :json_encoding, :session, :kerberos, :on_connect]

  @doc false
  def connect_keys, do: @connect_keys

  @doc false
  def unknown_option_error(opts) do
    case for({k, _} <- opts, k not in @connect_keys, do: k) do
      [] ->
        :ok

      unknown ->
        parts =
          Enum.map(unknown, fn k ->
            best = Enum.max_by(@connect_keys, &String.jaro_distance(to_string(&1), to_string(k)))
            hint =
              if String.jaro_distance(to_string(best), to_string(k)) >= 0.8,
                do: " (did you mean #{inspect(best)}?)", else: ""
            inspect(k) <> hint
          end)

        {:error, "unknown connect option#{if length(unknown) > 1, do: "s"}: " <>
                   Enum.join(parts, ", ") <> "; nothing was sent"}
    end
  end

  @doc """
  Open a connection. Options: `:host` (required), `:database` (required),
  `:user` (required), `:password` (required), `:port` (default 5480),
  `:security_level` (0 prefer unsecured [default], 1 only unsecured,
  2 prefer TLS, 3 only TLS; any other value returns `{:error, message}` before
  any network I/O, #238), `:local_data_dir` (default none),
  `:unload_overwrite` (default false: an unload refuses an existing file, #656),
  `:unload_timestamp` (default false: a taken unload name goes to NAME.YYYYMMDD-HHMMSS), `:timeout`
  (milliseconds a read may wait, default 30_000),
  `:require_forward_secrecy` (default false), `:ssl_verify` and
  `:ssl_root_cert`. An unknown key returns `{:error, message}` before any network
  I/O (#534), with a "did you mean" hint when a known key is close.

  TCP keepalive (#257): NPS sends no signal when a connection dies, and the
  OS default (7200 s idle on Linux) leaves a dead peer of an idle connection
  unknown for over 2 hours. Keepalive is on by default: `:tcp_keepalive`
  (default true), `:tcp_keepalive_idle` (seconds before the first probe,
  default 60), `:tcp_keepalive_interval` (seconds between probes, default 15)
  and `:tcp_keepalive_count` (probes, default 4). A dead peer is then found in
  about 2 minutes. Each timer is an integer 1..32767 (count 1..127); any other
  value returns `{:error, message}` before any network I/O. The three timers
  are set on Linux (`TCP_KEEPIDLE`, `TCP_KEEPINTVL`, `TCP_KEEPCNT`) and on
  macOS (`TCP_KEEPALIVE`, `TCP_KEEPINTVL`, `TCP_KEEPCNT`). On Windows and
  other systems only `SO_KEEPALIVE` is set: the OS default timers apply.

  Timeout and cancel (#188): when a statement runs longer than `:timeout`,
  the driver does not close the socket (NPS 7.2 restarts when a client
  closes mid-query). It sends the NPS cancel request on a new connection,
  reads the answer to its end within 10 s, rolls back a transaction that a
  cancelled `BEGIN` or `COMMIT` left open, and returns
  `{:error, "timeout: ..."}`. Only if that fails does it close the
  connection. `cancel/1` stops a running statement from another process.

  `:require_forward_secrecy` (#134): NPS 7.2 negotiates TLS 1.2 with RSA key
  exchange (`AES256-SHA256`), so a recorded session can be decrypted later with
  the server's RSA key. With `false` the driver connects and logs one
  `Logger.warning` per such connection. With `true` the driver closes the
  socket before any authentication byte and returns `{:error, message}` that
  names the protocol and cipher. The option also needs a TLS session: with it,
  `:security_level` 0 asks for TLS as level 2 does, level 1 returns
  `{:error, message}` before any network I/O, and a server that declines TLS
  is refused before any authentication byte. A non-boolean value raises
  `ArgumentError`.

  `:local_data_dir` confines the client files an external-table statement may
  read, write or log to: the server names each file, so with no directory set a
  spoofed appliance can name any file this process can reach. When set, every
  path the server names must resolve (parent directory by realpath, then the
  file name) to a location inside that directory; anything else is refused,
  nothing is read or written, and the statement fails with `{:error, message}`
  once the server is ready again. The directory must exist.

  `:char_varchar_encoding` (#954) selects how the driver decodes CHAR,
  VARCHAR and VARFIXEDCHAR values of a table row: `"latin9"` (default,
  ISO-8859-15), `"latin1"` (ISO-8859-1) or `"utf8"`. The spellings `latin9`,
  `latin-9`, `iso-8859-15`, `latin1`, `latin`, `iso-8859-1`, `utf8` and
  `utf-8` are accepted as a string or an atom, case ignored. Any other value
  returns `{:error, message}` before any network I/O. An untyped literal
  (DBOS type 18) decodes as VARCHAR. NCHAR and NVARCHAR are always UTF-8.
  JSON, JSONB and JSONPATH follow `:json_encoding`. A row of a query with
  no FROM comes as text in the session encoding (UTF-8), and the option
  does not apply to it. Bytes
  that are not valid UTF-8 in a UTF-8 value (#1003), or in a CHAR or VARCHAR
  value under `utf8`, make the call return
  `{:error, message}` (SQLSTATE 22021) that names the column. The driver
  first reads the rest of the answer and sends no cancel request, so the
  connection stays open. The server ran the whole SQL text. The decode error
  does not fail an open transaction. When the server also sends an error in
  the rest of the answer, the error has the server text and its SQLSTATE,
  and the transaction is failed. In `stream/3`, the rows before the bad
  value come first, and the error comes when the caller asks for the bad
  row: a caller that stops before it gets no error.

  `:json_encoding` (#1063) selects the decode of JSON, JSONB and JSONPATH:
  `auto` (the default: UTF-8 when the bytes are valid UTF-8, else LATIN9,
  never an error), `utf8` (strict, SQLSTATE 22021) or `latin9`.

  `:session` (#1073) is a map or a keyword list of session settings from
  the settings catalog, for example `session: %{time_zone: "UTC",
  query_timeout: 600}`. See `SmartWire.Session`. The driver applies each
  setting as one statement after the login; a refused setting fails
  `connect/1`.

  `:kerberos` (#1072): `true` logs in with the Kerberos ticket of this
  user, through the helper program of `SmartWire.Kerberos`. The driver
  requires mutual authentication and never sends a password; `:password`
  must then be absent.
  """
  @fs_needs_tls "require_forward_secrecy needs a TLS session, but the server declined TLS " <>
                  "(or the security level allows cleartext); the connection was closed before authentication."

  def connect(opts) do
    with :ok <- unknown_option_error(opts),
         :ok <- unload_overwrite_error(opts),
         {:ok, enc} <- char_varchar_encoding(opts),
         {:ok, jenc} <- json_encoding(opts),
         :ok <- kerberos_error(opts),
         :ok <- on_connect_error(opts),
         do:
           opts
           |> Keyword.put(:char_varchar_encoding, enc)
           |> Keyword.put(:json_encoding, jenc)
           |> connect_checked()
           |> run_on_connect(Keyword.get(opts, :on_connect))
  end

  # (contract section 6, on_connect) A function of one argument, the new
  # connection. It is checked before any network I/O.
  defp on_connect_error(opts) do
    case Keyword.get(opts, :on_connect) do
      nil -> :ok
      f when is_function(f, 1) -> :ok
      other -> {:error, "on_connect must be a function that takes the connection, got #{inspect(other)}; nothing was sent"}
    end
  end

  # The callback runs after the login and before connect/1 returns, for
  # example to set the session up. WHY the close: a half set-up session must
  # never reach the caller.
  #
  # - It raises, throws or exits: the driver closes the connection and raises
  #   again.
  # - It returns {:error, reason}: the driver closes the connection and
  #   returns {:error, message}. A bare `SmartWire.query/2` as the last
  #   expression returns that tuple on a failure, and it must not read as
  #   success.
  # - It leaves a transaction open: the driver closes the connection and
  #   returns an error. The first statement of the caller would join that
  #   transaction, and a pool would roll the set-up back.
  defp run_on_connect({:ok, conn}, f) when is_function(f, 1) do
    result =
      try do
        f.(conn)
      catch
        kind, reason ->
          stack = __STACKTRACE__
          close_after_on_connect(conn)
          :erlang.raise(kind, reason, stack)
      end

    cond do
      match?({:error, _}, result) ->
        close_after_on_connect(conn)
        {:error, "on_connect failed: " <> error_text(elem(result, 1))}

      tx_open?(conn) or tx_failed?(conn) ->
        close_after_on_connect(conn)
        {:error, "on_connect left a transaction open: send COMMIT or ROLLBACK in on_connect"}

      true ->
        {:ok, conn}
    end
  end

  defp run_on_connect(other, _f), do: other

  defp error_text(%{message: m}) when is_binary(m), do: m
  defp error_text(t) when is_binary(t), do: t
  defp error_text(other), do: inspect(other)

  defp close_after_on_connect(conn) do
    close(conn)
  rescue
    e -> Logger.warning("smartwire: on_connect failed, and the close of the connection failed too: " <> Exception.message(e))
  end

  # (#1063, contract 9.11) auto (default), utf8 or latin9, as a string or an
  # atom, case ignored. An unknown value is an error before any network I/O.
  @json_encodings %{"auto" => :auto, "utf8" => :utf8, "utf-8" => :utf8, "latin9" => :latin9,
                    "latin-9" => :latin9, "iso-8859-15" => :latin9}

  defp json_encoding(opts) do
    case Keyword.fetch(opts, :json_encoding) do
      :error ->
        {:ok, :auto}

      {:ok, v} ->
        name = if is_binary(v) or (is_atom(v) and v != nil), do: String.downcase(to_string(v))

        case Map.fetch(@json_encodings, name) do
          {:ok, enc} -> {:ok, enc}
          :error -> {:error, "invalid json_encoding #{inspect(v)}; allowed values: auto (default), utf8, latin9; nothing was sent"}
        end
    end
  end

  # (#1072) Only a boolean. With kerberos: true the driver never sends a
  # password, so a password next to it is a contradiction: refuse it, and
  # never choose one of the two in silence.
  defp kerberos_error(opts) do
    case Keyword.get(opts, :kerberos, false) do
      false ->
        :ok

      true ->
        if Keyword.get(opts, :password) in [nil, ""],
          do: :ok,
          else: {:error, "kerberos: true and a password cannot both be given: with Kerberos the driver " <>
                           "never sends a password; nothing was sent"}

      v ->
        {:error, "kerberos must be true or false, got #{inspect(v)}; nothing was sent"}
    end
  end

  # (#954) The spellings of the Python driver, case ignored. An unknown value
  # is an error before any network I/O: a silent fall back to LATIN9 would
  # give wrong characters with no sign.
  @char_encodings %{"latin9" => :latin9, "latin-9" => :latin9, "iso-8859-15" => :latin9,
                    "latin1" => :latin1, "latin" => :latin1, "iso-8859-1" => :latin1,
                    "utf8" => :utf8, "utf-8" => :utf8}

  defp char_varchar_encoding(opts) do
    case Keyword.fetch(opts, :char_varchar_encoding) do
      :error ->
        {:ok, :latin9}

      {:ok, v} ->
        name = if is_binary(v) or (is_atom(v) and v != nil), do: String.downcase(to_string(v))

        case Map.fetch(@char_encodings, name) do
          {:ok, enc} ->
            {:ok, enc}

          :error ->
            {:error,
             "invalid char_varchar_encoding #{inspect(v)}; allowed values: latin9 (default), " <>
               "latin-9, iso-8859-15, latin1, latin, iso-8859-1, utf8, utf-8; nothing was sent"}
        end
    end
  end

  # (#656) Only a boolean is accepted. A string such as "true" read as false
  # in silence, so the caller believed the replace was on.
  defp unload_overwrite_error(opts) do
    Enum.find_value([:unload_overwrite, :unload_timestamp], :ok, fn k ->
      case Keyword.get(opts, k, false) do
        v when is_boolean(v) -> nil
        v -> {:error, "#{k} must be true or false, got #{inspect(v)}; nothing was sent"}
      end
    end)
  end

  defp connect_checked(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.get(opts, :port, 5480)
    database = Keyword.fetch!(opts, :database)
    user = Keyword.fetch!(opts, :user)
    kerberos = Keyword.get(opts, :kerberos, false) == true
    # With Kerberos there is no password: nil can never be sent.
    password = if kerberos, do: nil, else: Keyword.fetch!(opts, :password)
    level = Keyword.get(opts, :security_level, 0)

    require_fs = Keyword.get(opts, :require_forward_secrecy, false)

    unless is_boolean(require_fs) do
      raise ArgumentError,
            "require_forward_secrecy must be true or false, got " <>
              inspect(Keyword.get(opts, :require_forward_secrecy))
    end

    # #134: the option needs TLS. Level 1 (only unsecured) never asks for it:
    # refuse before any I/O. Level 0 asks for TLS like level 2.
    # (#752) A certificate check (:ssl_verify ca/full or :ssl_root_cert) needs
    # TLS the same way: at level 0 the server answers 'N' to the unsecured
    # preference, so ask for TLS like level 2. Level 1 is refused below.
    cert_check = tls_verification_requested?(opts)
    level = if (require_fs or cert_check) and level == 0, do: 2, else: level

    # (#238) Only 0..3 exist. Any other value went to the server as is (-1 as
    # 0xFFFFFFFF), after the TCP connect and the database name. Refuse it
    # before any network I/O, with a reason the caller can act on.
    level_ok =
      if level in 0..3 and is_integer(level),
        do: :ok,
        else: {:error, "security_level must be 0, 1, 2 or 3, got #{inspect(level)}; nothing was sent"}

    # (#755) :gen_tcp.connect/4 crashes with function_clause on a port outside
    # 0..65535, and that crash term came back as the error. Port 0 is not a
    # server port. Refuse here, before any network I/O, with a plain text.
    port_ok =
      if is_integer(port) and port in 1..65535,
        do: :ok,
        else: {:error, "port must be an integer from 1 to 65535 (got #{inspect(port)}); nothing was sent"}

    # (#257) Checked before any network I/O, as the security level.
    with :ok <- port_ok,
         :ok <- level_ok,
         :ok <- if(require_fs and level == 1, do: {:error, @fs_needs_tls}, else: :ok),
         # (#752) Level 1 never asks for TLS, so a certificate check contradicts
         # it: a configuration error before any network I/O. Before, the server
         # answered 'N' and the error blamed an on-path attacker.
         :ok <-
           if(cert_check and level == 1,
             do:
               {:error,
                "ssl_verify or ssl_root_cert needs TLS, but security_level=1 allows only " <>
                  "cleartext; use security_level 2 or 3, or remove the certificate setting. " <>
                  "No connection was opened."},
             else: :ok
           ),
         {:ok, keepalive_opts} <- keepalive_options(opts),
         # (#1073) The session settings of every source, checked before any
         # network I/O: a refused file or a bad value never costs a login.
         {:ok, sess} <- SmartWire.Session.resolve(host, port, database, Keyword.get(opts, :session)),
         {:ok, sock} <-
           :gen_tcp.connect(String.to_charlist(host), port,
             [:binary, active: false, nodelay: true] ++ keepalive_opts, 10_000) do
      # #188: the cancel request dials the connected peer address, not a new
      # DNS lookup (no deadline; round-robin DNS can reach another server).
      peer = case :inet.peername(sock) do {:ok, p} -> p; _ -> nil end

      conn = %__MODULE__{transport: :gen_tcp, sock: sock, host: host, peer: peer,
                         database: database, user: user,
                         local_data_dir: Keyword.get(opts, :local_data_dir),
                         # (#656) only an explicit true replaces an existing unload file
                         unload_overwrite: Keyword.get(opts, :unload_overwrite) == true,
                         # (#656) a taken unload name gets a time stamp; off by default
                         unload_timestamp: Keyword.get(opts, :unload_timestamp) == true,
                         port: port, timeout: Keyword.get(opts, :timeout, 30_000),
                         # (#816, owner 2026-12-09) the no-data limit of the drain
                         # after an early end of a stream, in ms
                         drain_timeout: Keyword.get(opts, :drain_timeout, 60_000),
                         # (#954) checked in connect/1: :latin9, :latin1 or :utf8
                         char_varchar_encoding: Keyword.fetch!(opts, :char_varchar_encoding),
                         json_encoding: Keyword.fetch!(opts, :json_encoding),
                         query_timeout: sess.query_timeout || 0,
                         # running statement number, cancels in flight, statement counter,
                         # and (#237) the transaction state: open (1/0), failed (1/0);
                         # (#816) stream open, close asked by another process,
                         # and that close's drain failed;
                         # (#1068, contract 9.10.1) 9: the run whose reader waits
                         # on the server, 10: the run of a held cancel, 11: the
                         # run whose cancel went out (or minus the run whose
                         # answer is complete), 12: the run that sends an
                         # external-table file, 13: a late 'E' can still come,
                         # 14: a transaction/2 block runs (COMMIT, ROLLBACK and
                         # BEGIN text is refused, contract section 6)
                         state: :atomics.new(14, signed: true)}
      try do
        {:ok, do_connect(conn, user, password, level, opts, sess)}
      rescue
        e in Error ->
          close(conn)
          {:error, e.message}
      end
    end
  end

  # (#257) The keepalive socket options. SO_KEEPALIVE alone waits for the OS
  # default idle time (7200 s on Linux) before the first probe, so a dead NPS
  # stayed unknown on an idle connection for over 2 hours. The three timers
  # have no gen_tcp option before OTP 27, so they go as raw setsockopt calls
  # (level 6 = IPPROTO_TCP; the number of each option depends on the OS). The
  # bounds are the Linux limits: a larger value would fail after the connect.
  @keepalive_timers [
    {:tcp_keepalive_idle, 60, 32767},
    {:tcp_keepalive_interval, 15, 32767},
    {:tcp_keepalive_count, 4, 127}
  ]

  defp parse_bool_option(v) when is_boolean(v), do: v

  defp parse_bool_option(v) when is_binary(v) do
    case String.downcase(String.trim(v)) do
      t when t in ["true", "1", "yes", "on"] -> true
      f when f in ["false", "0", "no", "off"] -> false
      _ -> v
    end
  end

  defp parse_bool_option(v), do: v

  @doc false
  def keepalive_options(opts, os \\ :os.type()) do
    # (#450) A bool, or the text true/false/1/0/yes/no/on/off in any case (a
    # value from a config file or the environment). Anything else is refused.
    on = parse_bool_option(Keyword.get(opts, :tcp_keepalive, true))

    if not is_boolean(on) do
      {:error, "tcp_keepalive must be true or false, got #{inspect(on)}; nothing was sent"}
    else
      vals =
        Enum.map(@keepalive_timers, fn {name, default, top} ->
          v = Keyword.get(opts, name, default)

          if is_integer(v) and v >= 1 and v <= top,
            do: {:ok, v},
            else: {:error, "#{name} must be an integer from 1 to #{top}, got #{inspect(v)}; nothing was sent"}
        end)

      case Enum.find(vals, &match?({:error, _}, &1)) do
        {:error, _} = e ->
          e

        nil when not on ->
          {:ok, []}

        nil ->
          [{:ok, idle}, {:ok, intvl}, {:ok, cnt}] = vals
          # (#336) Windows cannot set the three timers here. Say so once per VM,
          # so an operator knows the OS default timers apply. A silent fallback
          # hid that the dead-peer detection time was not the configured one.
          if match?({:win32, _}, os), do: warn_windows_keepalive_once()
          {:ok, [keepalive: true] ++ keepalive_raw(os, idle, intvl, cnt)}
      end
    end
  end

  # IPPROTO_TCP is 6. Linux: TCP_KEEPIDLE 4, TCP_KEEPINTVL 5, TCP_KEEPCNT 6.
  # macOS: TCP_KEEPALIVE (idle) 0x10, TCP_KEEPINTVL 0x101, TCP_KEEPCNT 0x102.
  # Windows and others: only SO_KEEPALIVE; the OS default timers apply.
  defp keepalive_raw({:unix, :linux}, idle, intvl, cnt),
    do: [{:raw, 6, 4, <<idle::native-32>>}, {:raw, 6, 5, <<intvl::native-32>>}, {:raw, 6, 6, <<cnt::native-32>>}]

  defp keepalive_raw({:unix, :darwin}, idle, intvl, cnt),
    do: [{:raw, 6, 0x10, <<idle::native-32>>}, {:raw, 6, 0x101, <<intvl::native-32>>}, {:raw, 6, 0x102, <<cnt::native-32>>}]

  defp keepalive_raw(_os, _idle, _intvl, _cnt), do: []

  # (#336) One warning per VM. The flag lives in persistent_term, so many
  # connections do not repeat the line.
  defp warn_windows_keepalive_once do
    unless :persistent_term.get({__MODULE__, :win_keepalive_warned}, false) do
      :persistent_term.put({__MODULE__, :win_keepalive_warned}, true)

      Logger.warning(
        "smartwire: TCP keepalive on Windows uses the OS default timers; " <>
          "tcp_keepalive_idle, tcp_keepalive_interval and tcp_keepalive_count are not applied"
      )
    end

    :ok
  end

  @doc """
  Fetch the certificate an appliance presents, as PEM — the bootstrap step for
  `ssl_verify: "ca"`.

  Pinning needs the appliance certificate in a local file, and the documented way
  to get one is to copy `<data-dir>/security/server-cert.pem` off the appliance,
  which needs shell access most callers do not have. This retrieves it over the
  connection they already have, so the whole flow is:

      {:ok, pem} = SmartWire.fetch_peer_certificate(host: "nzhost", database: "DEVELOPMENT",
                                                    user: "admin", password: "...")
      File.write!("/etc/smartwire/nzhost.pem", pem)

      {:ok, c} = SmartWire.connect(host: "nzhost", database: "DEVELOPMENT",
                                   user: "admin", password: "...",
                                   security_level: 2, ssl_verify: "ca",
                                   ssl_root_cert: "/etc/smartwire/nzhost.pem")

  The fetch itself is UNVERIFIED — it has to be, since the point is that nothing
  is trusted yet — so treat the result as trust-on-first-use: it is only as
  trustworthy as the network at that moment. Check the fingerprint out of band
  before relying on it in production:

      openssl x509 -in nzhost.pem -noout -fingerprint -sha256

  Passing `ssl_verify` here is pointless and is ignored; `security_level` is
  forced to 2 (prefer TLS) because an unsecured session has no certificate to
  return. Returns `{:error, reason}` if the appliance does not negotiate TLS.
  """
  def fetch_peer_certificate(opts) do
    opts =
      opts
      |> Keyword.drop([:ssl_verify, :ssl_root_cert, :on_connect])
      |> Keyword.put(:security_level, 2)

    with {:ok, conn} <- connect(opts) do
      result =
        case conn.transport do
          :ssl ->
            case :ssl.peercert(conn.sock) do
              {:ok, der} ->
                {:ok, :public_key.pem_encode([{:Certificate, der, :not_encrypted}])}

              {:error, reason} ->
                {:error, "no peer certificate: #{inspect(reason)}"}
            end

          _ ->
            {:error,
             "the appliance did not negotiate TLS, so there is no certificate to fetch " <>
               "(security_level 2 was requested; the appliance answered with an unsecured " <>
               "session)"}
        end

      close(conn)
      result
    end
  end

  @doc """
  Close the connection. When a statement runs in another process (#188), close
  first cancels it and waits until that process has drained the answer to 'Z'.
  It sends the cancel request again at half of the drain deadline (10 s) and
  closes under the statement only at the full deadline: a close under a
  running query restarts an NPS 7.2 system.
  """
  def close(%__MODULE__{state: st} = conn) when st != nil do
    # (#816) An open stream: no cancel. Its own process drains it first; a
    # close from another process waits for its end and closes nothing.
    if :atomics.get(st, 6) == 1, do: close_stream(conn)

    if :atomics.get(st, 1) != 0 and !Process.get({__MODULE__, :in_query}) do
      start = System.monotonic_time(:millisecond)
      cancel(conn)
      wait_other_statement(conn, start, false)
    end

    close_now(conn)
  end

  def close(conn), do: close_now(conn)

  defp close_stream(%{state: st} = conn) do
    case Process.get({__MODULE__, :stream, st}) do
      {reader, ref, mon} ->
        # The next read of this stream must be an error, never an end.
        Process.put({__MODULE__, :stream_closed, ref}, true)

        try do
          stream_halt(%{reader: reader, ref: ref, mon: mon, st: st})
        rescue
          e in Error ->
            # The drain failed and closed the socket: finish the close, then
            # report it (#816).
            close_now(conn)
            reraise e, __STACKTRACE__
        end

      nil ->
        # (#816, coordinator 2026-12-09) The stream belongs to another
        # process. Ask its reader to drain under the drain_timeout rule (no
        # fixed limit: the no-data limit restarts at each message), and wait.
        # The socket is never closed while data still comes.
        :atomics.put(st, 7, 1)
        wait_stream_end(st)

        if :atomics.get(st, 8) == 1 do
          close_now(conn)
          raise Error, message: drain_fail_text("the server sent no data within drain_timeout")
        end
    end
  end

  # The reader ends in bounded time: each wait for data is limited by
  # drain_timeout, and a reader that stops for any reason clears slot 6.
  defp wait_stream_end(st) do
    if :atomics.get(st, 6) == 1, do: (Process.sleep(20); wait_stream_end(st))
    :ok
  end

  defp wait_other_statement(%{state: st} = conn, start, resent) do
    el = System.monotonic_time(:millisecond) - start

    cond do
      :atomics.get(st, 1) == 0 ->
        :ok

      el >= drain_ms() ->
        Logger.warning("smartwire: the statement in another process did not end within " <>
                         "#{div(drain_ms(), 1000)} s after the cancel; closing the connection")

      !resent and el >= div(drain_ms(), 2) ->
        resend_cancel(conn)
        wait_other_statement(conn, start, true)

      true ->
        Process.sleep(20)
        wait_other_statement(conn, start, resent)
    end
  end

  defp close_now(%__MODULE__{transport: t, sock: sock} = conn) do
    # (#1068, 9.10.1) A close that comes before the 'Z' sends a held cancel
    # first: the statement may still run. The check reads only the shared
    # state, so it also works when another process closes (close/1 at its
    # drain deadline, or the disconnect of a pool): that process has no
    # statement flags of its own.
    st = conn.state

    if st != nil and conn.backend != nil do
      run = :atomics.get(st, 1)
      if run != 0 and :atomics.get(st, 10) == run, do: release_held(conn, st, run)
    end

    if t == :ssl, do: :ssl.close(sock), else: :gen_tcp.close(sock)
    # (#237) The server rolls back an open transaction when the session ends,
    # so the next call reports the closed connection, not a failed transaction.
    set_tx(conn, 0, 0)
    :ok
  end

  @doc """
  Run a SQL statement. `{:ok, %Result{}}` — `rows` is `[]` and
  `update_count` set for DDL/DML; `{:error, message}` on server error
  (the connection remains usable).

  Rules since #237 (as the C driver, #153):

  - An empty or blank SQL text returns `{:error, "empty SQL statement: ..."}`
    and the driver sends nothing.
  - NPS does not report the transaction state, so the driver keeps it. After
    an error inside a transaction, every statement returns
    `{:error, "... (SQLSTATE 25P02)"}` and is not sent, until `ROLLBACK`. A
    `COMMIT` of a failed transaction sends `ROLLBACK` and returns
    `{:error, "the transaction was rolled back, not committed: ... (SQLSTATE 40000)"}`.
    See `transaction_status/1`.
  - A text with several statements: an error in any statement returns
    `{:error, message}`; the statements before it ran. On success the result
    is the LAST statement result that has columns (with none, the last
    result), and `update_count` is the total of the INSERT, UPDATE and DELETE counts
    (#635), or -1 when there is none. Use
    `query_multi/2` to get every result.
  """
  def query(conn, sql) do
    case query_multi(conn, sql) do
      {:ok, results} -> {:ok, pick_result(results)}
      err -> err
    end
  end

  @doc """
  Run a SQL text with one or more statements (#237). Returns
  `{:ok, [%Result{}]}` with one result per statement, in order (`[]` for a
  text with no statement, such as `";"`), or `{:error, message}` when any
  statement fails. The statements before the failed one ran (and, outside a
  transaction, are committed); the server runs none after it. The other
  rules are those of `query/2`.
  """
  @busy_msg "busy: a stream is open on this connection; read it to the end or halt it " <>
              "first (nothing was sent)"
  @datestyle_refused "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text " <>
                       "in the ISO style only, and another DateStyle makes it decode dates " <>
                       "wrongly (#488); format a date in SQL with TO_CHAR. Nothing was sent."
  def query_multi(conn, sql) do
    case query_multi_struct(conn, sql) do
      {:error, %Error{message: m}} -> {:error, m}
      ok -> ok
    end
  end

  @doc """
  As `query/2`, but it raises `SmartWire.Error` on failure (#817). The error
  has the message that `query/2` returns, plus `sqlstate` and `rule`.
  """
  def query!(conn, sql) do
    case query_multi_struct(conn, sql) do
      {:ok, results} -> pick_result(results)
      {:error, e} -> raise e
    end
  end

  @doc "As `query_multi/2`, but it raises `SmartWire.Error` on failure (#817)."
  def query_multi!(conn, sql) do
    case query_multi_struct(conn, sql) do
      {:ok, results} -> results
      {:error, e} -> raise e
    end
  end

  @doc false
  # The load module (SmartWire.Load) runs its statements through the user
  # entry, with every check of query/2, and needs the error struct.
  def query_struct(conn, sql), do: query_multi_struct(conn, sql)

  @doc false
  # The load guard (CATALOG-AND-LOAD.md section 7) for the next statements of
  # this process: the server may read only `file` and write logs only into
  # `dir` (both in their normal form). load_guard_end/0 ends it and returns
  # %{served: true when the server read the file to its end, log: the .nzlog
  # text}.
  # `expect` is {size, sha256} of the bytes that the load wrote, or nil.
  def load_guard_start(file, dir, expect \\ nil),
    do: Process.put({__MODULE__, :load_guard}, %{file: normal_path(file), dir: normal_path(dir), served: false,
                                                 log: [], log_bytes: 0, log_over: false, expect: expect})

  @doc false
  # The real path of a directory that exists (for the load work directory).
  def real_dir(path), do: realpath(path)

  @doc false
  def load_guard_end do
    case Process.delete({__MODULE__, :load_guard}) do
      nil -> %{served: false, log: ""}
      g -> %{served: g.served, log: IO.iodata_to_binary(g.log)}
    end
  end

  @doc """
  Load rows from memory into a table (CATALOG-AND-LOAD.md section 7).
  Returns `{:ok, %SmartWire.LoadResult{}}` or `{:error, exception}`
  (`SmartWire.LoadError`, `SmartWire.Error` from the catalog, or the
  exception of your own enumerable). It never raises.

      {:ok, r} = SmartWire.load_rows(conn, "orders", [[1, "a"], [2, "b"]], columns: ["id", "name"])
      r.inserted

  - `rows`: a list (or another enumerable) of lists, tuples or maps. With
    maps the column names are the keys of the first row, and every row must
    have exactly these keys.
  - `columns:` names, or `{name, type}` pairs. For a new table a pair gives
    the type; a bare name takes the type from the `type_rules` of
    `bulk-load.json` (every value counts, never a sample). For an existing
    table the types of the table decide.
  - `schema:` the schema (default: the current schema of the session).
  - `create:` `:if_missing` (default) or `:never`.
  - `max_errors:` the number of bad rows that the load may leave out
    (default 0: one bad row fails the whole load). The result counts and
    names every left-out row; a row is never dropped in silence.

  Names follow the SQL rules: a plain name folds to the identifier case of
  the server (`orders` loads ORDERS), and a name in double quotes keeps its
  case (`~s("orders")`). A plain name with a `.` is refused: give `schema:`
  or quote the name. The load sends ONE statement
  `INSERT INTO t SELECT * FROM EXTERNAL '<file>' ... USING (...)` from a
  private temporary file (directory mode 0700, file mode 0600, inside
  `local_data_dir` when it is set), which it always deletes. During that
  statement the driver serves only that file. Under autocommit the load runs
  CREATE TABLE and the INSERT in one transaction of its own; in an open
  transaction it never commits, and a table that it created does not stay
  after a failure.
  """
  def load_rows(conn, table, rows, opts \\ []), do: load_call(fn -> SmartWire.Load.load_rows(conn, table, rows, opts) end)

  @doc "As `load_rows/4`, but it returns the result and raises on failure."
  def load_rows!(conn, table, rows, opts \\ []), do: SmartWire.Load.load_rows(conn, table, rows, opts)

  @doc """
  Load a CSV file into a table (CATALOG-AND-LOAD.md section 7). Returns
  `{:ok, %SmartWire.LoadResult{}}` or `{:error, exception}`.

      {:ok, r} = SmartWire.load_csv(conn, "orders", "/data/orders.csv")

  The file is UTF-8 (a BOM is removed). Options: `header:` (default true:
  the first record names the columns), `delimiter:` (default ","),
  `quote:` (default a double quote; nil for none), and `columns:`, `schema:`,
  `create:`, `max_errors:` as in `load_rows/4` (`columns:` replaces the
  header names). An unquoted empty field is NULL and a quoted empty field
  is the empty string. For a new table the type of each column comes from
  the `text_rules` and `type_rules` of `bulk-load.json`: the load reads
  EVERY row of the file before it decides. A bad row names its CSV line.
  """
  def load_csv(conn, table, path, opts \\ []), do: load_call(fn -> SmartWire.Load.load_csv(conn, table, path, opts) end)

  @doc "As `load_csv/4`, but it returns the result and raises on failure."
  def load_csv!(conn, table, path, opts \\ []), do: SmartWire.Load.load_csv(conn, table, path, opts)

  # N5 (review of #1119): the non-bang load returns {:error, _} for every
  # failure, never a raise. A driver error is returned as it is; any other
  # exception too (for example one from the caller's own enumerable). An exit
  # or a throw becomes a LoadError with no detail in the message (the detail
  # can hold a value); the detail goes to DEBUG.
  defp load_call(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, e}
  catch
    kind, why ->
      Logger.debug(fn -> "smartwire: load: #{kind}: #{inspect(why)}" end)
      {:error, SmartWire.LoadError.exception(kind: :operational, message: "load: the load stopped with #{kind}")}
  end

  @doc "As `execute/2`, but it returns the count and raises `SmartWire.Error` on failure (#817)."
  def execute!(conn, sql), do: max(query!(conn, sql).update_count, 0)

  @tx_block_msg "BEGIN, START, COMMIT, END, ROLLBACK and ABORT are refused inside SmartWire.transaction/2: " <>
                  "the block owns the transaction (nothing was sent)"

  @tx_words ~w(BEGIN START COMMIT END ROLLBACK ABORT)

  # True while a transaction/2 block runs on the connection and the SQL text
  # holds a transaction control statement. A text that cannot be split is
  # judged by its words: a refusal of too much is safe, a miss is not.
  defp tx_control_in_block?(%{state: st}, sql) when st != nil and is_binary(sql) do
    :atomics.get(st, 14) == 1 and
      case statement_keywords(sql) do
        :unknown -> Regex.match?(~r/\b(BEGIN|START|COMMIT|END|ROLLBACK|ABORT)\b/i, sql)
        kws -> Enum.any?(kws, &(&1 in @tx_words))
      end
  end

  defp tx_control_in_block?(_conn, _sql), do: false

  defp stream_is_open?(%{state: st}) when st != nil, do: :atomics.get(st, 6) == 1
  defp stream_is_open?(_conn), do: false

  defp query_multi_struct(conn, sql) do
    # (#488) The user entry only: the connect itself sends DateStyle ISO.
    cond do
      sets_datestyle?(sql) ->
        {:error, error_struct(@datestyle_refused, nil)}

      # (#816) A second statement while a stream is open would read the rest
      # of that answer as its own. Nothing is sent.
      stream_is_open?(conn) ->
        {:error, error_struct(@busy_msg, nil)}

      no_key_timeout?(conn) ->
        {:error, error_struct(@no_key_msg <> "; nothing was sent", nil)}

      # (contract section 6) Inside transaction/2 the block owns the
      # transaction. A COMMIT or ROLLBACK of the caller would end it early.
      tx_control_in_block?(conn, sql) ->
        {:error, error_struct(@tx_block_msg, nil)}

      true ->
      Process.delete({__MODULE__, :sqlstate})

        case query_multi_sent(conn, sql) do
          {:error, msg} -> {:error, error_struct(msg, Process.delete({__MODULE__, :sqlstate}))}
          ok -> (Process.delete({__MODULE__, :sqlstate}); ok)
        end
    end
  end

  # (#817) The code of the first server error of the call, mapped from the
  # server text. A driver error with no server error keeps the code that the
  # driver wrote in its own text, such as "(SQLSTATE 25P02)".
  # (#817 review) The server code goes only on an error whose text holds
  # that server text: a later driver error must not carry an earlier code.
  @doc false
  def error_struct(msg, {code, rule, text}) when code != nil and is_binary(msg) and is_binary(text) do
    if String.contains?(msg, text),
      do: %Error{message: msg, sqlstate: code, rule: rule},
      else: error_struct(msg, nil)
  end

  def error_struct(msg, _) do
    case Regex.run(~r/\(SQLSTATE ([0-9A-Z]{5})\)/, msg) do
      [_, code] -> %Error{message: msg, sqlstate: code}
      nil -> %Error{message: msg}
    end
  end

  defp query_multi_sent(conn, sql) do
    begin_statement(conn)
    start_query_timer(conn)
    # (#716) The session state before the text: only a session that was in
    # autocommit before the text can say "committed" afterwards.
    was_idle = not tx_open?(conn) and not tx_failed?(conn)

    try do
      result = run_query(conn, sql)

      cond do
        Process.get({__MODULE__, :cancelled}) -> after_cancel(conn, sql, nil)
        # (#1068) The cancel of cancel/1 crossed the complete answer.
        late = Process.get({__MODULE__, :late_err}) -> {:error, late_text(late)}
        true -> {:ok, result}
      end
    rescue
      e in Error ->
        cond do
          !Process.get({__MODULE__, :cancelled}) and Process.get({__MODULE__, :busy}) ->
            # (#237, as C sw_close_broken) The SQL was sent, but a failure
            # inside a message before 'Z' (a length that cannot be right, a
            # message out of order in an external-table exchange) left the
            # stream at an unknown position. Close, so that no later call reads the answer
            # of this one. The server rolls back an open transaction when the
            # session ends. A failure at a message boundary is recovered
            # before it gets here (recover_at_boundary/2). Our rule (stricter
            # than C): cancel before any close, as the statement may still run.
            # (#1068) Not when the link is already closed (by the server, or
            # by close/1 of another process, which sent its cancel first):
            # the session is over, and a cancel after the close can only
            # reach a new session that got the same backend pid (9.9.7).
            if link_closed?(e.message), do: close_now(conn), else: cancel_then_close(conn)
            {:error, "#{e.message}; the connection is closed"}

          !Process.get({__MODULE__, :cancelled}) ->
            {:error, batch_note(e.message, sql, conn, was_idle)}

          Process.get({__MODULE__, :busy}) ->
            # the drain did not reach 'Z': the stream is out of step
            close_now(conn)
            {:error, timeout_text(conn) <> "; after the " <>
                       "cancel request: #{e.message}; the connection is closed"}

          true ->
            after_cancel(conn, sql, e.message)
        end

      e ->
        # (#237 review) Any other exception (a MatchError on a malformed
        # frame, a failed File.open) after the send also leaves the stream
        # out of step: close and return an error. Before the send the stream
        # is in step, so a caller error (such as SQL that is not a binary)
        # raises as before.
        if Process.get({__MODULE__, :busy}) do
          cancel_then_close(conn)
          {:error, "#{commit_outcome(Exception.message(e))}; the connection is closed"}
        else
          reraise e, __STACKTRACE__
        end
    after
      end_statement(conn)
    end
  end

  # (#716) When statement k of a text fails after statements 1..k-1 ran, the
  # error must name k, give the rows of 1..k-1 and say if they are committed.
  # The bare server text hides that rows are already in the table (autocommit)
  # or still open in a transaction. WHY so strict: a wrong "committed" is worse
  # than none. The note is added only when ALL of these hold: the stream is in
  # step (the caller checked), the text splits, it holds no transaction
  # control statement, the error is a plain statement error (no SQLSTATE
  # 40000 or other COMMIT outcome, no closed connection), and the results
  # match the statement list. Else the plain error stays. A failure of
  # statement 1 keeps the plain error: nothing ran before it.
  @batch_control ~w(BEGIN START COMMIT END ROLLBACK ABORT)
  @batch_dml ~w(INSERT UPDATE DELETE)

  defp batch_note(msg, sql, conn, was_idle) do
    done = Process.get({__MODULE__, :results}, [])
    n = length(done)
    kws = statement_keywords(sql)
    c = co()

    cond do
      n == 0 or not is_list(kws) or c.commit_err != nil or c.count_bad -> msg
      n >= length(kws) or Enum.any?(kws, &(String.upcase(&1) in @batch_control)) -> msg
      String.contains?(msg, "SQLSTATE 40000") or String.contains?(msg, "the connection is closed") -> msg
      # (#954) A decode error of the client: the server ran every statement
      # of the text, so "statement k failed" would hide the later ones.
      Process.get({__MODULE__, :decode_err}) -> msg
      true ->
        open = tx_open?(conn)
        failed = tx_failed?(conn)

        state =
          cond do
            was_idle and not open and not failed -> "committed"
            not was_idle and failed -> "not committed, the transaction is aborted: send ROLLBACK"
            not was_idle and open -> "not committed, the transaction is open"
            true -> nil
          end

        if state do
          rows =
            [Enum.reverse(done), kws]
            |> Enum.zip()
            |> Enum.reduce(0, fn {r, kw}, acc ->
              if String.upcase(kw) in @batch_dml and is_integer(r.update_count) and r.update_count > 0,
                do: acc + r.update_count,
                else: acc
            end)

          "#{msg}; statement #{n + 1} failed; " <>
            if(n > 1, do: "statements 1-#{n} ran", else: "statement 1 ran") <>
            " (#{rows} row#{if rows != 1, do: "s"}) and " <>
            if(n > 1, do: "are ", else: "is ") <> state
        else
          msg
        end
    end
  end

  # (#237 review S1) The stream position is unknown, so no drain is possible.
  # The statement may still run, and a close under it restarts NPS 7.2: send
  # the cancel request first (it waits until the server has applied it).
  defp link_closed?(msg),
    do: Enum.any?(["recv: :closed", "recv: :einval", "connection is closed"], &String.contains?(msg, &1))

  defp cancel_then_close(conn) do
    if conn.backend, do: send_cancel(conn)
    close_now(conn)
  end

  @doc """
  Run `fun.(conn)` in one transaction (contract section 6). The driver sends
  `BEGIN`, calls the function, and sends `COMMIT` when the function returns.
  It returns `{:ok, result}` with the value of the function.

  - The function raises, throws or exits: the driver sends `ROLLBACK` and
    raises again with the same stacktrace. When that `ROLLBACK` fails, the
    driver logs a warning and the error of the function still goes to the
    caller (a lost link ends the transaction on the server).
  - A statement of the block failed and the function caught the error: the
    transaction is `:failed`, NPS has rolled it back, and the driver raises
    `SmartWire.Error` (SQLSTATE 40000) at the end. It never sends `COMMIT`
    for it and never reports a success.
  - NPS has no savepoints. A nested `transaction/2`, and a call while a
    transaction is open (`BEGIN` sent as SQL) or failed, raise `SmartWire.Error`
    and send nothing.
  - `BEGIN`, `START`, `COMMIT`, `END`, `ROLLBACK` and `ABORT` as SQL text
    inside the block return `{:error, message}` (`query!/2` raises) and
    send nothing.

      {:ok, n} = SmartWire.transaction(conn, fn c ->
        SmartWire.execute!(c, "INSERT INTO t VALUES (1)")
        SmartWire.execute!(c, "INSERT INTO t VALUES (2)")
      end)

  For a pool use `SmartWire.DB.transaction/3`.
  """
  def transaction(%__MODULE__{state: st} = conn, fun) when st != nil and is_function(fun, 1) do
    cond do
      not open?(conn) ->
        raise Error, message: "connection is closed"

      :atomics.get(st, 14) == 1 ->
        raise Error,
          message: "nested SmartWire.transaction/2: NPS has no savepoints, so a block cannot hold another block"

      transaction_status(conn) != :idle ->
        raise Error,
          message:
            "SmartWire.transaction/2: a transaction is already open (#{transaction_status(conn)}); " <>
              "send COMMIT or ROLLBACK before the block"

      true ->
        :ok
    end

    query!(conn, "BEGIN")
    :atomics.put(st, 14, 1)

    outcome =
      try do
        {:ok, fun.(conn)}
      catch
        kind, reason -> {:raised, kind, reason, __STACKTRACE__}
      end

    :atomics.put(st, 14, 0)

    case outcome do
      {:ok, result} ->
        commit_block(conn)
        {:ok, result}

      {:raised, kind, reason, stack} ->
        rollback_block(conn, kind, reason)
        :erlang.raise(kind, reason, stack)
    end
  end

  defp commit_block(conn) do
    cond do
      not open?(conn) ->
        raise Error, message: "the connection was closed inside SmartWire.transaction/2: the transaction is not committed"

      tx_failed?(conn) ->
        # NPS answers COMMIT of an aborted transaction with the tag COMMIT and
        # rolls it back: end it with ROLLBACK and say so.
        case query_multi_struct(conn, "ROLLBACK") do
          {:error, e} ->
            Logger.warning("smartwire: transaction/2: the ROLLBACK of a failed transaction failed: #{e.message}")

          _ ->
            :ok
        end

        raise Error,
          message:
            "the transaction was rolled back, not committed: a statement in it failed (SQLSTATE 40000)",
          sqlstate: "40000"

      not tx_open?(conn) ->
        raise Error, message: "the transaction ended inside SmartWire.transaction/2: nothing was committed"

      true ->
        case query_multi_struct(conn, "COMMIT") do
          {:ok, _} -> :ok
          {:error, e} -> raise e
        end
    end
  end

  # The error of the block is the one the caller needs: a failed ROLLBACK is a
  # warning. It closes or breaks the connection, and the server rolls back the
  # transaction of a closed session.
  defp rollback_block(conn, kind, reason) do
    if open?(conn) and transaction_status(conn) != :idle do
      case query_multi_struct(conn, "ROLLBACK") do
        {:error, e} ->
          Logger.warning("smartwire: transaction/2: the ROLLBACK after #{inspect(kind)} #{inspect(reason)} failed: #{e.message}")

        _ ->
          :ok
      end
    end
  end

  @proc_name ~r/\A(?:[A-Za-z_][A-Za-z0-9_$]*|"[^"\x00]*(?:""[^"\x00]*)*")(?:\.(?:[A-Za-z_][A-Za-z0-9_$]*|"[^"\x00]*(?:""[^"\x00]*)*"))?\z/

  @doc """
  Run the stored procedure `name` with `CALL name(?, ...)` and the values of
  `params` bound as in `query_params/3` (contract section 6). `name` is
  `NAME`, `SCHEMA.NAME`, or a part in double quotes (`"My Proc"`). Another
  text returns `{:error, message}` and sends nothing. NPS has no OUT
  parameters: the value that the procedure returns is the result set.
  """
  def callproc(conn, name, params \\ []) do
    cond do
      not (is_binary(name) and Regex.match?(@proc_name, name)) ->
        # WHY: the name goes into the SQL text, so it must be a name and
        # nothing more. "p(); DROP TABLE t" stops here, before the send.
        {:error,
         "callproc: #{inspect(name)} is not a procedure name (NAME or SCHEMA.NAME; a quoted part may hold " <>
           "any character except NUL); nothing was sent"}

      not is_list(params) ->
        {:error, "callproc: the parameters must be a list, got #{inspect(params)}; nothing was sent"}

      true ->
        query_params(conn, "CALL " <> name <> "(" <> Enum.map_join(params, ", ", fn _ -> "?" end) <> ")", params)
    end
  end

  @doc """
  The transaction state that the driver keeps from the command tags (#237):
  `:idle` (no transaction), `:active` (after `BEGIN`) or `:failed` (a
  statement in the transaction failed; only `ROLLBACK` or `COMMIT` is sent,
  and both end it).
  """
  def transaction_status(%__MODULE__{state: st}) when st != nil do
    cond do
      :atomics.get(st, 5) == 1 -> :failed
      :atomics.get(st, 4) == 1 -> :active
      true -> :idle
    end
  end

  # (#237) The rule of query/2 for a text with several statements: the last
  # result with columns (with none, the last result), and the total of the
  # INSERT, UPDATE and DELETE counts (#635; before, the last count of any
  # statement).
  defp pick_result([]), do: %Result{}

  defp pick_result(results) do
    # (#635) One call gives ONE count: the TOTAL of its INSERT, UPDATE and
    # DELETE statements (owner rule, as the Go driver). Only those statements
    # have a count (>= 0). Before, it was the count of the last of them, so
    # "insert 3; update 2; select 1" gave 2. With none, -1 stays.
    count = Enum.reduce(results, -1, fn r, acc -> if r.update_count >= 0, do: max(acc, 0) + r.update_count, else: acc end)
    pick = results |> Enum.reverse() |> Enum.find(List.last(results), &(&1.columns != []))
    # (#1073) The notices of every statement of the text, at most the last 100.
    notices = results |> Enum.flat_map(& &1.notices) |> Enum.take(-@max_notices)
    %{pick | update_count: count, notices: notices, command_tag: List.last(results).command_tag}
  end

  @doc """
  Ask the server to stop the statement that runs on `conn` (#188). Call it from
  another process. It sends the NPS CancelRequest (int32 16, int32 80877102,
  backend pid, key) in plaintext on a new connection (NPS has no TLS on that
  connection; the request carries only the session key) and reads that
  connection until the server closes it, with ONE 5 s deadline for both. The
  statement then fails with "Query was cancelled." (or "Current transaction
  block is aborted ..." inside an NZPLSQL procedure). Returns `true` when the
  server took the request. When no statement runs it sends nothing and
  returns `false`; the end of each statement waits (at most 5 s) for cancel
  requests in flight, so a cancel cannot reach the next statement.
  """
  def cancel(%__MODULE__{backend: {_, _}, state: st} = conn) when st != nil do
    :atomics.add(st, 2, 1)

    try do
      run = :atomics.get(st, 1)
      sent = :atomics.get(st, 11)

      cond do
        run == 0 ->
          false

        # (#1068) The reader has read the 'Z': the statement is complete, and
        # a cancel now could only abort an idle transaction.
        sent == -run ->
          false

        # One cancel per run: a second call sends nothing.
        sent == run ->
          true

        # The reader waits on the server, or sends an external-table file:
        # send at once.
        :atomics.get(st, 9) == run or :atomics.get(st, 12) == run ->
          claim_cancel(st, run) and send_cancel(conn)

        true ->
          # (#1068, 9.10.1) The complete answer can be in the buffers: hold
          # the cancel. The reader sends it, or the timer at the 30 s bound.
          :atomics.put(st, 10, run)

          if :atomics.get(st, 9) == run do
            claim_cancel(st, run) and send_cancel(conn)
          else
            start_cap_timer(conn, run)
            true
          end
      end
    after
      :atomics.sub(st, 2, 1)
    end
  end

  # (9.6.1, 9.9.4) No cancel key: an error only while a statement runs.
  def cancel(%__MODULE__{backend: nil, state: st}) when st != nil do
    if :atomics.get(st, 1) != 0,
      do: raise(Error, message: "cancel: the server sent no cancel key, so the driver cannot cancel the statement"),
      else: false
  end

  def cancel(_conn), do: false

  # (#1068, 9.10.1) The 30 s bound of a held cancel. It also applies when
  # the caller has stopped reading (a paused stream).
  defp start_cap_timer(%{state: st} = conn, run) do
    spawn(fn ->
      Process.sleep(late_cap_ms())
      :atomics.add(st, 2, 1)

      try do
        if :atomics.get(st, 10) == run and claim_cancel(st, run) do
          Logger.warning("smartwire: the held cancel request goes out at the #{late_cap_ms()} ms bound")
          send_cancel(conn)
        end
      after
        :atomics.sub(st, 2, 1)
      end
    end)
  end

  # (#188, 9.10 step 3) The second cancel request at half the drain time.
  # Only while the cancel of this run went out and no 'Z' came.
  defp resend_cancel(%{state: st} = conn) do
    :atomics.add(st, 2, 1)

    try do
      run = :atomics.get(st, 1)
      if run != 0 and :atomics.get(st, 11) == run, do: send_cancel(conn)
    after
      :atomics.sub(st, 2, 1)
    end
  end

  # ---- cancel and drain (#188) -------------------------------------------------

  @cancel_ms 5_000

  defp drain_ms, do: Application.get_env(:smart_wire, :cancel_drain_ms, 10_000)

  defp begin_statement(%{state: st}) do
    for k <- [:deadline, :resend_at, :cancelled, :tx_tag, :busy, :ext_load_err, :unload_created, :decode_err,
              :late, :late_err, :stmt_until, :hold_timeout],
        do: Process.delete({__MODULE__, k})
    Process.put({__MODULE__, :in_query}, true)
    if st, do: :atomics.put(st, 1, :atomics.add_get(st, 3, 1))
  end

  # (#1073, contract section 7) The moment at which the statement has run
  # for query_timeout seconds. 0 means no limit.
  defp start_query_timer(%{query_timeout: qt}) when is_integer(qt) and qt > 0,
    do: Process.put({__MODULE__, :stmt_until}, System.monotonic_time(:millisecond) + qt * 1000)

  defp start_query_timer(_conn), do: :ok

  # (9.6.1) A timeout is never left unenforced in silence.
  defp no_key_timeout?(%{query_timeout: qt, backend: nil}) when is_integer(qt) and qt > 0, do: true
  defp no_key_timeout?(_conn), do: false

  @doc """
  The connection with another query timeout, in seconds (#1073). 0 means no
  limit. The session setting `query_timeout` gives the default; this value
  replaces it for the statements that run on the returned struct:

      SmartWire.query(SmartWire.put_query_timeout(conn, 5), "SELECT ...")

  When a statement runs longer, the driver sends the NPS cancel request and
  the statement returns `{:error, "timeout: the query timeout expired ..."}`.
  The connection stays open.
  """
  def put_query_timeout(%__MODULE__{} = conn, seconds) when is_integer(seconds) and seconds >= 0 and seconds <= 2_147_483,
    do: %{conn | query_timeout: seconds}

  def put_query_timeout(%__MODULE__{}, seconds),
    do: raise(ArgumentError, "query_timeout must be an integer from 0 to 2147483 (seconds), got #{inspect(seconds)}")

  defp timeout_text(conn) do
    u = Process.get({__MODULE__, :stmt_until})

    if u != nil and (Process.get({__MODULE__, :hold_timeout}) == true or System.monotonic_time(:millisecond) >= u),
      do: "timeout: the query timeout expired: the statement ran longer than the query_timeout of #{conn.query_timeout} s",
      else: "timeout: the statement ran longer than #{conn.timeout} ms"
  end

  defp end_statement(%{state: st}) do
    for k <- [:deadline, :resend_at, :cancelled, :tx_tag, :busy, :ext_load_err, :ext_abort, :in_query, :results, :stmt_err, :server_err, :co, :decode_err,
              :late, :late_err, :late_pending, :stmt_until, :hold_timeout, :notices],
        do: Process.delete({__MODULE__, k})

    if st do
      :atomics.put(st, 1, 0)
      :atomics.put(st, 10, 0)
      wait_cancels(st, System.monotonic_time(:millisecond) + @cancel_ms)
    end
  end

  defp wait_cancels(st, deadline) do
    if :atomics.get(st, 2) > 0 and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(5)
      wait_cancels(st, deadline)
    end
  end

  # The cancelled statement has been read to 'Z' (result or server error).
  # Roll back a transaction that the cancelled BEGIN or COMMIT left open,
  # then report the timeout.
  defp after_cancel(conn, sql, server_msg) do
    rolled =
      if rollback_needed?(sql, Process.get({__MODULE__, :tx_tag})) do
        Process.delete({__MODULE__, :resend_at})
        Process.put({__MODULE__, :deadline}, System.monotonic_time(:millisecond) + @cancel_ms)

        try do
          run_query(conn, "ROLLBACK")
          "; the driver rolled the transaction back"
        rescue
          e in Error ->
            close_now(conn)
            "; ROLLBACK failed (#{e.message}), the connection is closed"
        end
      else
        ""
      end

    # (#254) No error from the server: the cancel came after the statement
    # completed, so the statement may have run to its end. Inside a
    # transaction its changes stay, and a later COMMIT commits them. The
    # error must not say only "cancelled".
    # (#302) A COMMIT tag that arrived before the cancel means that COMMIT
    # committed. When the COMMIT tag came last, the cancelled statement is
    # that COMMIT, so the text says so. When a later statement sent no tag,
    # the text names the earlier COMMIT and keeps "unknown" for that statement.
    tx_hint =
      if tx_open?(conn),
        do: ". The transaction stays open: roll it back if you do not want its changes",
        else: ""

    co_now = co()

    what =
      cond do
        server_msg ->
          " and was cancelled (#{server_msg})"

        # (#1068, 9.10.1) The cancel crossed the complete answer, and the
        # server aborted the open transaction after the 'Z'.
        late = Process.get({__MODULE__, :late_err}) ->
          "; the statement ended, but the cancel request reached the server after the end: " <>
            "the server aborted the open transaction; roll back (server: #{late})"

        co_now.commit_tags > 0 and co_now.after_commit ->
          "; the driver sent a cancel request, but the server reported no cancel: the COMMIT " <>
            "answered with the tag COMMIT before the cancel, so that COMMIT committed" <> tx_hint

        co_now.commit_tags > 0 ->
          "; the driver sent a cancel request, but the server reported no cancel: an earlier " <>
            "COMMIT of this text committed, and the cancelled statement may have run to its " <>
            "end: its outcome is unknown" <> tx_hint

        true ->
          "; the driver sent a cancel request, but the server reported no cancel, so the " <>
            "statement may have run to its end: its outcome is unknown" <> tx_hint
      end

    {:error, timeout_text(conn) <> what <> rolled}
  end

  defp rollback_needed?(sql, tag) do
    tag == "BEGIN" or
      (Regex.match?(~r/\A\s*COMMIT\b/i, sql) and tag not in ["COMMIT", "ROLLBACK"])
  end

  defp note_tx_tag(conn, tag) do
    t = tag |> String.trim() |> String.upcase()
    if t in ["BEGIN", "COMMIT", "ROLLBACK"], do: Process.put({__MODULE__, :tx_tag}, t)

    # (#237) The transaction state follows the tags in stream order, so
    # "BEGIN; SELECT 1/0" ends with an open, failed transaction. BEGIN WORK,
    # COMMIT WORK and ROLLBACK WORK give the bare tags. NPS answers every
    # statement in a failed transaction with "*ABORT STATE*".
    case t do
      "BEGIN" -> set_tx(conn, 1, 0)
      "COMMIT" -> set_tx(conn, 0, 0)
      "ROLLBACK" -> set_tx(conn, 0, 0)
      "*ABORT STATE*" -> set_tx(conn, 1, 1)
      _ -> :ok
    end

    t
  end

  # ---- the outcome of a COMMIT (#254) ------------------------------------------

  @commit_rolled_back "the transaction was rolled back, not committed: the server answered COMMIT " <>
                        "with the tag ROLLBACK (SQLSTATE 40000)"
  @commit_unknown "commit outcome unknown: the link was lost before the server answered COMMIT, so " <>
                    "the server may or may not have committed; the driver sent no ROLLBACK. Check " <>
                    "the data before you run the transaction again (SQLSTATE 08007)"
  @commit_late_abort "the transaction was rolled back, not committed: a cancel request reached " <>
                       "the server after the statement before the COMMIT had ended, and the server " <>
                       "aborted the transaction (SQLSTATE 40000)"
  @commit_done "the server answered COMMIT with the tag COMMIT before the link was lost, so that " <>
                 "COMMIT committed"

  # Statements before a COMMIT that cannot send tags of their own. After any
  # other statement (a SELECT or CALL of a procedure), the tag count may not
  # match the statement count, so a ROLLBACK tag is not taken as the answer
  # to a later COMMIT: miss, never invent a 40000.
  @plain_kws ~w(INSERT UPDATE DELETE BEGIN START COMMIT ROLLBACK SET CREATE DROP ALTER TRUNCATE GRANT REVOKE COMMENT)

  # (#254) The record of one send: what the text holds and what its answer
  # said so far. run_query/2 starts it, the tags fill it, and
  # commit_outcome/1 turns it into the reported error.
  defp co_reset do
    Process.put({__MODULE__, :co}, %{
      sent: false, z_seen: false, sql: nil, kws: :unknown, first_commit: false, tags: 0,
      commit_tags: 0, count_bad: false, commit_err: nil,
      # (#282) a "COMMIT ignored" notice before the next tag, one that came
      # after a COMMIT tag, and whether the last message was a COMMIT tag
      ci_pending: nil, ci_after: nil, after_commit: false,
      # (#1068) a late cancel aborted the transaction before this answer
      late_abort: false
    })
  end

  defp co, do: Process.get({__MODULE__, :co}) || (co_reset(); Process.get({__MODULE__, :co}))
  defp co_put(kv), do: Process.put({__MODULE__, :co}, Map.merge(co(), Map.new(kv)))

  # The statement list of the sent text, split only when a check needs it
  # (a ROLLBACK tag, an 'I', a lost link): a long text costs nothing on the
  # normal path. :unknown after an 'I' (the tags may not match).
  defp co_kws do
    c = co()

    cond do
      c.count_bad -> :unknown
      c.kws == :lazy -> (k = statement_keywords(c.sql); co_put(kws: k, sql: nil); k)
      true -> c.kws
    end
  end

  # Keep the FIRST rolled-back COMMIT of the text: it is reported even when a
  # later statement fails or the link then drops.
  defp co_commit_err(msg), do: unless(co().commit_err, do: co_put(commit_err: msg))

  # A command tag closes one statement. It moves the transaction state and
  # checks the answer of a COMMIT.
  defp on_tag(conn, tag) do
    t = note_tx_tag(conn, tag)
    c = co()
    head = t |> String.split() |> List.first()
    co_put(tags: c.tags + 1, commit_tags: c.commit_tags + if(head == "COMMIT", do: 1, else: 0),
           ci_pending: nil, ci_after: nil, after_commit: head == "COMMIT")
    # The server rolled back instead of the COMMIT (a server-side abort that
    # the driver did not see). Before #254 this read as success.
    if head == "ROLLBACK" and answers_commit?(c, c.tags), do: co_commit_err(@commit_rolled_back)

    # (#282) Live NPS 7.2 and 11.2 answer the COMMIT of a transaction that
    # the server aborted with the tag COMMIT and the notice "transaction is
    # aborted, COMMIT ignored; now accepting queries", and roll back. The
    # tag COMMIT proves that the notice before it is the notice of a COMMIT
    # statement; a procedure that raises the same words has another tag.
    ci = c.ci_pending || c.ci_after
    if ci && head == "COMMIT", do: co_commit_err(ci_error(ci))
    # (#1068, 9.10.1 rule 2.3) A COMMIT that the server answers after a late
    # cancel aborted the transaction is a rollback, with or without a notice.
    if head == "COMMIT" and c.late_abort, do: co_commit_err(@commit_late_abort)
    t
  end

  defp ci_error(notice),
    do:
      "the transaction was rolled back, not committed: the server answered COMMIT with the " <>
        "notice: #{notice} (SQLSTATE 40000)"

  # (#282) A notice. Only the words "COMMIT ignored" (in any case) matter.
  # Right after a COMMIT tag, the notice may be that COMMIT's (it came after
  # the tag) or the next statement's: at_ready/0 and commit_outcome/1 decide.
  defp on_notice(body) do
    text = body |> :binary.split(<<0>>) |> hd() |> String.trim()
    keep_notice(text)

    if String.contains?(String.downcase(text), "commit ignored") do
      if co().after_commit, do: co_put(ci_after: text), else: co_put(ci_pending: text)
    end
  end

  # (#1073, contract 9.7) The NOTICE texts of the statement, newest first,
  # at most the last 100: a statement that sends millions of notices must
  # not fill the memory. The driver drops the older ones.
  defp keep_notice(text) do
    text = if String.valid?(text), do: text, else: :unicode.characters_to_binary(text, :latin1, :utf8)
    list = Process.get({__MODULE__, :notices}, [])
    Process.put({__MODULE__, :notices}, [text | Enum.take(list, @max_notices - 1)])
  end

  defp take_notices, do: (Process.delete({__MODULE__, :notices}) || []) |> Enum.reverse()

  # (#282) Any message but a notice, a tag or 'Z' belongs to the next
  # statement. A notice that came after a COMMIT tag then counts only if the
  # tag of that next statement is COMMIT too: miss, never invent.
  defp on_other_message do
    c = co()
    if c.after_commit or c.ci_after,
      do: co_put(after_commit: false, ci_after: nil, ci_pending: c.ci_pending || c.ci_after)
  end

  defp answers_commit?(c, idx) do
    cond do
      idx == 0 and c.first_commit ->
        true

      is_list(kws = co_kws()) and Enum.at(kws, idx) == "COMMIT" ->
        kws |> Enum.take(idx) |> Enum.all?(&(&1 in @plain_kws))

      true ->
        false
    end
  end

  # A COMMIT of the text that has no answer yet.
  defp unanswered_commit?(c) do
    kws = co_kws()

    if is_list(kws),
      do: Enum.count(kws, &(&1 == "COMMIT")) > c.commit_tags,
      else: c.first_commit and c.commit_tags == 0
  end

  # (#254) The error that a failed send reports. A rolled-back COMMIT comes
  # first, whatever failed after it. A link lost before 'Z' with a COMMIT
  # that has no answer is 08007: the COMMIT may have committed, so the error
  # must say neither "rolled back" nor "failed". A COMMIT tag before the loss
  # means that COMMIT committed. Nothing is sent on the lost link.
  defp commit_outcome(msg) do
    c = co()

    # (#282) A notice after the COMMIT tag, and then the link dropped: it is
    # that COMMIT's only when the COMMIT was the last statement of the text.
    # Else it may be the next statement's: the outcome is unknown.
    {c, ci_doubt} =
      cond do
        c.z_seen or c.ci_after == nil or not c.after_commit ->
          {c, false}

        is_list(kws = co_kws()) and c.tags == length(kws) ->
          co_commit_err(ci_error(c.ci_after))
          {co(), false}

        true ->
          {c, true}
      end

    cond do
      not c.sent -> msg
      c.commit_err -> if String.contains?(msg, c.commit_err), do: msg, else: c.commit_err <> "; also: " <> msg
      c.z_seen -> msg
      # (#302) A COMMIT tag of this text before the loss committed. Say so
      # in front of the 08007 text. The 08007 text itself stays the same.
      ci_doubt or unanswered_commit?(c) ->
        earlier = if c.commit_tags > 0, do: "an earlier COMMIT of this text committed; ", else: ""
        earlier <> @commit_unknown <> "; " <> msg
      c.commit_tags > 0 -> msg <> " (" <> @commit_done <> ")"
      true -> msg
    end
  end

  defp set_tx(%{state: nil}, _open, _failed), do: :ok

  defp set_tx(%{state: st}, open, failed) do
    :atomics.put(st, 4, open)
    :atomics.put(st, 5, failed)
  end

  defp tx_open?(%{state: st}), do: st != nil and :atomics.get(st, 4) == 1
  defp tx_failed?(%{state: st}), do: st != nil and :atomics.get(st, 5) == 1

  @aborted_msg "the transaction is aborted because an earlier statement failed; roll back (SQLSTATE 25P02)"

  # (#237) The first keyword of the SQL text, after blanks, ';', -- comments
  # and /* */ comments, without regard to case. Used only to let ROLLBACK
  # through, and to turn COMMIT into ROLLBACK, in a failed transaction: the
  # server decides everything else. ';' too: "; ROLLBACK" is an empty
  # statement and then ROLLBACK.
  @doc false
  def first_keyword_is?(sql, kw) do
    case skip_lead(sql) do
      nil ->
        false

      rest ->
        n = byte_size(kw)

        case rest do
          <<head::binary-size(n), nx, _::binary>> ->
            ascii_upcase(head) == kw and not (nx == ?_ or nx in ?0..?9 or nx in ?a..?z or nx in ?A..?Z)

          <<head::binary-size(n)>> ->
            ascii_upcase(head) == kw

          _ ->
            false
        end
    end
  end

  defp ascii_upcase(b), do: for(<<c <- b>>, into: "", do: <<if(c in ?a..?z, do: c - 32, else: c)>>)

  defp skip_lead(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v, ?;], do: skip_lead(rest)

  # NPS ends a -- comment at the first "\r" or "\n" (live, NPS 7.2 and 11.2).
  defp skip_lead(<<"--", rest::binary>>) do
    case split_line_end(rest) do
      {_comment, _eol, r} -> skip_lead(r)
      {_comment} -> ""
    end
  end

  # NPS nests /* */ comments (live, NPS 7.2 and 11.2): count the depth, so the
  # first "*/" of "/* a /* b */ c */" does not end the comment.
  defp skip_lead(<<"/*", rest::binary>>) do
    case skip_block_soft(rest, 1) do
      nil -> nil
      r -> skip_lead(r)
    end
  end

  defp skip_lead(rest), do: rest

  # (#254) The first keyword of each statement of a SQL text, upper case, in
  # order ("" when a statement starts with no word), or :unknown. The driver
  # uses the list only to find the COMMIT statements of a text: a ROLLBACK tag
  # in answer to COMMIT (40000), and a COMMIT that has no answer when the link
  # drops (08007). So a doubt must give :unknown, never a guess: then the
  # driver can only miss a 40000, never invent one.
  #
  # The lexical rules are those of NPS: '...' literals and "..." identifiers
  # with a doubled quote as the escape (a backslash is no escape on NPS),
  # -- comments, NESTED /* */ comments (NPS accepts them), and an NZPLSQL body
  # from BEGIN_PROC to END_PROC only after CREATE [OR REPLACE] PROCEDURE. An
  # E'...' literal, an unterminated literal or comment, and BEGIN_PROC
  # anywhere else give :unknown. A statement with only blanks and comments
  # gives no entry: the server sends no tag for it.
  @doc false
  def statement_keywords(sql) when is_binary(sql) do
    sql |> lex(new_stmt(), []) |> Enum.map(&(List.first(&1) || ""))
  catch
    :unknown -> :unknown
  end

  def statement_keywords(_sql), do: :unknown

  # (#987, brief rule 8, as .NET PR #1036) The first keywords of the
  # statements that cannot change the session. CREATE and ALTER have extra
  # checks below.
  @session_safe ~w(SELECT WITH INSERT UPDATE DELETE TRUNCATE BEGIN START COMMIT END ROLLBACK ABORT
                   SHOW EXPLAIN DROP GRANT REVOKE COMMENT GROOM GENERATE)
  @temp_words ~w(TEMP TEMPORARY GLOBAL LOCAL)

  @doc """
  True when a statement of the SQL text can change the session (#987): SET,
  RESET, ALTER SESSION, CALL, EXEC, EXECUTE, CREATE TEMP (TEMPORARY, GLOBAL,
  LOCAL), SELECT or WITH ... INTO TEMP, or any first keyword that the driver
  does not know. It is an allowlist and it fails closed: a text that the
  driver cannot split counts as a change. WHY: a false change costs one new
  session, but a false "clean" gives the next borrower of a pooled session a
  changed session and wrong data with no error. Limit: a procedure called
  in a SELECT (SELECT my_proc()) is not seen.
  """
  def changes_session?(sql) when is_binary(sql) do
    sql
    |> lex(new_stmt(:all), [])
    |> Enum.any?(fn
      [] -> false
      ["CREATE", w | _] -> w in @temp_words
      ["CREATE"] -> true
      ["ALTER", w | _] -> w == "SESSION"
      ["ALTER"] -> true
      [k | rest] when k in ["SELECT", "WITH"] -> into_temp?(rest)
      [k | _] -> k not in @session_safe
    end)
  catch
    :unknown -> true
  end

  defp into_temp?(["INTO", w | _]) when w in @temp_words, do: true
  defp into_temp?([_ | rest]), do: into_temp?(rest)
  defp into_temp?([]), do: false

  # (#488) The driver sets DateStyle ISO at connect and parses ISO date text
  # only. After a SQL SET DATESTYLE the server sends dates in another form and
  # the reads go wrong, so the statement is refused before the send. When the
  # text cannot be split, any SET DATESTYLE text counts: the check can only
  # refuse too much, never too little.
  @doc false
  # (QUOTED SET NAME, review of #1126, live on 7.2 and 11.2) NPS also takes
  # SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL'. So this check reads
  # a double-quoted word by its content ("" is one quote), without regard to
  # case, as well as the plain word.
  @datestyle_re ~r/\bSET\s+((SESSION|LOCAL)\s+)?(DATESTYLE\b|"DATESTYLE")/i

  def sets_datestyle?(sql) when is_binary(sql) do
    sql
    |> lex(Map.put(new_stmt(), :qwords, true), [])
    |> Enum.any?(fn
      ["SET", w, d | _] when w in ["SESSION", "LOCAL"] -> datestyle_word?(d)
      ["SET", w | _] -> datestyle_word?(w)
      _ -> false
    end)
  catch
    # (review of #1119) The fallback must see SET/**/DATESTYLE and
    # SET --c<CR>"datestyle" too: it checks the raw text and the text with
    # every comment made a blank. Either match refuses (the check may refuse
    # too much, never too little).
    :unknown -> Enum.any?([sql, blank_comments(sql, [])], &Regex.match?(@datestyle_re, &1))
  end

  def sets_datestyle?(_sql), do: false

  # The text with each comment replaced by one blank, left to right: '--'
  # ends at CR or LF, '/* */' nests, and a '...' or "..." literal is copied
  # as it is (a '--' inside it starts no comment). Text that does not end
  # (a comment or a literal) runs to the end; nothing throws.
  @doc false
  def blank_comments(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  def blank_comments(<<"--", r::binary>>, acc) do
    case split_line_end(r) do
      {_comment, eol, rest} -> blank_comments(rest, [eol, " " | acc])
      {_comment} -> blank_comments(<<>>, [" " | acc])
    end
  end

  def blank_comments(<<"/*", r::binary>>, acc), do: blank_comments(skip_block_soft(r, 1) || <<>>, [" " | acc])

  def blank_comments(<<q, r::binary>>, acc) when q in [?', ?"] do
    rest = skip_quoted_soft(r, q)
    blank_comments(rest, [<<q>> <> binary_part(r, 0, byte_size(r) - byte_size(rest)) | acc])
  end

  def blank_comments(<<c, r::binary>>, acc), do: blank_comments(r, [<<c>> | acc])

  # After the opening quote: the rest after the closing quote ('' or "" is
  # one quote inside), or <<>> when the literal does not end.
  defp skip_quoted_soft(<<>>, _q), do: <<>>
  defp skip_quoted_soft(<<q, q, r::binary>>, q), do: skip_quoted_soft(r, q)
  defp skip_quoted_soft(<<q, r::binary>>, q), do: r
  defp skip_quoted_soft(<<_, r::binary>>, q), do: skip_quoted_soft(r, q)

  defp datestyle_word?("DATESTYLE"), do: true
  defp datestyle_word?({:quoted, name}), do: ascii_upcase(name) == "DATESTYLE"
  defp datestyle_word?(_), do: false

  defp new_stmt(keep \\ 4), do: %{words: [], nwords: 0, content: false, body: false, keep: keep}

  defp lex(<<>>, st, acc) do
    if st.body, do: throw(:unknown)
    Enum.reverse(end_stmt(st, acc))
  end

  defp lex(<<"--", r::binary>>, st, acc) do
    case split_line_end(r) do
      {_comment, _eol, rest} -> lex(rest, st, acc)
      {_comment} -> lex(<<>>, st, acc)
    end
  end

  defp lex(<<"/*", r::binary>>, st, acc), do: lex(skip_block(r, 1), st, acc)

  # A double-quoted word is a word of the statement only for a check that
  # asks for it (:qwords, the SET DATESTYLE guard): {:quoted, content}, with
  # "" as one quote. The other checks see it as content, as before.
  defp lex(<<?", r::binary>>, %{qwords: true} = st, acc) do
    rest = skip_quoted(r, ?")
    name = binary_part(r, 0, byte_size(r) - byte_size(rest) - 1) |> String.replace(~s(""), ~s("))
    lex(rest, add_word(st, {:quoted, name}), acc)
  end

  defp lex(<<q, r::binary>>, st, acc) when q in [?', ?"] do
    lex(skip_quoted(r, q), %{st | content: true}, acc)
  end

  defp lex(<<?;, r::binary>>, %{body: false} = st, acc),
    do: lex(r, Map.merge(new_stmt(st.keep), Map.take(st, [:qwords])), end_stmt(st, acc))

  defp lex(<<c, _::binary>> = b, st, acc) when c in ?a..?z or c in ?A..?Z or c == ?_ do
    {word, rest} = take_word(b, 0)
    up = ascii_upcase(word)
    # E'...' may hold backslash escapes: its end is not certain.
    if up == "E" and match?(<<?', _::binary>>, rest), do: throw(:unknown)
    lex(rest, add_word(st, up), acc)
  end

  defp lex(<<c, r::binary>>, st, acc) when c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v], do: lex(r, st, acc)
  defp lex(<<_, r::binary>>, st, acc), do: lex(r, %{st | content: true}, acc)

  defp take_word(b, n) do
    case b do
      <<_::binary-size(n), c, _::binary>>
      when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?$] ->
        take_word(b, n + 1)

      <<word::binary-size(n), rest::binary>> ->
        {word, rest}
    end
  end

  defp add_word(%{body: true} = st, "END_PROC"), do: %{st | body: false}
  defp add_word(%{body: true} = st, _word), do: st

  defp add_word(st, "BEGIN_PROC") do
    case Enum.reverse(st.words) do
      ["CREATE", "PROCEDURE" | _] -> %{st | body: true}
      ["CREATE", "OR", "REPLACE", "PROCEDURE" | _] -> %{st | body: true}
      _ -> throw(:unknown)
    end
  end

  defp add_word(st, word) do
    # Only the first four words matter (CREATE OR REPLACE PROCEDURE), unless
    # the caller asks for all (#987, the session-change check).
    words = if st.keep == :all or st.nwords < st.keep, do: [word | st.words], else: st.words
    %{st | words: words, nwords: st.nwords + 1, content: true}
  end

  defp end_stmt(%{content: false}, acc), do: acc
  defp end_stmt(st, acc), do: [Enum.reverse(st.words) | acc]

  # The text of a -- comment up to its first "\r" or "\n" (NPS ends the
  # comment at either, live on NPS 7.2 and 11.2): {comment, eol, rest}, or
  # {comment} when the text ends first.
  @doc false
  def split_line_end(text) do
    case :binary.match(text, ["\n", "\r"]) do
      {i, 1} ->
        <<comment::binary-size(i), eol, rest::binary>> = text
        {comment, <<eol>>, rest}

      :nomatch ->
        {text}
    end
  end

  @doc false
  # The rest after the end of a nested /* */ comment (`text` starts after the
  # opening "/*"), or nil when it does not end.
  def skip_block_comment(text), do: skip_block_soft(text, 1)

  defp skip_block_soft(<<>>, _depth), do: nil
  defp skip_block_soft(<<"*/", r::binary>>, 1), do: r
  defp skip_block_soft(<<"*/", r::binary>>, d), do: skip_block_soft(r, d - 1)
  defp skip_block_soft(<<"/*", r::binary>>, d), do: skip_block_soft(r, d + 1)
  defp skip_block_soft(<<_, r::binary>>, d), do: skip_block_soft(r, d)

  defp skip_block(<<>>, _depth), do: throw(:unknown)
  defp skip_block(<<"*/", r::binary>>, 1), do: r
  defp skip_block(<<"*/", r::binary>>, d), do: skip_block(r, d - 1)
  defp skip_block(<<"/*", r::binary>>, d), do: skip_block(r, d + 1)
  defp skip_block(<<_, r::binary>>, d), do: skip_block(r, d)

  defp skip_quoted(b, q) do
    case :binary.match(b, <<q>>) do
      :nomatch ->
        throw(:unknown)

      {i, 1} ->
        case b do
          <<_::binary-size(i), ^q, ^q, rest::binary>> -> skip_quoted(rest, q)
          <<_::binary-size(i), ^q, rest::binary>> -> rest
        end
    end
  end

  # (#237) Only blanks: NPS answers with EmptyQueryResponse. That is never what
  # the caller meant (an empty variable, a bad split), so the driver refuses it.
  defp blank_sql?(sql), do: Regex.match?(~r/\A[ \t\n\r\f\v]*\z/, sql)

  defp send_cancel(%{backend: {pid, key}} = conn) do
    deadline = System.monotonic_time(:millisecond) + @cancel_ms
    {addr, port} = conn.peer || {String.to_charlist(conn.host), conn.port}

    case :gen_tcp.connect(addr, port, [:binary, active: false], @cancel_ms) do
      {:ok, s} ->
        :gen_tcp.send(s, <<16::signed-32, 80_877_102::signed-32, pid::signed-32, key::signed-32>>)
        # Read to EOF: the server closes this connection after it has applied
        # the cancel. Without this wait a late cancel can stop the NEXT statement.
        ok = cancel_eof(s, deadline)
        :gen_tcp.close(s)
        unless ok, do: Logger.warning("smartwire: the server did not close the cancel connection within 5 s")
        ok

      {:error, why} ->
        Logger.warning("smartwire: the cancel request failed: #{inspect(why)}")
        false
    end
  end

  defp cancel_eof(s, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    if left <= 0 do
      false
    else
      case :gen_tcp.recv(s, 0, left) do
        {:ok, _} -> cancel_eof(s, deadline)
        {:error, :closed} -> true
        {:error, _} -> false
      end
    end
  end

  # ---- streamed rows (#816) ------------------------------------------------------

  @doc """
  Run a query and give its rows as a lazy `Stream` (#816). The driver reads
  rows from the socket only when the stream asks for them, `batch_size` rows
  (default 1000) at a time. So the memory holds at most about two batches,
  for any row count. `query/2` keeps the whole result in memory.

  Each element is a row (a list). With `with_columns: true`, the stream
  gives `{:columns, [{name, oid}]}` before the rows of each result set.

  Options: `batch_size`, `with_columns`, `drain_timeout` and `timeout` (ms; default
  `conn.timeout`). The timeout is one budget for all the waits for the
  server of the statement; the time that the caller spends between rows
  never counts. When it
  expires, the driver sends a cancel request and drains the answer, as
  `query/2` does.

  Rules:

  - An early end (`Enum.take/2`, a halt, an exception in the caller, an exit
    of the caller process, or `close/1` of the connection) sends NO cancel
    request. The driver reads the rest of the answer and drops it. When the
    server sends nothing for `drain_timeout` ms (default 60000, restarted at
    each message), the driver closes the connection and the early end
    raises `SmartWire.Error` (an exit of the caller only logs it). It never closes the socket in the middle
    of an answer while data still comes (#188).
  - While a stream is open, every other statement on the connection gets
    `{:error, "busy: ..."}` and the driver sends nothing.
  - A failure raises `SmartWire.Error` (with `sqlstate`, #817). A connection
    that is closed or lost before the end of the answer is an error, never a
    normal end of the stream.
  - When the caller process owns the socket (it called `connect/1`), a
    reader process owns it while the stream is open, so that an exit of the
    caller does not close the socket in the middle of an answer.
  """
  def stream(conn, sql, opts \\ []) do
    # struct/2: SmartWire.RowStream is defined after this module in the file.
    struct(SmartWire.RowStream,
      inner: Stream.resource(fn -> stream_open(conn, sql, opts) end, &stream_next/1, &stream_after/1)
    )
  end

  # ---- the cursor of the DBConnection layer (#987) -------------------------------
  # The DBConnection callbacks drive the stream of stream/3 one step at a
  # time, with the same reader process and the same early-end rules (#816).

  @doc false
  def run_multi(conn, sql), do: query_multi_struct(conn, sql)

  @doc false
  def pick(results), do: pick_result(results)

  @doc false
  # True while the socket of the connection is open.
  def open?(%__MODULE__{transport: :ssl, sock: s}), do: match?({:ok, _}, :ssl.connection_information(s, [:protocol]))
  def open?(%__MODULE__{sock: s}), do: :erlang.port_info(s) != :undefined

  @doc false
  def cursor_open(conn, sql, opts),
    do: stream_open(conn, sql, Keyword.put(opts, :with_columns, true))

  @doc false
  # {:cont, items, cur} while the answer goes on, {:halt, items, cur} at its
  # end. An item is a row or {:columns, cols}. A failure raises Error.
  def cursor_next(cur) do
    case stream_next(cur) do
      {:halt, cur} -> {:halt, [], cur}
      # A decode error waits for the next call: the rows before it come first.
      {items, %{done: true} = cur} when not is_map_key(cur, :decode_error) -> {:halt, items, cur}
      {items, cur} -> {:cont, items, cur}
    end
  end

  @doc false
  def cursor_close(cur), do: stream_after(cur)

  defp stream_open(%{state: st} = conn, sql, opts) do
    batch = Keyword.get(opts, :batch_size, 1000)
    conn = %{conn | timeout: Keyword.get(opts, :timeout, conn.timeout),
                    drain_timeout: Keyword.get(opts, :drain_timeout, conn.drain_timeout)}
    # (#1073) In a stream the timeout is a budget of the waits for the
    # server (the time of the caller between rows never counts), so the
    # query timeout is a second limit of that budget.
    conn = if conn.query_timeout > 0, do: %{conn | timeout: min(conn.timeout || 30_000, conn.query_timeout * 1000)}, else: conn

    refuse =
      cond do
        not is_binary(sql) -> raise ArgumentError, "SQL must be a binary"
        st == nil -> "the connection is closed"
        :atomics.get(st, 6) == 1 -> @busy_msg
        sets_datestyle?(sql) -> @datestyle_refused
        no_key_timeout?(conn) -> @no_key_msg <> "; nothing was sent"
        blank_sql?(sql) -> "empty SQL statement: nothing was sent to the server"
        tx_failed?(conn) and not first_keyword_is?(sql, "ROLLBACK") -> @aborted_msg
        tx_control_in_block?(conn, sql) -> @tx_block_msg
        true -> nil
      end

    if refuse, do: raise(error_struct(refuse, nil))

    :atomics.put(st, 7, 0)
    :atomics.put(st, 8, 0)
    :atomics.put(st, 6, 1)
    me = self()
    ref = make_ref()
    reader = spawn(fn -> stream_reader(conn, sql, batch, me, ref) end)
    mon = Process.monitor(reader)

    # WHY: the exit of the process that owns a socket closes it. When the
    # caller owns the socket, the reader takes it, so that an exit of the
    # caller cannot close it in the middle of an answer. When the caller does
    # not own it (a pool), its exit does not close the socket anyway.
    owned = transfer_socket(conn, reader) == :ok
    send(reader, {ref, :go, owned})
    Process.put({__MODULE__, :stream, st}, {reader, ref, mon})

    %{conn: conn, reader: reader, ref: ref, mon: mon, st: st, done: false,
      with_columns: Keyword.get(opts, :with_columns, false)}
  end

  defp transfer_socket(%{transport: :ssl, sock: s}, pid), do: :ssl.controlling_process(s, pid)
  defp transfer_socket(%{sock: s}, pid), do: :gen_tcp.controlling_process(s, pid)

  # (#954) The rows before a bad CHAR or VARCHAR value are given; the error
  # comes when the caller asks for the next element.
  defp stream_next(%{decode_error: %Error{} = e}), do: raise(e)
  defp stream_next(%{done: true} = s), do: {:halt, s}

  defp stream_next(s) do
    if Process.get({__MODULE__, :stream_closed, s.ref}) do
      stream_forget(s)
      raise Error, message: "the connection was closed before the end of the stream"
    end

    send(s.reader, {s.ref, :next})

    case stream_wait(s) do
      {:rows, items} ->
        {stream_items(s, items), s}

      {:more, items} ->
        # The last rows come with the end of the answer: give them, then halt.
        stream_forget(s)

        case List.last(items) do
          {:decode_error, e} ->
            {stream_items(s, Enum.drop(items, -1)), s |> Map.put(:done, true) |> Map.put(:decode_error, e)}

          _ ->
            {stream_items(s, items), %{s | done: true}}
        end

      :done ->
        stream_forget(s)
        {:halt, %{s | done: true}}

      {:closed, _} ->
        stream_forget(s)
        raise Error, message: "the connection was closed before the end of the stream"

      {:error, e} ->
        stream_forget(s)
        raise e
    end
  end

  defp stream_items(%{with_columns: true}, items), do: items
  defp stream_items(_s, items), do: Enum.reject(items, &match?({:columns, _}, &1))

  # Wait for the reader. The reader keeps the timeouts; a reader that
  # stops with no answer is an error, never an end of the stream.
  defp stream_wait(s) do
    receive do
      {ref, reply} when ref == s.ref ->
        reply

      {:DOWN, mon, :process, _, why} when mon == s.mon ->
        :atomics.put(s.st, 6, 0)

        {:error,
         %Error{message: "the stream reader stopped before the end of the answer (#{inspect(why)}); " <>
                           "the connection is closed"}}
    end
  end

  defp stream_forget(s) do
    Process.demonitor(s.mon, [:flush])
    Process.delete({__MODULE__, :stream, s.st})
    Process.put({__MODULE__, :stream_done, s.ref}, true)
  end

  defp stream_after(s) do
    # (#816 review) When the caller's own code raised, its exception must
    # reach the caller: a drain error is then only logged.
    caller_raised = Process.delete({__MODULE__, :caller_raised}) == true

    try do
      if not s.done and !Process.get({__MODULE__, :stream_done, s.ref}) do
        if caller_raised do
          try do
            stream_halt(s)
          rescue
            e in Error -> Logger.error("smartwire: early end of a stream after an error in the caller: #{e.message}")
          end
        else
          stream_halt(s)
        end
      end
    after
      Process.delete({__MODULE__, :stream_done, s.ref})
      Process.delete({__MODULE__, :stream_closed, s.ref})
    end

    :ok
  end

  # (#816, owner rule) An early end sends NO cancel: the reader drains.
  defp stream_halt(s) do
    send(s.reader, {s.ref, :halt})

    reply = stream_wait(s)
    stream_forget(s)

    # (#816, owner 2026-12-09) A failed drain is an error for the caller,
    # not only a log line.
    case reply do
      {:error, e} -> raise e
      {:closed, _} -> :ok
      _ -> :ok
    end
  end

  # ---- the stream reader process ----------------------------------------------

  defp stream_reader(conn, sql, batch, caller, ref) do
    owned =
      receive do
        {^ref, :go, owned} -> owned
      end

    mon = Process.monitor(caller)
    rd = %{conn: conn, sql: sql, batch: batch, caller: caller, ref: ref, owned: owned, mon: mon,
           cols: nil, dbos: nil, err: nil, left: conn.timeout || 30_000}

    begin_statement(conn)
    Process.delete({__MODULE__, :sqlstate})

    first =
      try do
        # (#1068) As run_query/2: a late 'E' is read before the send.
        absorb_late(conn)

        if tx_failed?(conn) and not first_keyword_is?(sql, "ROLLBACK"),
          do: raise(Error, message: @aborted_msg)

        transport_send(conn, <<?P, 0xFF, 0xFF, 0xFF, 0xFF>> <> sql <> <<0>>)
        co_put(sent: true, sql: sql, kws: :lazy, first_commit: first_keyword_is?(sql, "COMMIT"))
        Process.put({__MODULE__, :busy}, true)
        Process.put({__MODULE__, :results}, [])
        :ok
      rescue
        e in Error -> {:error, e}
      end

    case first do
      :ok ->
        try do
          reader_loop(rd)
        catch
          kind, why ->
            st = __STACKTRACE__
            reader_crashed(rd, kind, why)
            :erlang.raise(kind, why, st)
        end

      {:error, e} -> reader_finish(rd, {:error, error_struct(e.message, nil)}, :reply)
    end
  end

  # (#816 review) A reader that stops on a bug: log it, try to drain the
  # answer before the socket can close (no cancel), and hand the socket back
  # or close it after the drain. A crash in the middle of a message leaves
  # the position unknown: the drain then meets an unknown type and closes.
  # It must not leave the connection "busy" for ever, nor a close/1 waiting.
  defp reader_crashed(rd, kind, why) do
    conn = rd.conn
    Logger.error("smartwire: the stream reader stopped on #{inspect(kind)} #{inspect(why)}; draining the answer")

    try do
      case reader_drain(rd) do
        {:error, e} -> Logger.error("smartwire: drain after the reader stop: #{e.message}")
        _ -> :ok
      end

      if rd.owned do
        if Process.alive?(rd.caller), do: transfer_socket(conn, rd.caller), else: close_now(conn)
      end
    catch
      k, w -> Logger.error("smartwire: drain after the reader stop failed: #{inspect(k)} #{inspect(w)}")
    after
      :atomics.put(conn.state, 6, 0)
    end
  end

  defp reader_loop(rd) do
    receive do
      {ref, :next} when ref == rd.ref ->
        # The budget runs only while the reader reads a batch: the time that
        # the caller spends between batches never counts.
        t0 = System.monotonic_time(:millisecond)
        Process.put({__MODULE__, :budget_until}, t0 + rd.left)
        out = reader_batch(rd, rd.batch, [])
        Process.delete({__MODULE__, :budget_until})
        left = max(rd.left - (System.monotonic_time(:millisecond) - t0), 0)
        out = put_elem(out, 1, %{elem(out, 1) | left: left})

        case out do
          {:rows, rd, rows} ->
            send(rd.caller, {rd.ref, {:rows, rows}})
            reader_loop(rd)

          {:end, rd, []} ->
            reader_finish(rd, :done, :reply)

          {:end, rd, rows} ->
            reader_finish(rd, {:more, rows}, :reply)

          {:error, rd, e} ->
            reader_finish(rd, {:error, e}, :reply)
        end

      {ref, :halt} when ref == rd.ref ->
        reader_finish(rd, reader_drain(rd), :reply)

      {:DOWN, mon, :process, _, _} when mon == rd.mon ->
        reader_gone(rd)
    after
      100 ->
        # (#816) close/1 from another process asks for the drain here.
        if :atomics.get(rd.conn.state, 7) == 1 do
          res = reader_drain(rd)
          if match?({:error, _}, res), do: :atomics.put(rd.conn.state, 8, 1)
          reader_finish(rd, {:closed, res}, :reply)
        else
          reader_loop(rd)
        end
    end
  end

  defp reader_gone(rd) do
        # The caller exited during the stream: drain, then close or hand back.
        case reader_drain(rd) do
          {:error, e} -> Logger.error("smartwire: stream of an exited process: #{e.message}")
          _ -> :ok
        end

        reader_finish(rd, nil, :caller_gone)
  end

  # Read messages until `n` rows or the end of the answer. Each wait for the
  # server is one socket read with the timeout of the connection.
  defp reader_batch(rd, 0, acc), do: {:rows, rd, Enum.reverse(acc)}

  defp reader_batch(rd, n, acc) do
    conn = rd.conn
    r = read_byte(conn)
    read_n(conn, 4)
    # (#1068) As recv_loop/5: a late 'E' in front of this answer.
    first = first_message(conn, r)
    unless r in [?N, ?C, ?Z] or first == :late, do: on_other_message()

    case if(first == :no, do: r, else: first) do
      :late ->
        reader_batch(rd, n, acc)

      {:err, emsg} ->
        server_error(conn, emsg, nil)

      ?T ->
        # A new result set: its {:columns, _} element comes before its rows.
        cols = msg_columns(conn)
        reader_batch(%{rd | cols: cols, dbos: nil}, n, [{:columns, cols} | acc])

      ?D ->
        res = rd.cols && %Result{columns: rd.cols}

        case msg_text_row(conn, res) do
          {:row, row} ->
            reader_batch(rd, n - 1, [row | acc])

          {:charset, e} ->
            # (#1003) as the 'Y' branch below: the rows before the bad one first
            err = charset_failure(conn, res, e)
            if Process.get({__MODULE__, :server_err}), do: raise(err)
            reader_ok(rd, Enum.reverse([{:decode_error, err} | acc]))
        end

      ?X ->
        reader_batch(%{rd | dbos: msg_dbos(conn)}, n, acc)

      ?Y ->
        res = rd.cols && %Result{columns: rd.cols}
        body = read_body(conn)
        res || recover_at_boundary(conn, "'Y' before 'T'")
        rd.dbos || recover_at_boundary(conn, "'Y' before 'X'")

        case dbos_row(conn, res, rd.dbos, body) do
          {:row, row} ->
            reader_batch(rd, n - 1, [row | acc])

          {:charset, e} ->
            # (#954) The answer is read to 'Z' here. The error goes after the
            # rows before the bad one: the caller gets it only when it asks
            # for the bad row. A caller that stops before it gets no error.
            err = charset_failure(conn, res, e)
            if Process.get({__MODULE__, :server_err}), do: raise(err)
            reader_ok(rd, Enum.reverse([{:decode_error, err} | acc]))
        end

      ?C ->
        tag = read_body(conn) |> :binary.split(<<0>>) |> hd()

        if on_tag(conn, tag) == "*ABORT STATE*" and !Process.get({__MODULE__, :stmt_err}),
          do: Process.put({__MODULE__, :stmt_err}, "the server ignored the statement: " <> @aborted_msg)

        reader_batch(rd, n, acc)

      x when x in [?N, ?P, ?L, ?I] ->
        body = read_body(conn)
        if x == ?N, do: on_notice(body)
        if x == ?I and co_kws() != [], do: co_put(count_bad: true)
        reader_batch(rd, n, acc)

      ?Z ->
        read_body(conn)
        at_ready(conn)

        cond do
          msg = Process.delete({__MODULE__, :stmt_err}) -> raise Error, message: msg
          msg = co().commit_err -> raise Error, message: msg
          true -> :ok
        end

        reader_ok(rd, Enum.reverse(acc))

      other ->
        # 'E', an external-table exchange or an unknown type: the code of
        # query/2 reads the rest of the answer. Its result sets come last.
        res = if rd.cols, do: %Result{columns: rd.cols, rows: []}, else: nil
        results = dispatch(other, conn, res, rd.dbos, -1, nil)
        rest = for r <- results, r.columns != [], x <- [{:columns, r.columns} | r.rows], do: x
        reader_ok(rd, Enum.reverse(acc) ++ rest)
    end
  rescue
    e in Error -> reader_error(rd, e)
    e -> reader_error(rd, %Error{message: Exception.message(e)})
  end

  # The answer reached 'Z'. A cancel after a timeout makes it an error.
  defp reader_ok(rd, rows) do
    cond do
      Process.get({__MODULE__, :cancelled}) ->
        {:error, msg} = after_cancel(rd.conn, rd.sql, nil)
        {:error, rd, error_struct(msg, Process.get({__MODULE__, :sqlstate}))}

      # (#1068) The cancel of cancel/1 crossed the complete answer.
      late = Process.get({__MODULE__, :late_err}) ->
        {:error, rd, error_struct(late_text(late), nil)}

      true ->
        {:end, rd, rows}
    end
  end

  defp reader_error(rd, e) do
    conn = rd.conn

    msg =
      cond do
        Process.get({__MODULE__, :cancelled}) && !Process.get({__MODULE__, :busy}) ->
          {:error, m} = after_cancel(conn, rd.sql, e.message)
          m

        Process.get({__MODULE__, :busy}) ->
          # The answer did not reach 'Z' and the position in it is unknown,
          # or the link is lost. Close, so that no later call reads the rest.
          close_now(conn)
          Process.delete({__MODULE__, :busy})

          if String.contains?(e.message, "the connection is closed"),
            do: commit_outcome(e.message),
            else: "#{commit_outcome(e.message)}; the connection is closed"

        true ->
          commit_outcome(e.message)
      end

    {:error, rd, error_struct(msg, Process.get({__MODULE__, :sqlstate}))}
  end

  # (#816, owner rule) Read the rest of the answer and drop it. NO cancel
  # request, in or out of a transaction. The no-data deadline restarts at
  # each message, so a long answer that still comes is read to its end. When
  # the server sends nothing for the drain time, the driver closes the
  # connection (that is the only close before 'Z') and reports an error.
  defp reader_drain(rd) do
    if Process.get({__MODULE__, :busy}), do: drain_rest(rd.conn), else: :ok
  end

  # (#816, owner 2026-12-09) The caller must know what a close mid-answer means.
  defp drain_fail_text(why),
    do:
      "the drain after the early end of a stream failed: #{why}; the connection is closed. " <>
        "The server may still run the statement, and it rolls back an open transaction"

  defp drain_rest(conn) do
    Process.delete({__MODULE__, :resend_at})
    Process.put({__MODULE__, :deadline}, System.monotonic_time(:millisecond) + conn.drain_timeout)

    try do
      r = read_byte(conn)
      read_n(conn, 4)

      cond do
        r in [?D, ?Y, ?T, ?X, ?N, ?P, ?L, ?I] ->
          read_body(conn)
          drain_rest(conn)

        r == ?C ->
          on_tag(conn, read_body(conn) |> :binary.split(<<0>>) |> hd())
          drain_rest(conn)

        r == ?Z ->
          read_body(conn)
          at_ready(conn)

          if late = Process.get({__MODULE__, :late_err}),
            do: Logger.warning("smartwire: after the early end of a stream: " <> late_text(late))

          :ok

        r == ?E ->
          # A late server error: the stream is still in step after it.
          emsg = read_body(conn) |> :binary.split(<<0>>) |> hd() |> String.trim()
          if tx_open?(conn), do: set_tx(conn, 1, 1)
          drain_rest(conn)
          Logger.warning("smartwire: a server error after the early end of a stream: #{emsg}")
          :ok

        true ->
          # A message that the drain cannot frame: the position is lost.
          close_now(conn)
          {:error, %Error{message: drain_fail_text("it read the unknown message type #{r}")}}
      end
    rescue
      e ->
        # The deadline branch of on_timeout/2 has closed the socket (with no
        # cancel: there is no external-table load here). Close in any case.
        close_now(conn)
        inner = Exception.message(e)
        # The deadline text of on_timeout/2 speaks of a cancel; none was sent.
        why = if String.contains?(inner, "after the cancel"), do: "the server sent no data for #{conn.drain_timeout} ms (drain_timeout)", else: inner
        {:error, %Error{message: drain_fail_text(why)}}
    after
      Process.delete({__MODULE__, :deadline})
    end
  end

  # End of the statement in the reader: hand the socket back, free the
  # connection, then answer the caller.
  defp reader_finish(rd, reply, mode) do
    end_statement(rd.conn)

    if rd.owned do
      if mode == :caller_gone do
        # The owner exited. The answer is read to its end (or the socket is
        # closed already), so a close now is safe.
        close_now(rd.conn)
      else
        transfer_socket(rd.conn, rd.caller)
      end
    end

    :atomics.put(rd.conn.state, 6, 0)
    if mode == :reply, do: send(rd.caller, {rd.ref, reply})
  end

  @doc """
  Run a query with `?` placeholders bound by injection-safe client-side
  interpolation (NPS's simple-query channel has no server-side binds).
  Strings are single-quoted with every quote doubled — on NPS a backslash is
  a literal character, so quote-doubling is the complete defence.
  Placeholders inside string literals in the template are untouched.
  """
  def query_params(conn, sql, params) do
    query(conn, interpolate(sql, params))
  rescue
    e in Error -> {:error, e.message}
  end

  @doc "DDL/DML helper: `{:ok, affected_row_count}` (0 when the tag has none). For a text with several statements it is the total of the INSERT, UPDATE and DELETE counts (#635)."
  def execute(conn, sql) do
    case query(conn, sql) do
      {:ok, %Result{update_count: n}} -> {:ok, max(n, 0)}
      err -> err
    end
  end

  # ---- connect internals -------------------------------------------------------

  @doc false
  def tls_verification_requested?(opts) do
    mode =
      opts
      |> Keyword.get(:ssl_verify, "none")
      |> to_string()
      |> String.trim()
      |> String.downcase()

    mode != "none" or Keyword.get(opts, :ssl_root_cert) != nil
  end

  defp do_connect(conn, user, password, level, tls_opts, sess) do
    # 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
    send_msg(conn, <<@hsv2_client_begin::16, 6::16>>)
    hs_version = negotiate_version(conn, 6)

    # 2. database (string payloads are NUL-terminated)
    send_msg(conn, <<@hsv2_db::16>> <> conn.database <> <<0>>)
    expect_n(conn, "send_database")

    # 3. secure session: 'S' = server will do TLS (send SSL_CONNECT then
    # upgrade the socket in place); 'N' = proceed in the clear.
    send_msg(conn, <<@hsv2_ssl_negotiate::16, level::32>>)
    conn =
      case read_byte(conn) do
        ?N ->
          # (#134) cleartext has no forward secrecy; connect/1 closes the socket
          if Keyword.get(tls_opts, :require_forward_secrecy, false),
            do: raise(Error, message: @fs_needs_tls)

          # The answer byte is CLEARTEXT: an on-path attacker can flip 'S'
          # to 'N' and strip the TLS the caller demanded. Level 3 = "only
          # secured session" -- fail closed rather than proceed in the clear.
          if level >= 3 do
            raise Error,
              message:
                "server (or an on-path attacker) refused TLS ('N') but " <>
                  "security_level 3 requires a secured session; refusing " <>
                  "to continue in cleartext"
          end

          # Certificate verification requested is also a TLS requirement (#63).
          if tls_verification_requested?(tls_opts) do
            raise Error,
              message:
                "server (or an on-path attacker) refused TLS ('N') but " <>
                  "certificate verification was requested (ssl_verify/ssl_root_cert); " <>
                  "refusing to continue in cleartext"
          end

          conn

        ?S ->
          send_msg(conn, <<@hsv2_ssl_connect::16, 0::32>>)
          upgrade_tls(conn, tls_opts)
        other ->
          raise Error, message: "secure_session: byte #{other} (security_level #{level})"
      end

    # 4. HSV2 handshake
    send_msg(conn, <<@hsv2_user::16>> <> user <> <<0>>)
    expect_n(conn, "USER")
    send_msg(conn, <<@hsv2_protocol::16, 3::16, 5::16>>)
    expect_n(conn, "PROTOCOL")
    send_msg(conn, <<@hsv2_remote_pid::16, :erlang.unique_integer([:positive])::32>>)
    expect_n(conn, "REMOTE_PID")
    send_msg(conn, <<@hsv2_client_type::16, @client_type_odbc::16>>)
    expect_n(conn, "CLIENT_TYPE")

    if hs_version == @cp_version_5 do
      send_msg(conn, <<@hsv2_64bit_varlena::16, 1::16>>)
      expect_n(conn, "64BIT_VARLENA")
    end

    send_msg(conn, <<@hsv2_client_done::16, 0>>)

    # 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
    # base64 with trailing '=' stripped.
    conn = %{conn | backend: authenticate(conn, password, Keyword.get(tls_opts, :kerberos, false) == true)}

    # 6. session bootstrap. (#1024, owner decision 2026-12-11) The FIRST
    # statement announces the client version: NPS 11.2 refuses JSON, JSONB
    # and JSONPATH ("Client does not support JSON datatype") to an older
    # client, and sends them as their real types to this one. Every driver
    # sends the same value. A refusal fails the connect: it is never skipped.
    run_query(conn, "set client_version = '#{@client_version}'")
    # UTF-8 for frontend-computed text (dbos tuples keep the stored
    # encoding — see decode paths) + ISO dates.
    run_query(conn, "set nz_encoding to 'utf8'")
    run_query(conn, "set DateStyle to 'ISO'")

    # (#1073, contract section 6) The session settings, in rule_order, one
    # statement each. A statement that fails is never skipped: the connect
    # fails with the setting name, the server text and the source, and
    # connect/1 closes the socket.
    for set <- sess.sets do
      Logger.debug("smartwire: session setting #{set.name} = #{set.literal} (from #{set.source})")

      try do
        run_query(conn, set.sql)
      rescue
        e in Error ->
          reraise Error,
                  [message: "session setting '#{set.name}' failed: #{e.message} (from #{set.source}); the connection is closed"],
                  __STACKTRACE__
      end
    end

    if sess.query_timeout,
      do: Logger.debug("smartwire: session setting query_timeout = #{sess.query_timeout} (from #{sess.timeout_source})")

    conn
  end

  defp negotiate_version(conn, version) do
    case read_byte(conn) do
      ?N -> version
      ?M ->
        v = read_byte(conn) - ?0
        send_msg(conn, <<@hsv2_client_begin::16, v::16>>)
        negotiate_version(conn, v)
      other -> raise Error, message: "version negotiation: byte #{other}"
    end
  end

  defp authenticate(conn, password, kerberos) do
    t = case read_byte(conn) do
      ?N -> read_byte(conn)
      b -> b
    end
    if t != ?R, do: raise(Error, message: "auth: expected 'R' got #{t}")

    <<code::signed-32>> = read_n(conn, 4)
    cond do
      # (#1072) kerberos: true means that the server must prove its identity
      # with an AP-REP. A server that lets the client in with no Kerberos
      # exchange, or asks for a password, has proved nothing: refuse. The
      # driver has no password here and never falls back to one.
      kerberos and code != 2 ->
        why =
          cond do
            code == @auth_req_ok -> "accepted the login with no Kerberos exchange"
            code in [@auth_req_password, @auth_req_md5, @auth_req_sha256] -> "asks for a password login (authentication code #{code})"
            code in [7, 8] -> "asks for the GSS-API login (authentication code #{code}), in which NPS sends no AP-REP"
            true -> "asks for authentication code #{code}"
          end

        raise Error,
          message:
            "kerberos: true was given, but the server #{why}, so it did not prove its identity; " <>
              "the driver refuses the connection and sends no password"

      code == 2 and kerberos ->
        kerberos_sendauth(conn)

      # (#753, #1072) The server asks for Kerberos and the caller did not.
      # NPS also asks for it for a user that does not exist. The driver
      # never starts Kerberos by itself.
      code == 2 ->
        raise Error,
          message:
            "the server asks for Kerberos login (authentication code 2); give the connect option " <>
              "kerberos: true to log in with the Kerberos ticket of this user (see the Kerberos " <>
              "section of the Elixir README). NPS also asks for Kerberos when the user does not exist on the server"

      code == @auth_req_ok -> :ok
      code == @auth_req_password -> send_msg(conn, password <> <<0>>)
      code in [@auth_req_md5, @auth_req_sha256] ->
        salt = read_n(conn, 2)
        alg = if code == @auth_req_md5, do: :md5, else: :sha256
        digest = :crypto.hash(alg, salt <> password)
        b64 = digest |> Base.encode64() |> String.trim_trailing("=")
        send_msg(conn, b64 <> <<0>>)
      # #753: NPS asks for Kerberos (code 1 Kerberos 4, code 2 Kerberos 5) for a
      # Kerberos-mapped user, and also for a user that does not exist. The text
      # "unsupported auth code 2" named neither cause. Say what the server asks
      # for, that this driver lacks it, and who supports it.
      code in [1, 7, 8] ->
        raise Error,
          message:
            "the server asks for a Kerberos (GSS) login with authentication code #{code}, " <>
              "which this driver does not support: it has only the Kerberos 5 login of " <>
              "authentication code 2 (see the Kerberos section of the Elixir README). " <>
              "NPS also asks for Kerberos when the user does not exist on the server"
      true -> raise Error, message: "unsupported auth code #{code}"
    end
    auth_response(conn, nil)
  end

  # (#1072) The krb5 "sendauth" exchange of authentication code 2, as
  # libsmartwire and the Python driver do it. The helper program makes the
  # AP-REQ BEFORE the first byte goes out: a failure of Kerberos then leaves
  # no half exchange on the wire. Lengths here count only the bytes after
  # them (the other messages of the handshake count their own 4 bytes).
  #   -> int32 19 "KRB5_SENDAUTH_V1.0\0", int32 8 "netezza\0"
  #   <- 1 byte, 0 = accepted
  #   -> int32 n, the bare AP-REQ
  #   <- int32 status (0 = accepted), int32 n, the bare AP-REP
  # The AP-REP is the ONLY proof that the peer holds the service key. A
  # missing AP-REP, a bad one, or a helper that fails is a refused
  # connection. There is no path from here to a password login.
  @max_krb_token 1024 * 1024

  defp kerberos_sendauth(conn) do
    {port, ap_req} =
      case SmartWire.Kerberos.start(conn.host) do
        {:ok, port, ap_req} -> {port, ap_req}
        {:error, msg} -> raise Error, message: msg <> "; the driver sent no login data"
      end

    try do
      transport_send(conn, <<19::32, "KRB5_SENDAUTH_V1.0", 0>>)
      transport_send(conn, <<8::32, "netezza", 0>>)

      case read_byte(conn) do
        0 -> :ok
        ack -> raise Error, message: "Kerberos: the server refused the sendauth handshake (answer byte #{ack}); " <>
                                      "Kerberos may not be enabled for this database or user"
      end

      transport_send(conn, <<byte_size(ap_req)::32>> <> ap_req)
      <<status::signed-32>> = read_n(conn, 4)

      if status != 0 do
        raise Error, message: "Kerberos: the server refused the AP-REQ (status #{status}): the ticket is for " <>
                                "another service principal, or the keytab of the server does not match the KDC"
      end

      <<len::signed-32>> = read_n(conn, 4)

      if len <= 0 or len > @max_krb_token do
        raise Error, message: "Kerberos: the server sent no AP-REP (length #{len}), so it did not prove its " <>
                                "identity; the driver refuses the connection"
      end

      ap_rep = read_n(conn, len)

      case SmartWire.Kerberos.verify(port, ap_rep) do
        :ok -> :ok
        {:error, msg} -> raise Error, message: msg <> "; the driver refuses the connection"
      end
    after
      SmartWire.Kerberos.close(port)
    end
  end

  # Consume the auth response stream up to ReadyForQuery ('Z'). Returns the
  # BackendKeyData {pid, key} of 'K', the key of the cancel request (#188).
  defp auth_response(conn, backend) do
    r = read_byte(conn)
    unless r in [?R, ?N, ?E], do: read_n(conn, 8)
    case r do
      ?R -> read_n(conn, 4); auth_response(conn, backend)
      ?K ->
        <<pid::signed-32, key::signed-32>> = read_n(conn, 8)
        auth_response(conn, {pid, key})
      ?Z -> backend
      ?E ->
        raise Error, message: "authentication failed: " <> handshake_error_text(conn)
      _ -> auth_response(conn, backend)
    end
  end

  # (#273) The text of a handshake 'E'. Live NPS 7.2 and 11.2 send two forms
  # (evidence on #238): a bad password gets a bare NUL-terminated text; a
  # wrong database gets a FRAMED text (a 4-byte zero marker, an int32
  # length, the text). The old reader split everything at the first NUL, so
  # the zero marker gave an empty reason. A text never starts with a NUL or
  # 0xFF byte, so such a first byte means a frame: the marker and the length,
  # or the length alone. The reader reads at most the frame, never past it,
  # and stops at one deadline: an 'E' that does not end cannot block connect.
  @max_hs_error 65_536

  defp handshake_error_text(conn) do
    deadline = System.monotonic_time(:millisecond) + min(conn.timeout || 30_000, 5_000)

    text =
      case hs_recv(conn, 1, deadline) do
        {:ok, <<b>>} when b in [0, 0xFF] ->
          with {:ok, rest} <- hs_recv(conn, 3, deadline),
               <<v::signed-32>> = <<b>> <> rest,
               {:ok, len} <- if(v in [0, -1], do: hs_int(conn, deadline), else: {:ok, v}) do
            if len < 0 or len > @max_hs_error,
              do: raise(Error, message: "authentication failed: error message length #{len} out of range")

            elem(hs_recv(conn, len, deadline), 1)
          else
            {:short, _} -> ""
          end

        {:ok, first} ->
          hs_bare(conn, deadline, first)

        {:short, _} ->
          ""
      end

    case text |> :binary.split(<<0>>) |> hd() |> String.trim() do
      "" -> "the server gave no reason (check the database name, the user name and the password)"
      t -> t
    end
  end

  defp hs_int(conn, deadline) do
    case hs_recv(conn, 4, deadline) do
      {:ok, <<v::signed-32>>} -> {:ok, v}
      short -> short
    end
  end

  # A bare text: read to the NUL, the end of the link, the size cap or the
  # deadline, and keep what came.
  defp hs_bare(conn, deadline, acc) do
    if byte_size(acc) >= @max_hs_error or :binary.last(acc) == 0 do
      acc
    else
      case hs_recv(conn, 1, deadline) do
        {:ok, b} -> hs_bare(conn, deadline, acc <> b)
        {:short, _} -> acc
      end
    end
  end

  # Read n bytes before the deadline: {:ok, bytes}, or {:short, what came}
  # when the link ends or the deadline passes first.
  defp hs_recv(conn, n, deadline, acc \\ <<>>) do
    left = deadline - System.monotonic_time(:millisecond)

    cond do
      n == 0 ->
        {:ok, acc}

      left <= 0 ->
        {:short, acc}

      true ->
        r =
          if conn.transport == :ssl,
            do: :ssl.recv(conn.sock, n, left),
            else: :gen_tcp.recv(conn.sock, n, left)

        case r do
          {:ok, data} ->
            hs_recv(conn, n - byte_size(data), deadline, acc <> data)

          {:error, :timeout} ->
            # A timed-out recv of n bytes leaves the bytes that came in the
            # socket buffer: take them, at most n (the connect fails anyway).
            rest =
              case if(conn.transport == :ssl, do: :ssl.recv(conn.sock, 0, 0), else: :gen_tcp.recv(conn.sock, 0, 0)) do
                {:ok, d} -> binary_part(d, 0, min(byte_size(d), n))
                _ -> <<>>
              end

            {:short, acc <> rest}

          {:error, _} ->
            {:short, acc}
        end
    end
  end

  # Upgrade the socket to TLS in place.
  #
  # Verification (GH #3) is opt-in via :ssl_verify / :ssl_root_cert and OFF by
  # default. That is not a placeholder for "we will turn it on later": appliances
  # in the field are NOT re-keyed to suit a client, so the driver has to work
  # against whatever certificate is already there — commonly one that expired
  # years ago. Encryption without verification is what is actually reachable on
  # an untouched appliance, so it stays the default, and the operator is warned
  # once per process rather than silently reassured.
  @tls_floor_fix "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart"

  defp upgrade_tls(%__MODULE__{sock: tcp} = conn, connect_opts) do
    # Idempotent: under a Mix app :ssl is already up (extra_applications),
    # but plain `elixir script.exs` runs need it started explicitly.
    {:ok, _} = Application.ensure_all_started(:ssl)
    # NPS 7.2 negotiates TLS 1.2 with static-RSA AES suites (AES256-SHA256)
    # that OTP's default list no longer offers, so the list is built from :all.
    # #179: TLS 1.2 is the floor, and the suites that OpenSSL security level 1
    # with DEFAULT drops (RC4, DES, 3DES, MD5) are removed. A rack that offers
    # only TLS 1.0 is refused with the fix. TLS 1.3 is offered first (#134).
    versions = [:"tlsv1.3", :"tlsv1.2"]

    ciphers =
      versions
      |> Enum.flat_map(&:ssl.cipher_suites(:all, &1))
      |> Enum.uniq()
      |> Enum.reject(&(&1.cipher in [:rc4_128, :des_cbc, :"3des_ede_cbc"] or &1.mac == :md5))
    mode =
      connect_opts
      |> Keyword.get(:ssl_verify, "none")
      |> to_string()
      |> String.trim()
      |> String.downcase()

    root = Keyword.get(connect_opts, :ssl_root_cert)
    # Naming a certificate to trust and then not verifying against it is never
    # what anyone means, so a root cert on its own implies "ca".
    mode = if mode == "none" and root != nil, do: "ca", else: mode

    unless mode in ["none", "ca", "full"] do
      raise Error,
        message:
          "ssl_verify must be none, ca or full (got #{inspect(mode)}). Use \"ca\" with " <>
            "ssl_root_cert for a self-signed appliance certificate; \"full\" also checks " <>
            "the hostname and cannot pass against a stock appliance certificate."
    end

    base = [
      server_name_indication: String.to_charlist(conn.host),
      versions: versions,
      ciphers: ciphers
    ]

    opts =
      if mode == "none" do
        warn_unverified_tls_once()
        base ++ [verify: :verify_none]
      else
        base ++ verify_opts(mode, root, conn.host)
      end

    case :ssl.connect(tcp, opts, 10_000) do
      {:ok, ssl} ->
        check_forward_secrecy(ssl, Keyword.get(connect_opts, :require_forward_secrecy, false))
        %{conn | transport: :ssl, sock: ssl}

      {:error, why} ->
        if tls_not_tls?(why) do
          raise Error,
            message:
              "TLS handshake failed: the server answered with non-TLS bytes after accepting " <>
                "TLS; check the host and port (#{inspect(why)})."
        end

        if tls_version_failure?(why) do
          raise Error,
            message:
              "TLS handshake failed: the server offers no TLS 1.2 or later (#{inspect(why)}). " <>
                "This driver needs TLS 1.2: on the appliance, #{@tls_floor_fix}."
        end

        tls_failed(why, mode, conn.host)
    end
  end

  # Only a protocol_version alert, sent by either side, means the server has
  # no TLS 1.2 or later (#179). No text match: an unrelated error must never
  # get the enable_tls_v12 advice.
  defp tls_version_failure?({:tls_alert, {:protocol_version, _}}), do: true
  defp tls_version_failure?({:tls_alert, :protocol_version}), do: true
  defp tls_version_failure?(_why), do: false

  # Non-TLS bytes after 'S' (a plaintext 'E' frame, a proxy, the wrong port):
  # OTP reports an unexpected_message alert with unsupported_record_type.
  defp tls_not_tls?({:tls_alert, {:unexpected_message, msg}}),
    do: to_string(msg) =~ "unsupported_record_type"

  defp tls_not_tls?(_why), do: false

  defp tls_failed(why, "none", _host) do
    raise Error, message: "TLS handshake failed: #{inspect(why)}"
  end

  defp tls_failed(why, mode, host) do
    raise Error,
      message:
        "TLS certificate verification failed for #{host} (ssl_verify=#{mode}): " <>
          "#{inspect(why)}. Appliances ship certificates that no system trust store " <>
          "contains - pass ssl_root_cert pointing at the appliance certificate (copy " <>
          "it from <data-dir>/security/server-cert.pem). A stock appliance certificate " <>
          "has no subjectAltName and is long expired, so neither ca nor full can pass " <>
          "against one until it is rotated - use ssl_verify: \"none\" to encrypt " <>
          "without verifying, which is what an untouched appliance supports."
  end

  @doc """
  True when a TLS session with this protocol and key exchange has forward
  secrecy (#134). TLS 1.3 always has it. Below TLS 1.3 only an ephemeral
  (EC)DHE key exchange has it; RSA key exchange (NPS 7.2: `AES256-SHA256`) and
  plain PSK do not.
  """
  def forward_secret?(:"tlsv1.3", _key_exchange), do: true

  def forward_secret?(_protocol, key_exchange),
    do: key_exchange in [:ecdhe_rsa, :ecdhe_ecdsa, :dhe_rsa, :dhe_dss, :ecdhe_psk, :dhe_psk]

  # #134: runs after the TLS handshake and before the first HSV2 user frame,
  # so a refusal sends no user name, password or Kerberos token.
  defp check_forward_secrecy(ssl, required) do
    {protocol, suite} =
      case :ssl.connection_information(ssl, [:protocol, :selected_cipher_suite]) do
        {:ok, info} -> {info[:protocol], info[:selected_cipher_suite]}
        {:error, why} ->
          :ssl.close(ssl)
          raise Error, message: "TLS session information unavailable: #{inspect(why)}"
      end

    kx = if is_map(suite), do: Map.get(suite, :key_exchange), else: nil

    unless forward_secret?(protocol, kx) do
      desc = "#{tls_protocol_name(protocol)} #{suite_name(suite)}"

      if required do
        :ssl.close(ssl)

        raise Error,
          message:
            "TLS session has no forward secrecy (protocol #{tls_protocol_name(protocol)}, " <>
              "cipher #{suite_name(suite)}); require_forward_secrecy refuses it, so the " <>
              "connection was closed before authentication."
      end

      Logger.warning(
        "smartwire: TLS session without forward secrecy (#{desc}): a recorded session " <>
          "can be decrypted later with the server's RSA key; set require_forward_secrecy " <>
          "to refuse such sessions"
      )
    end

    :ok
  end

  defp tls_protocol_name(:"tlsv1.3"), do: "TLSv1.3"
  defp tls_protocol_name(:"tlsv1.2"), do: "TLSv1.2"
  defp tls_protocol_name(:"tlsv1.1"), do: "TLSv1.1"
  defp tls_protocol_name(:tlsv1), do: "TLSv1"
  defp tls_protocol_name(other), do: to_string(other)

  defp suite_name(suite) when is_map(suite) do
    to_string(:ssl.suite_to_openssl_str(suite))
  rescue
    _ -> inspect(suite)
  end

  defp suite_name(suite), do: inspect(suite)

  # Verification options for "ca"/"full".
  #
  # Erlang's :ssl is its OWN TLS implementation, not an OpenSSL binding, so the
  # PARTIAL_CHAIN flag every other port uses has no counterpart here. OTP refuses
  # a self-signed peer certificate supplied through cacerts on its own — verified
  # OUTSIDE this driver with a plain :ssl client and server, where it fails
  # identically at ssl_handshake.erl:2123 regardless of basicConstraints CA:TRUE
  # or CA:FALSE.
  #
  # The route OTP does provide is verify_fun. It IS called for this case, with the
  # atom :selfsigned_peer (NOT :selfsigned_peer_cert — matching the wrong name is
  # why an earlier attempt looked like verify_fun was never consulted at all).
  # Accepting it ONLY when the presented certificate is byte-identical to the one
  # pinned is a stronger statement than chain validation, and is exactly what
  # "pin this certificate" means.
  @doc false
  def verify_opts(mode, nil, _host) do
    # No pinned certificate: ordinary chain validation against the system store.
    [verify: :verify_peer, depth: 10, cacerts: :public_key.cacerts_get()] ++
      hostname_check(mode)
  end

  def verify_opts(mode, root, host) do
    # ssl_root_cert accepts a single path OR a list of paths, so several
    # appliances can be trusted by one connection profile without maintaining a
    # concatenated bundle by hand. Every certificate found across the files
    # becomes a pin candidate.
    pins =
      root
      |> List.wrap()
      |> Enum.flat_map(fn path ->
        case File.read(path) do
          {:ok, pem} ->
            case :public_key.pem_decode(pem) do
              [] ->
                raise Error, message: "ssl_root_cert=#{inspect(path)} contains no PEM certificate"

              entries ->
                Enum.map(entries, fn {_, der, _} -> der end)
            end

          {:error, reason} ->
            raise Error,
              message: "ssl_root_cert=#{inspect(path)} could not be read: #{inspect(reason)}"
        end
      end)

    verify_fun =
      {fn
         # "I cannot tie this to a trust anchor" — accept ONLY an exact match
         # against the pinned certificate.
         cert, {:bad_cert, reason}, state
         when reason in [:selfsigned_peer, :selfsigned_peer_cert, :unknown_ca] ->
           if :public_key.pkix_encode(:OTPCertificate, cert, :otp) in state.pins do
             # #85: accepting here ends OTP path validation, so the
             # customize_hostname_check of "full" never runs. Under "full"
             # the pinned certificate must also name the host; under "ca"
             # the pin alone binds, as documented.
             if state.mode != "full" or pinned_host_ok?(cert, state.host) do
               {:valid, state}
             else
               {:fail, {:bad_cert, :hostname_check_failed}}
             end
           else
             {:fail, {:bad_cert, :pinned_certificate_mismatch}}
           end

         # Everything else stays a failure: expiry, bad signature, name mismatch.
         _cert, {:bad_cert, reason}, _state ->
           {:fail, {:bad_cert, reason}}

         _cert, {:extension, _}, state ->
           {:unknown, state}

         _cert, :valid, state ->
           {:valid, state}

         _cert, :valid_peer, state ->
           {:valid, state}
       end, %{pins: pins, mode: mode, host: host}}

    [verify: :verify_peer, depth: 10, cacerts: pins, verify_fun: verify_fun] ++
      hostname_check(mode)
  end

  # #85: the name check for a pinned certificate under "full", the same
  # rule as the https match_fun that hostname_check("full") configures. An
  # IP host is checked against the iPAddress subjectAltName entries.
  defp pinned_host_ok?(cert, host) do
    chost = String.to_charlist(host)

    ref =
      case :inet.parse_address(chost) do
        {:ok, ip} -> [ip: ip]
        {:error, _} -> [dns_id: chost]
      end

    :public_key.pkix_verify_hostname(cert, ref,
      match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
    )
  end

  # Hostname checking is "full" only: a stock appliance certificate has no
  # subjectAltName, so demanding a match in "ca" would make the only workable
  # mode unusable. Under verify_peer OTP checks the name unless told otherwise.
  defp hostname_check("full"),
    do: [customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]]

  defp hostname_check(_),
    do: [customize_hostname_check: [match_fun: fn _ref, _pres -> true end]]

  # Once per PROCESS, not per connection: a pool opening hundreds of connections
  # must not bury the log, but the operator must still be told the channel is
  # unauthenticated.
  defp warn_unverified_tls_once do
    if :persistent_term.get({__MODULE__, :tls_warned}, false) do
      :ok
    else
      :persistent_term.put({__MODULE__, :tls_warned}, true)

      IO.warn(
        "smartwire: TLS is encrypting this connection but NOT verifying the server " <>
          "certificate, so it is not protected against an active man-in-the-middle. " <>
          "Fix: ssl_verify: \"ca\" with ssl_root_cert: <pem>, pinning the appliance " <>
          "certificate from <data-dir>/security/server-cert.pem.",
        []
      )
    end
  end

  # ---- query channel -----------------------------------------------------------

  # Returns one %Result{} per statement, in order, or raises Error.
  defp run_query(conn, sql) do
    Process.delete({__MODULE__, :server_err})
    Process.delete({__MODULE__, :notices})
    co_reset()
    if blank_sql?(sql), do: raise(Error, message: "empty SQL statement: nothing was sent to the server")
    # (#1068) A late 'E' of the last statement is read first, never as the
    # answer of this one. It fails the open transaction, so the check below
    # refuses the statement, and a COMMIT becomes a ROLLBACK with 40000.
    absorb_late(conn)

    # (#237) In a failed transaction NPS ignores every statement and still
    # answers with a tag, and it answers COMMIT with "COMMIT" while it rolls
    # back. So refuse the statement here, and make COMMIT a ROLLBACK that
    # reports a failure: nothing may read as committed.
    if tx_failed?(conn) and not first_keyword_is?(sql, "ROLLBACK") do
      if first_keyword_is?(sql, "COMMIT") do
        try do
          run_query(conn, "ROLLBACK")
        rescue
          e in Error ->
            # (#254) The server never commits an aborted transaction, and a
            # lost session ends it too: the result is a rollback either way.
            raise Error,
              message:
                "the transaction was rolled back, not committed: a statement in it failed, and the " <>
                  "ROLLBACK sent in place of COMMIT failed too: #{e.message} (SQLSTATE 40000)"
        end

        raise Error,
          message: "the transaction was rolled back, not committed: a statement in it failed (SQLSTATE 40000)"
      end

      raise Error, message: @aborted_msg
    end

    # ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
    transport_send(conn, <<?P, 0xFF, 0xFF, 0xFF, 0xFF>> <> sql <> <<0>>)
    # (#254) Only now can a COMMIT of this text have reached the server.
    co_put(sent: true, sql: sql, kws: :lazy, first_commit: first_keyword_is?(sql, "COMMIT"))
    Process.put({__MODULE__, :busy}, true)
    Process.delete({__MODULE__, :ext_refused})
    Process.delete({__MODULE__, :ext_abort})
    # (#862) the unload files that this statement creates
    Process.delete({__MODULE__, :unload_created})
    # (#237) the finished statements of this text, newest first, and the
    # first statement error, raised at 'Z'
    Process.put({__MODULE__, :results}, [])
    Process.delete({__MODULE__, :stmt_err})
    recv_loop(conn, nil, nil, -1, nil)
  rescue
    e0 in Error ->
      # (#862) Remove the unload files of this failed statement first: the
      # ROLLBACK below starts a new statement.
      e0 = %{e0 | message: remove_failed_unloads(e0.message)}
      # (#254) Add the COMMIT outcome first: the ROLLBACK below starts a new
      # record.
      e = %{e0 | message: commit_outcome(e0.message)}

      # (#237) The server answered COMMIT itself with an error while the
      # transaction is still open by the tags. NPS (like PostgreSQL) ends the
      # transaction there; send ROLLBACK (as JDBC #140 and C #153), so that
      # client and server agree that it is over. Only when the stream is in
      # step ('Z' read): a broken stream cannot carry a ROLLBACK.
      if Process.delete({__MODULE__, :server_err}) == true and tx_open?(conn) and
           !Process.get({__MODULE__, :cancelled}) and first_keyword_is?(sql, "COMMIT") do
        rb =
          try do
            run_query(conn, "ROLLBACK")
            ""
          rescue
            e2 in Error -> " (the ROLLBACK failed: #{e2.message})"
          end

        set_tx(conn, 0, 0)
        reraise Error, [message: "#{e.message}; the transaction is rolled back#{rb}"], __STACKTRACE__
      else
        reraise e, __STACKTRACE__
      end
  end

  # (#254) A message that ends the answer of the statement, at 'Z'.
  defp at_ready(conn) do
    # (#282) 'Z' right after a COMMIT tag and its notice: the notice is that
    # COMMIT's, as no other statement came.
    c = co()
    if c.after_commit and c.ci_after, do: co_commit_err(ci_error(c.ci_after))
    co_put(z_seen: true, ci_after: nil)
    Process.delete({__MODULE__, :busy})
    # (#1068) A cancel that went out can cross the complete answer.
    late_after_z(conn)
  end

  # The response loop. State: result | dbos descriptor | update count |
  # open unload file. Each message is [ctrl byte][4-byte marker][...].
  defp recv_loop(conn, res, dbos, count, unload) do
    r = read_byte(conn)
    read_n(conn, 4)

    case first_message(conn, r) do
      :late ->
        recv_loop(conn, res, dbos, count, unload)

      {:err, emsg} ->
        on_other_message()
        server_error(conn, emsg, unload)

      :no ->
        unless r in [?N, ?C, ?Z], do: on_other_message()
        dispatch(r, conn, res, dbos, count, unload)
    end
  end

  # A server error of a statement. Drain to ReadyForQuery BEFORE raising, or
  # the connection desyncs one message per statement (found live).
  defp server_error(conn, emsg, unload) do
    if unload, do: File.close(unload)
    # (#237) An error inside a transaction leaves it failed on the server.
    if tx_open?(conn), do: set_tx(conn, 1, 1)
    drain_to_ready(conn)
    Process.put({__MODULE__, :server_err}, true)

    # (#817) Keep the code of the FIRST server error of the call: a later
    # ROLLBACK that the driver sends must not replace it.
    e = Error.server(emsg)
    unless Process.get({__MODULE__, :sqlstate}), do: Process.put({__MODULE__, :sqlstate}, {e.sqlstate, e.rule, emsg})

    case Process.get({__MODULE__, :ext_load_err}) do
      nil -> raise e
      local -> raise %{e | message: load_failure_message(local, emsg)}
    end
  end

  # (#816) One message whose type byte and marker are read. The stream
  # reader calls it too, for a message type that the stream does not read
  # itself: the rest of that answer is then read here, as before.
  defp dispatch(r, conn, res, dbos, count, unload) do
    case r do
      ?Z ->
        # ReadyForQuery: length (always 0) + empty body — statement done
        read_body(conn)
        at_ready(conn)

        # A containment refusal is raised only now: raising where it happened
        # would leave the connection out of phase for the next statement.
        case Process.delete({__MODULE__, :ext_refused}) do
          nil -> :ok
          msg -> raise Error, message: msg
        end

        # (#292) 'Z' without an 'E' after our EXTAB_ERROR frame: still an error,
        # and an open transaction is failed (the load did not run).
        if local = Process.get({__MODULE__, :ext_load_err}) do
          if tx_open?(conn), do: set_tx(conn, 1, 1)
          raise Error, message: load_failure_message(local, "")
        end

        # PARSER ABORT: 'x' and then 'Z' with no 'E' never reads as success.
        if Process.delete({__MODULE__, :ext_abort}) do
          if tx_open?(conn), do: set_tx(conn, 1, 1)
          raise Error, message: "external table: the server stopped the load (parser abort) and sent no error text"
        end

        # (#237) A statement with rows but no tag still counts (not seen live).
        if res, do: push_result(res, count)

        case Process.delete({__MODULE__, :stmt_err}) do
          # (#254) a rolled-back COMMIT of the text is an error, never success
          nil ->
            if c = co().commit_err, do: raise(Error, message: c)
            Process.delete({__MODULE__, :results}) |> Enum.reverse()

          msg ->
            raise Error, message: msg
        end

      ?I ->
        # (#237) EmptyQueryResponse. Live NPS 7.2 and 11.2 frame it like every
        # other message: marker, int32 length 1, one NUL byte, and then 'Z'
        # follows. The old code returned here and left the body and the 'Z' in
        # the stream, so every later call read the answer of the call before
        # it. It gives no result.
        read_body(conn)
        # (#254) An empty statement inside a text: the tags may no longer
        # match the statements, so the statement list is not used.
        if co_kws() != [], do: co_put(count_bad: true)
        recv_loop(conn, res, dbos, count, unload)

      ?T ->
        recv_loop(conn, %Result{columns: msg_columns(conn), rows: []}, dbos, count, unload)

      ?D ->
        case msg_text_row(conn, res) do
          {:row, row} -> recv_loop(conn, %{res | rows: [row | res.rows]}, dbos, count, unload)
          # (#1003) as a bad CHAR value of a table row: read to 'Z', then raise
          {:charset, e} -> raise charset_failure(conn, res, e)
        end

      ?X ->
        recv_loop(conn, res, msg_dbos(conn), count, unload)

      ?Y ->
        row = msg_dbos_row(conn, res, dbos)
        recv_loop(conn, %{res | rows: [row | res.rows]}, dbos, count, unload)

      ?C ->
        # CommandComplete: tag like "INSERT 0 5" / "UPDATE 3"
        tag = read_body(conn) |> :binary.split(<<0>>) |> hd()

        # (#862 review) This statement of the SQL text ended well, so its
        # unload file is a good result: an error of a LATER statement must not
        # remove it. A recorded local file error keeps the file listed.
        if Process.get({__MODULE__, :ext_refused}) == nil and Process.get({__MODULE__, :ext_load_err}) == nil,
          do: Process.delete({__MODULE__, :unload_created})

        # (#237) Each tag closes one statement (live: "SELECT 1; SELECT 2"
        # gives P T D C P T D C Z). The tag "*ABORT STATE*" means that the
        # server ignored the statement: it must never read as success.
        case on_tag(conn, tag) do
          "*ABORT STATE*" ->
            unless Process.get({__MODULE__, :stmt_err}),
              do: Process.put({__MODULE__, :stmt_err}, "the server ignored the statement: " <> @aborted_msg)

          _ ->
            push_result(res, parse_tag(tag, -1), tag)
        end

        recv_loop(conn, nil, dbos, parse_tag(tag, count), unload)

      ?E ->
        emsg = read_body(conn) |> :binary.split(<<0>>) |> hd() |> String.trim()
        server_error(conn, emsg, unload)

      x when x in [?N, ?P, ?L] ->
        body = read_body(conn)
        if x == ?N, do: on_notice(body)
        recv_loop(conn, res, dbos, count, unload)

      # ---- external-table data channel (REMOTESOURCE 'odbc') ---------------
      ?u ->
        recv_loop(conn, res, dbos, count, ext_unload_init(conn))

      ?U ->
        unload || raise Error, message: "'U' before 'u'"
        ext_unload_data(conn, unload)
        recv_loop(conn, res, dbos, count, nil)

      ?l ->
        ext_load_file(conn)
        recv_loop(conn, res, dbos, count, unload)

      ?x ->
        read_n(conn, 4)

        # (#292) After our EXTAB_ERROR frame, and (PARSER ABORT, live in the
        # Rust B2 run) when the bad rows of a load reach MAXERRORS, the server
        # sends 'x' and then 'e' (the log file), 'E' and 'Z'. Read on to 'Z'
        # as for any statement: 'e' writes the log, 'E' raises the server
        # error after the drain. The old code sent a cancel and read 'e' as a
        # plain message, which lost the stream position; a close mid-answer
        # can restart NPS 7.2. A 'Z' with no 'E' after 'x' is still an error.
        unless Process.get({__MODULE__, :ext_load_err}) do
          Process.put({__MODULE__, :ext_abort}, true)

          # Guard, as after our EXTAB_ERROR frame: a server that sends no 'Z'
          # gets a cancel at half and at full drain time, then the close (the
          # #188 order). No cancel goes out now: the server ends the
          # statement itself.
          unless Process.get({__MODULE__, :deadline}) do
            now = System.monotonic_time(:millisecond)
            Process.put({__MODULE__, :deadline}, now + drain_ms())
            if conn.backend, do: Process.put({__MODULE__, :resend_at}, now + div(drain_ms(), 2))
          end
        end

        recv_loop(conn, res, dbos, count, unload)

      ?e ->
        ext_receive_log_file(conn)
        recv_loop(conn, res, dbos, count, unload)

      other ->
        # (#237 review) A whole frame of an unknown type ends at a message
        # boundary, so the stream can be recovered. A length outside the
        # limits means the stream is not where we think: query_multi/2 closes.
        <<len::signed-32>> = read_n(conn, 4)

        if len < 0 or len > @ext_max_block_size,
          do: raise(Error, message: "unexpected message type #{other} with length #{len}")

        read_n(conn, len)
        recover_at_boundary(conn, "unexpected message type #{other}")
    end
  end

  # ---- row messages, shared by recv_loop/5 and the stream reader (#816) ----------

  # 'T' RowDescription: the list of {name, type_oid}.
  defp msg_columns(conn) do
    body = read_body(conn)

    {cols, _} =
      whole_frame(conn, "T", fn ->
        <<n::16, rest::binary>> = body

        Enum.reduce(1..n//1, {[], rest}, fn _, {acc, bin} ->
          [name, bin] = :binary.split(bin, <<0>>)
          <<oid::signed-32, _typlen::16, _mod::32, _fmt::8, bin::binary>> = bin
          {[{name, oid} | acc], bin}
        end)
      end)

    Enum.reverse(cols)
  end

  # 'D' PG-style row: null bitmap (MSB first) + length-prefixed values.
  # On our UTF-8 session every 'D'-format value is UTF-8. Returns {:row, row},
  # or {:charset, e} for a value that is not UTF-8 (#1003).
  # The type OIDs of JSON, JSONB and JSONPATH in a row description (NPS 11.2).
  @json_oids [2652, 2653, 2654]

  defp msg_text_row(conn, res) do
    body = read_body(conn)
    res || recover_at_boundary(conn, "'D' before 'T'")
    n = length(res.columns)

    whole_frame(conn, "D", fn ->
      bm_bytes = div(n + 7, 8)
      <<bm::binary-size(bm_bytes), rest::binary>> = body
      oids = res.columns |> Enum.map(&elem(&1, 1)) |> List.to_tuple()

      # (#1003) The frame is cut into values first: a frame error stays a
      # malformed message (recovered with a cancel). Then each value must be
      # UTF-8. A bad value is a CharsetError, which comes back as a value: a
      # raise inside whole_frame/3 would send a cancel for a decode error.
      {vals, _} =
        Enum.reduce(0..(n - 1)//1, {[], rest}, fn i, {acc, bin} ->
          present = Bitwise.band(Bitwise.bsr(:binary.at(bm, div(i, 8)), 7 - rem(i, 8)), 1)

          if present == 1 do
            <<incl::signed-32, bin::binary>> = bin
            vlen = incl - 4
            <<v::binary-size(vlen), bin::binary>> = bin
            {[v | acc], bin}
          else
            {[nil | acc], bin}
          end
        end)

      vals = Enum.reverse(vals)

      try do
        # (#1063, contract 9.11) A JSON, JSONB or JSONPATH value has no fixed
        # encoding on the wire, in a text row too (measured on NPS 11.2):
        # UTF-8, else LATIN9, under json_encoding. Every other value is UTF-8.
        vals =
          for {v, i} <- Enum.with_index(vals) do
            cond do
              v == nil -> nil
              elem(oids, i) in @json_oids -> SmartWire.Dbos.json_text(v, conn.json_encoding, i, "a JSON, JSONB or JSONPATH value")
              true -> SmartWire.Dbos.strict_utf8(v, i, "a text value")
            end
          end

        {:row, for({v, i} <- Enum.with_index(vals), do: v && text_row_value(v, elem(oids, i)))}
      rescue
        e in SmartWire.Dbos.CharsetError -> {:charset, e}
      end
    end)
  end

  # 'X' dbos tuple descriptor (real-table scans use dbos, not 'D').
  defp msg_dbos(conn) do
    body = read_body(conn)
    whole_frame(conn, "X", fn -> SmartWire.Dbos.parse(body) end)
  end

  # 'Y' one dbos row.
  defp msg_dbos_row(conn, res, dbos) do
    body = read_body(conn)
    res || recover_at_boundary(conn, "'Y' before 'T'")
    dbos || recover_at_boundary(conn, "'Y' before 'X'")
    case dbos_row(conn, res, dbos, body) do
      {:row, row} -> row
      {:charset, e} -> raise charset_failure(conn, res, e)
    end
  end

  # (#954) A charset error comes back as a value: a raise inside
  # whole_frame/3 would go to recover_at_boundary/2, which sends a cancel.
  defp dbos_row(conn, res, dbos, body) do
    enc = conn.char_varchar_encoding

    whole_frame(conn, "Y", fn ->
      try do
        {:row, SmartWire.Dbos.decode_tuple(dbos, body, length(res.columns), enc, conn.json_encoding)}
      rescue
        e in SmartWire.Dbos.CharsetError -> {:charset, e}
      end
    end)
  end

  # (#954) Under char_varchar_encoding utf8, CHAR or VARCHAR bytes that are
  # not UTF-8. The statement ended well on the server, so the stream is in
  # step: read the rest of the answer to 'Z' and send NO cancel (a close in
  # the middle of an answer restarts NPS 7.2, #188). The caller then gets an
  # error, so the bad value never becomes a row, nil or U+FFFD. The
  # connection stays open.
  #
  # Coordinator rule (PR #967 review): a decode error is a client read error.
  # It does not mark the transaction failed. Only when the server also sends
  # an error in the rest of the answer, the transaction is failed and the
  # error keeps the server text and its SQLSTATE.
  defp charset_failure(conn, res, e) do
    name = case Enum.at(res.columns, e.index) do {n, _} -> " (#{n})"; _ -> "" end

    # (#1003) The hint names char_varchar_encoding only where that option
    # decides the decode: NCHAR, NVARCHAR, JSON and text rows are UTF-8 always.
    hint = if e.hint, do: "set char_varchar_encoding to the encoding of the database; ", else: ""

    what =
      "column #{e.index + 1}#{name}: the bytes of #{e.what} are not valid UTF-8 " <>
        "(#{e.message}); #{hint}the server ran the whole SQL text"

    # batch_note/4 must not say "statement k failed": the server ran them all.
    Process.put({__MODULE__, :decode_err}, true)

    server =
      try do
        charset_drain(conn, nil)
      rescue
        e2 in Error ->
          raise Error, message: "#{what} (SQLSTATE 22021); then the read of the rest of the answer failed: #{e2.message}"
      end

    case server do
      nil ->
        error_struct("#{what} (SQLSTATE 22021)", nil)

      emsg ->
        se = Error.server(emsg)
        unless Process.get({__MODULE__, :sqlstate}), do: Process.put({__MODULE__, :sqlstate}, {se.sqlstate, se.rule, emsg})
        Process.put({__MODULE__, :server_err}, true)
        %Error{message: "#{emsg}; the driver also could not decode a value: #{what}",
               sqlstate: se.sqlstate, rule: se.rule}
    end
  end

  # (#954) Read the rest of the answer to 'Z'. Returns the text of the first
  # server error in it, or nil. An error inside a transaction fails it.
  defp charset_drain(conn, server) do
    r = read_byte(conn)
    read_n(conn, 4)
    unless r in [?N, ?C, ?Z], do: on_other_message()
    body = read_body(conn)

    case r do
      ?Z ->
        at_ready(conn)
        server

      ?C ->
        on_tag(conn, body |> :binary.split(<<0>>) |> hd())
        charset_drain(conn, server)

      ?N ->
        on_notice(body)
        charset_drain(conn, server)

      ?E ->
        if tx_open?(conn), do: set_tx(conn, 1, 1)
        charset_drain(conn, server || body |> :binary.split(<<0>>) |> hd() |> String.trim())

      _ ->
        charset_drain(conn, server)
    end
  end

  # (#668) The text row path (a query with no FROM) must give the value the
  # table path gives for the same type. NPS sends BOOLEAN as t/f and VARBINARY
  # (OID 2568, and 2569 for a hex literal) as the text X'00FF'. A VARBINARY
  # text in another form raises: wrong bytes must never look like data. The
  # caller runs this inside whole_frame/3, so the raise is a recovered error.
  defp text_row_value("t", 16), do: "true"
  defp text_row_value("f", 16), do: "false"

  defp text_row_value(v, oid) when oid in [2568, 2569] do
    with <<q, ?', rest::binary>> when q in [?X, ?x] <- v,
         true <- byte_size(rest) >= 1 and :binary.last(rest) == ?',
         {:ok, bytes} <- Base.decode16(binary_part(rest, 0, byte_size(rest) - 1), case: :mixed) do
      bytes
    else
      _ -> raise ArgumentError, "VARBINARY text is not X'..': #{inspect(binary_part(v, 0, min(byte_size(v), 40)))}"
    end
  end

  defp text_row_value(v, _oid), do: v

  # (#237 review, the rule of Python _recover_stream and #188) A failure at a
  # message boundary: the statement may still run on the server, and a close
  # under a running statement restarts NPS 7.2. So send the cancel request,
  # read to 'Z' within the drain deadline, keep the connection and raise the
  # failure. If the drain fails, close (the statement then had the full drain
  # deadline to end) and say so. Either way an open transaction is failed.
  # A decode failure in a frame whose body is already read whole is at a
  # message boundary (#237 review S1): recover, do not close.
  defp whole_frame(conn, type, fun) do
    fun.()
  rescue
    e -> recover_at_boundary(conn, "malformed server message: '#{type}': #{Exception.message(e)}")
  end

  defp recover_at_boundary(conn, msg) do
    if tx_open?(conn), do: set_tx(conn, 1, 1)
    if conn.backend, do: send_cancel(conn)

    unless Process.get({__MODULE__, :deadline}) do
      now = System.monotonic_time(:millisecond)
      Process.put({__MODULE__, :deadline}, now + drain_ms())
      # as #188: a first cancel can be lost, so send it once more at half time
      if conn.backend, do: Process.put({__MODULE__, :resend_at}, now + div(drain_ms(), 2))
    end

    try do
      drain_to_ready(conn)
    rescue
      e ->
        close_now(conn)
        # the close is done: query_multi/2 must not add a second note
        Process.delete({__MODULE__, :busy})

        raise Error,
          message: "#{msg}; the drain to ReadyForQuery failed (#{Exception.message(e)}); the connection is closed"
    end

    raise Error, message: msg
  end

  # After a server error: consume the stream up to ReadyForQuery so the
  # connection stays usable for the next statement.
  defp drain_to_ready(conn) do
    r = read_byte(conn)
    read_n(conn, 4)
    unless r in [?N, ?C, ?Z], do: on_other_message()
    cond do
      # 'I' (EmptyQueryResponse) has an int32 length (1) and a NUL body,
      # like every standard message (brief rule A)
      r == ?I -> read_body(conn); drain_to_ready(conn)
      # DRAIN TYPES (perl #1120 and elixir #1119 reviews): after an 'E' (or a
      # cancel) a load can still send 'e' (a log file) and 'x' (parser abort).
      # Neither is a length-framed message: read 'e' through the log-file
      # receive (the load guard keeps the .nzlog in memory and discards the
      # rest; outside a load the #523 rules apply) and 'x' with its 4 bytes.
      # Read as a length, they block or desync the stream, and the #188 path
      # then cancels and closes the socket mid-answer.
      r == ?e -> ext_receive_log_file(conn); drain_to_ready(conn)
      r == ?x -> read_n(conn, 4); drain_to_ready(conn)
      true ->
        body = read_body(conn)
        if r == ?C, do: on_tag(conn, body |> :binary.split(<<0>>) |> hd())
        if r == ?N, do: on_notice(body)
        if r == ?Z, do: at_ready(conn)
        if r == ?Z, do: :ok, else: drain_to_ready(conn)
    end
  end

  # (#237) Keep the finished statement as one result. After a statement error
  # the server runs nothing more, but no later result may pass as part of a
  # failed call.
  defp push_result(res, count, tag \\ nil) do
    unless Process.get({__MODULE__, :stmt_err}) do
      r =
        case res do
          nil -> %Result{update_count: count, notices: take_notices(), command_tag: tag}
          r -> %Result{columns: r.columns, rows: Enum.reverse(r.rows), update_count: count, notices: take_notices(), command_tag: tag}
        end

      Process.put({__MODULE__, :results}, [r | Process.get({__MODULE__, :results}, [])])
    end
  end

  defp parse_tag(tag, prev) do
    case String.split(tag) do
      ["INSERT", _oid, n | _] -> String.to_integer(n)
      [op, n | _] when op in ["UPDATE", "DELETE"] -> String.to_integer(n)
      _ -> prev
    end
  rescue
    ArgumentError -> prev
  end

  # ---- parameter interpolation (the security boundary) -----------------------

  # The scanner (#80) skips -- comments, /* */ comments, "..." identifiers
  # and '...' literals (both with doubled-quote escapes), the same lexical
  # states as the server. A '?' or an apostrophe inside any of them cannot
  # move a bound value out of its literal. An unterminated literal,
  # identifier or block comment raises: never a guess. A block comment nests
  # and a -- comment ends at "\r" or "\n", as on the server.
  @doc false
  def interpolate(sql, params) do
    {out, left} = scan(sql, [], params)
    if left != [], do: raise(Error, message: "#{length(left)} parameters left unbound")
    out |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp scan(<<>>, acc, ps), do: {acc, ps}

  defp scan(<<q, rest::binary>>, acc, ps) when q in [?', ?"] do
    {body, rest} = quoted(rest, q)
    scan(rest, [body, <<q>> | acc], ps)
  end

  defp scan(<<"--", rest::binary>>, acc, ps) do
    # NPS ends the comment at the first "\r" or "\n": a "?" after "--c\r" is code.
    case split_line_end(rest) do
      {c, eol, r} -> scan(r, ["--" <> c <> eol | acc], ps)
      {c} -> {["--" <> c | acc], ps}
    end
  end

  # NPS nests block comments, so the comment ends at the "*/" that closes the
  # outermost "/*". A comment that never closes raises: never a guess.
  defp scan(<<"/*", rest::binary>>, acc, ps) do
    case skip_block_soft(rest, 1) do
      nil ->
        raise Error, message: "unterminated /* comment in statement"

      r ->
        len = byte_size(rest) - byte_size(r)
        scan(r, ["/*" <> binary_part(rest, 0, len) | acc], ps)
    end
  end

  defp scan(<<"?", rest::binary>>, acc, [p | ps]), do: scan(rest, [literal(p) | acc], ps)

  defp scan(<<"?", _::binary>>, _acc, []),
    do: raise(Error, message: "more placeholders than parameters")

  defp scan(<<c, rest::binary>>, acc, ps), do: scan(rest, [<<c>> | acc], ps)

  # The text after an opening quote, up to and including the closing quote
  # (a doubled quote is an escape), and the rest of the statement.
  defp quoted(bin, q) do
    case :binary.match(bin, <<q>>) do
      :nomatch ->
        kind = if q == ?', do: "string literal", else: "quoted identifier"
        raise Error, message: "unterminated #{kind} in statement"

      {i, 1} ->
        case bin do
          <<head::binary-size(i), ^q, ^q, rest::binary>> ->
            {more, rest} = quoted(rest, q)
            {[head, <<q, q>> | more], rest}

          <<head::binary-size(i), ^q, rest::binary>> ->
            {[head, <<q>>], rest}
        end
    end
  end

  @doc false
  def literal(nil), do: "NULL"
  def literal(true), do: "true"
  def literal(false), do: "false"
  def literal(v) when is_integer(v), do: " " <> Integer.to_string(v)

  # #677: NPS reads a bare number as NUMERIC first. A float with 17 digits and
  # a large or small exponent (1.2345678901234567e38, 1.7976931348623157e308)
  # then fails with "make_const: numeric value out of range". The cast sends
  # the shortest round-trip text to the float8 input, which reads it back bit
  # for bit. JDBC does the same (#268/#358). Elixir has no NaN or infinity
  # float, so every float here is finite.
  def literal(v) when is_float(v),
    do: " CAST('" <> :erlang.float_to_binary(v, [:short]) <> "' AS DOUBLE PRECISION)"

  # The simple-query wire message is the SQL text followed by a single
  # trailing NUL, so the appliance reads the query as a NUL-terminated
  # string. A parameter value containing "\0" would truncate the rendered
  # SQL at that byte -- silently dropping everything after it, including
  # the closing quote and any trailing predicate an application relies on
  # for authorization. That's a NUL-truncation injection vector, so it is
  # refused rather than passed through.
  # (#457) Bytes that are not UTF-8 go as a hex literal. A value of a type that
  # has no SQL form (a tuple, a map, a list, an atom, a pid) is an error: it
  # raised Protocol.UndefinedError, which query_params did not catch, and an
  # atom was sent as its name. A struct with String.Chars (Date, Decimal) is
  # sent as text.
  def literal(v) when is_binary(v) and not is_nil(v) do
    if String.valid?(v), do: text_literal(v), else: "x'" <> Base.encode16(v, case: :lower) <> "'"
  end

  def literal(v) do
    if is_atom(v) or is_list(v) or is_tuple(v) or is_bitstring(v) or is_pid(v) or
         is_reference(v) or is_function(v) or is_port(v) or String.Chars.impl_for(v) == nil or
         (is_map(v) and not is_struct(v)) do
      raise(Error, message: "a parameter of type #{param_type(v)} has no SQL literal; send a number, a string, a boolean, nil or a struct with String.Chars")
    end

    text_literal(to_string(v))
  end

  defp param_type(v) do
    cond do
      is_struct(v) -> inspect(v.__struct__)
      is_atom(v) -> "atom"
      is_list(v) -> "list"
      is_tuple(v) -> "tuple"
      is_map(v) -> "map"
      is_bitstring(v) -> "bitstring"
      true -> "other"
    end
  end

  defp text_literal(s) do

    if String.contains?(s, "\0") do
      raise(Error, message: "parameter value contains a NUL byte, which would truncate the query on the wire")
    end

    "'" <> String.replace(s, "'", "''") <> "'"
  end

  # ---- external tables ---------------------------------------------------------
  # The appliance streams table data over THIS socket; the client
  # reads/writes the local file named in the SQL's DATAOBJECT clause.

  defp ext_unload_init(conn) do
    read_n(conn, 10)
    read_n(conn, 16)
    <<fn_len::signed-32>> = read_n(conn, 4)
    # path may arrive NUL-terminated with the NUL counted — strip it
    path = read_n(conn, fn_len) |> :binary.split(<<0>>) |> hd() |> String.trim()
    # Refused: keep speaking the protocol (ack and stream as usual) but send the
    # bytes to the null device, so nothing lands outside local_data_dir. The
    # statement fails at 'Z'.
    # (#656, owner decision) The server names the file, so an unload creates a
    # NEW file and refuses an existing one, unless the caller set
    # unload_overwrite. A refusal writes nothing and fails the statement at 'Z'.
    # (CATALOG-AND-LOAD.md section 7, review of PR #1110 N1) A load from the
    # driver's own file writes no client file: an unload request in that
    # statement is refused, its data goes to the null sink, and the load
    # fails at 'Z'.
    target =
      if Process.get({__MODULE__, :load_guard}) do
        ext_refuse("unload refused: the server asked to write #{inspect(path)} during a load from the " <>
                     "driver's own temporary file; that statement writes no client file")
      else
        checked_ext_path(conn, path)
      end

    Process.delete({__MODULE__, :unload_used})

    f =
      if conn.unload_overwrite != true and conn.unload_timestamp == true,
        do: open_unload_stamped(conn, target),
        else: open_ext_write(conn, target, conn.unload_overwrite != true)

    used = Process.delete({__MODULE__, :unload_used}) || target

    # (#862) Without unload_overwrite, a regular file here is one that this
    # statement created by an exclusive create (a FIFO and the null device
    # are not regular). Remember its identity, so that a failure removes it.
    if conn.unload_overwrite != true and used != nil do
      case handle_info(f) do
        {:ok, %{type: :regular} = st} ->
          list = Process.get({__MODULE__, :unload_created}, [])
          Process.put({__MODULE__, :unload_created}, [{used, f, st} | list])

        _ ->
          :ok
      end
    end

    transport_send(conn, <<0, 0, 0, 0>>)
    f
  end

  # (#862) A failed statement removes each unload file that it created.
  # Before, a failed unload left a 0-byte or partial file, and the #656
  # no-overwrite rule then refused every retry. The driver removes a file
  # only when the name still points at that file (lstat: same type, inode and
  # device, no symlink follow); a swapped name stays. The original error
  # stays the error; a failed removal is logged as a warning and added to the
  # error text, never hidden. Returns the error text.
  #
  # (#862 review) Limit: Erlang has no openat, fstatat or unlinkat, so the
  # check and the removal use the name. A directory component swapped between
  # the check and the removal is not detected. The Python and Go (Linux)
  # drivers use the parent directory fd.
  defp remove_failed_unloads(message) do
    created = Process.delete({__MODULE__, :unload_created}) || []
    # (#862 review) On Windows Erlang reports inode 0, so same_file? cannot
    # tell the created file from another file put at the same name. The
    # driver does not remove the file there; a warning and the error text
    # name it (a stated limit). A test sets the OS type.
    windows = match?({:win32, _}, Process.get({__MODULE__, :ext_test_os}, :os.type()))

    problems =
      for {name, f, st} <- Enum.reverse(created), reduce: [] do
        acc ->
          File.close(f) # a second close is harmless
          ext_test_hook(:before_cleanup, name)

          case if(windows, do: :windows, else: File.lstat(name)) do
            :windows ->
              note = "the driver did not remove the incomplete unload file #{inspect(name)}: on Windows " <>
                       "it cannot prove that the name still points at the file it created (#862)"
              Logger.warning("smartwire: " <> note)
              [note | acc]

            {:ok, %{type: :regular} = now} ->
              if same_file?(st, now) do
                rm = Process.get({__MODULE__, :ext_test_rm}, &File.rm/1)

                case rm.(name) do
                  :ok ->
                    Logger.warning("smartwire: unload failed: the driver removed the incomplete file #{inspect(name)} (#862)")
                    acc

                  {:error, :enoent} ->
                    acc

                  {:error, why} ->
                    note = "the driver could not remove the incomplete unload file #{inspect(name)}: " <>
                             "#{:file.format_error(why)} (#862)"
                    Logger.warning("smartwire: " <> note)
                    [note | acc]
                end
              else
                swapped_warning(name)
                acc
              end

            {:ok, _} ->
              swapped_warning(name)
              acc

            _ ->
              acc
          end
      end

    case problems do
      [] -> message
      _ -> message <> "; " <> Enum.join(Enum.reverse(problems), "; ")
    end
  end

  defp swapped_warning(name),
    do: Logger.warning("smartwire: unload failed: the name #{inspect(name)} now points at another file; " <>
                         "the driver does not remove it (#862)")

  defp ext_unload_data(conn, f) do
    read_n(conn, 4) # leading pad, per reference implementation
    ext_unload_blocks(conn, f)
  end

  defp ext_unload_blocks(conn, f) do
    <<status::signed-32>> = read_n(conn, 4)
    cond do
      status == @extab_data ->
        <<n::signed-32>> = read_n(conn, 4)
        IO.binwrite(f, read_n(conn, n))
        ext_unload_blocks(conn, f)
      status == @extab_done ->
        File.close(f)
      status == @extab_error ->
        <<l1::16>> = read_n(conn, 2)
        emsg = read_n(conn, l1)
        <<l2::16>> = read_n(conn, 2)
        eobj = read_n(conn, l2)
        File.close(f)
        # (#237 review S1) the error block is read whole: a message boundary
        recover_at_boundary(conn, "external table unload failed: #{emsg} (#{eobj})")
      true ->
        File.close(f) # unknown status ends the stream (reference behaviour)
    end
  end

  defp ext_load_file(conn) do
    read_n(conn, 4) # fixed pad
    path = read_cstr(conn)
    read_n(conn, 4) # host version
    transport_send(conn, <<1::signed-32>>) # client version = 1
    read_n(conn, 4) # format (unused)
    <<block_size::signed-32>> = read_n(conn, 4)

    # (#44) The server picks the block size. 0 or a negative value never
    # reaches EOF (stream_file never sees a short block), and a huge one drives
    # a huge read. Same range as the C driver: 1..16 MiB. The version exchange
    # is done, so answer with EXTAB_ERROR.
    guard = Process.get({__MODULE__, :load_guard})

    cond do
      block_size < 1 or block_size > @ext_max_block_size ->
        ext_load_fail(
          conn,
          {:message, "invalid block size #{block_size} from the server (must be 1..#{@ext_max_block_size})"},
          path
        )

      # (CATALOG-AND-LOAD.md section 7) During a load of the driver's own
      # temporary file the server may read only that file, also when
      # local_data_dir is not set: a server must not read other client files
      # through the load. The path is compared in its normal form only.
      guard != nil and normal_path(path) != guard.file ->
        ext_refuse("external-table path refused: the load sent the file #{inspect(guard.file)}, " <>
                     "and the server asked for #{inspect(path)}")

        ext_load_fail(conn, {:policy, Process.delete({__MODULE__, :ext_refused})}, path)

      true ->
      case checked_ext_path(conn, path) do
        nil ->
          # A refusal is answered with EXTAB_ERROR and a fixed frame, never DONE
          # (DONE reads as an empty file) and never the detail (the resolved path,
          # the root or errno text would let a server probe the client's file
          # system). The detail stays in the local error.
          detail = Process.delete({__MODULE__, :ext_refused}) || "refused"
          ext_load_fail(conn, {:policy, detail}, path)

        load_from ->
          ext_load_open(conn, load_from, block_size, path)
      end
    end
  end

  # The normal form of a path for a compare: no Windows verbatim prefix,
  # absolute, with "." and ".." applied (no file system access).
  defp normal_path(path), do: path |> strip_verbatim() |> Path.expand() |> strip_verbatim()

  @doc false
  # WINDOWS PATHS (review of rust #1118 and #1126): a \\?\ (or //?/) verbatim
  # prefix is not a path that the server can read in SQL text, and a ".."
  # inside it is not normalised. Strip it on Windows (a test sets the OS).
  # \\?\UNC\server\share is \\server\share.
  def strip_verbatim(path) when is_binary(path) do
    if windows_os?() do
      case path do
        <<p1, p2, ??, p3, "UNC", s, rest::binary>> when p1 in [?\\, ?/] and p2 == p1 and p3 == p1 and s in [?\\, ?/] ->
          <<p1, p1>> <> rest

        <<p1, p2, ??, p3, rest::binary>> when p1 in [?\\, ?/] and p2 == p1 and p3 == p1 ->
          rest

        _ ->
          path
      end
    else
      path
    end
  end

  defp windows_os?, do: match?({:win32, _}, Process.get({__MODULE__, :ext_test_os}, :os.type()))

  defp ext_load_open(conn, path, block_size, sent_name) do
    ext_test_hook(:load_open, path)
    # WINDOWS INODE 0 (review of #1119): Erlang gives inode 0 for every file
    # on Windows, so the same-file checks of open_ext_file prove nothing
    # there. For the load's own file the driver has a proof that does not
    # need an inode: it sends the file and checks that the bytes it sent have
    # the size and the SHA-256 of the bytes that the load wrote. On a
    # mismatch it sends EXTAB_ERROR, not DONE, so the server fails the
    # statement and nothing is loaded. This proves what the server got; it
    # does not prove which file name the bytes came from (in the 0700 work
    # directory that only the driver's user can write).
    expect = with %{expect: {_, _} = e} <- Process.get({__MODULE__, :load_guard}), do: e

    # (#29) A file that cannot be opened or read must be answered with
    # EXTAB_ERROR, or the server waits for ever. See ext_load_fail.
    case open_ext_file(conn, path, [:read, :binary], true) do
      {:ok, f} ->
        # (#1068, 9.10.1) The reader does not read while it sends the file,
        # so a cancel must go out at once and not wait for the reader.
        st = conn.state
        if st, do: :atomics.put(st, 12, :atomics.get(st, 1))

        result =
          try do
            stream_file(conn, f, block_size, if(expect, do: {0, :crypto.hash_init(:sha256)}))
          after
            if st, do: :atomics.put(st, 12, 0)
          end

        File.close(f)

        result =
          case {result, expect} do
            {{:ok, {n, ctx}}, {size, sha}} ->
              if n == size and :crypto.hash_final(ctx) == sha,
                do: :ok,
                else: {:error, {:policy, "the file that the server read is not the file that the load wrote (size or SHA-256 differ)"}}

            {{:ok, _}, _} -> :ok
            {other, _} -> other
          end

        case result do
          :ok ->
            transport_send(conn, <<@extab_done::signed-32>>)
            # The load guard: the server read the helper's file to its end.
            if g = Process.get({__MODULE__, :load_guard}), do: Process.put({__MODULE__, :load_guard}, %{g | served: true})

          {:error, {:policy, _} = reason} ->
            ext_load_fail(conn, reason, sent_name)

          {:error, reason} ->
            ext_load_fail(conn, reason, path)
        end

      {:refused, reason} ->
        ext_load_fail(conn, {:policy, reason}, sent_name)

      {:error, reason} ->
        ext_load_fail(conn, reason, path)
    end
  end

  # {:ok, acc} at the end of the file; acc is nil, or {bytes, sha256 state}
  # of what was sent.
  defp stream_file(conn, f, block_size, acc) do
    case IO.binread(f, block_size) do
      :eof -> {:ok, acc}
      {:error, reason} -> {:error, reason}
      data ->
        transport_send(conn, <<@extab_data::signed-32, byte_size(data)::signed-32>> <> data)
        acc = with {n, ctx} <- acc, do: {n + byte_size(data), :crypto.hash_update(ctx, data)}
        if byte_size(data) == block_size, do: stream_file(conn, f, block_size, acc), else: {:ok, acc}
    end
  end

  # (#29, #292) Answer the server's load request with the fixed EXTAB_ERROR
  # frame. The server then sends 'x', 'e', 'E' and 'Z' and KEEPS the session
  # (live, NPS 11.2 and 7.2). This function only sends the frame and records
  # the local reason; recv_loop reads the rest and raises the error at 'E' (or
  # at 'Z'), with the local reason and the server text. Never sends DONE: that
  # reads as an empty file.
  #
  # Guard: if the server sends no 'Z' (a wrong frame makes it wait for ever,
  # live probes E and I), the drain deadline and resend time set here make the
  # read loop send a cancel at half time and at full time, then close (the
  # #188 order, via on_timeout/2).
  defp ext_load_fail(conn, reason, path) do
    msg =
      case reason do
        {:policy, m} -> m
        {:message, m} -> m
        _ -> reason |> :file.format_error() |> to_string()
      end

    Process.put({__MODULE__, :ext_load_err}, "#{msg} (#{path})")
    transport_send(conn, @extab_error_frame)

    unless Process.get({__MODULE__, :deadline}) do
      now = System.monotonic_time(:millisecond)
      Process.put({__MODULE__, :deadline}, now + drain_ms())
      if conn.backend, do: Process.put({__MODULE__, :resend_at}, now + div(drain_ms(), 2))
    end

    :ok
  end

  # (#336) The guard error. After a failed load the local reason must stay in
  # the text (#292), so the guard text goes through load_failure_message/2 too.
  defp guard_error_text do
    server =
      "the statement did not end within #{div(drain_ms(), 1000)} s after the cancel " <>
        "request; the connection is closed"

    case Process.get({__MODULE__, :ext_load_err}) do
      nil ->
        if Process.get({__MODULE__, :ext_abort}),
          do: "external table: the server stopped the load (parser abort); " <> server,
          else: server

      local ->
        load_failure_message(local, server)
    end
  end

  # (#292) The text of a failed load: the local reason, then the server text.
  defp load_failure_message(local, server) do
    "external table load failed: #{local}" <> if(server in [nil, ""], do: "", else: "; #{server}")
  end

  # (#95) cap for the NUL-terminated load and log names and the log dir length
  @max_ext_name 65_536

  defp ext_receive_log_file(conn) do
    <<dir_len::signed-32>> = read_n(conn, 4)
    # (#95) a server-chosen length: 0..65536 before any read
    if dir_len < 0 or dir_len > @max_ext_name,
      do: raise(Error,
            message: "malformed server message: log directory length #{dir_len} out of range 0..#{@max_ext_name}")
    dir = read_n(conn, dir_len) |> :binary.split(<<0>>) |> hd() |> String.trim()
    name = read_cstr(conn)
    <<log_type::signed-32>> = read_n(conn, 4)
    suffix = %{1 => ".nzlog", 2 => ".nzbad", 3 => ".nzstats"} |> Map.get(log_type, ".log")
    # A refusal must NOT return early: the log stream is already in flight.
    # Drain to the terminator and write nothing.
    log_path = Path.join(dir, name <> suffix)

    case Process.get({__MODULE__, :load_guard}) do
      nil -> ext_receive_log_to_file(conn, log_path)
      guard -> ext_receive_load_log(conn, guard, log_path, log_type)
    end
  end

  # (CATALOG-AND-LOAD.md section 7; review of PR #1110 N1; LOCAL_DATA_DIR
  # LOGS OFF LINUX and CANCEL CLEANUP of the jdbc #1117 and python-async
  # #1112 reviews) During a load of the driver's own file the server may
  # write its log files only into the private work directory of the load
  # (the LOGDIR of the statement). The driver writes no file there: it keeps
  # the .nzlog text in memory (the load reads the bad rows from it) and reads
  # the other logs (.nzbad holds row data) into nothing. So there is no file
  # to open on any platform, a log can never fail the read before 'Z', and
  # the work directory may go as soon as the statement ends. A log outside
  # the work directory is refused: its data goes nowhere and the load fails
  # at 'Z'. The memory is capped; above the cap a WARNING says that the
  # rest of the log is not kept.
  @load_log_cap 16 * 1024 * 1024
  defp ext_receive_load_log(conn, guard, log_path, log_type) do
    parent = log_path |> normal_path() |> Path.dirname()
    base = Path.basename(log_path)

    ok? = parent == guard.dir and base not in ["", ".", ".."]

    unless ok?,
      do: ext_refuse("external table: the server asked to write the log file #{inspect(log_path)} outside " <>
                       "the work directory #{inspect(guard.dir)} of the load; the driver refuses it")

    keep = ok? and log_type == 1
    receive_log_mem(conn, keep)
  end

  defp receive_log_mem(conn, keep) do
    <<n::signed-32>> = read_n(conn, 4)

    if n > 0 do
      data = read_n(conn, n)

      if keep do
        g = Process.get({__MODULE__, :load_guard})

        if g.log_bytes + n <= @load_log_cap do
          Process.put({__MODULE__, :load_guard}, %{g | log: [g.log, data], log_bytes: g.log_bytes + n})
        else
          unless g.log_over,
            do: Logger.warning("smartwire: the server log of the load is larger than #{@load_log_cap} bytes; " <>
                                 "the driver keeps only the first part, so a bad row after it is not named")

          Process.put({__MODULE__, :load_guard}, %{g | log_over: true})
        end
      end

      receive_log_mem(conn, keep)
    end
  end

  defp ext_receive_log_to_file(conn, log_path) do
    # (#523) With local_data_dir set, the server's log directory (/tmp by
    # default) lies outside it. Containment would refuse it and fail a load
    # that the server had already committed, so a retry would load the rows
    # twice. Write the same base name INSIDE local_data_dir instead. A log file
    # is a courtesy: when it cannot be written, skip it with a warning and never
    # fail the load (the Go #333 rule).
    log_path =
      if conn.local_data_dir in [nil, ""],
        do: log_path,
        else: Path.join(conn.local_data_dir, Path.basename(log_path))

    key = {__MODULE__, :ext_refused}
    prev = Process.get(key)
    # (#656, owner decision) The server names the log file too: it opens
    # exclusive, so it never replaces a file, never appends and never follows
    # a symlink. When the name exists, the log goes to a fresh name, and the
    # warning names it. The load still succeeds.
    target = checked_ext_path(conn, log_path)
    {f, used} = open_ext_log(conn, target, 1)

    if used != nil and used != target,
      do: Logger.warning("smartwire: the server's log file #{inspect(target)} exists; " <>
                           "the log was written to #{inspect(used)}")

    if Process.get(key) != prev do
      why = Process.get(key)
      if prev == nil, do: Process.delete(key), else: Process.put(key, prev)
      Logger.warning("smartwire: the server's log file #{inspect(log_path)} was not written: #{why}")
    end

    receive_log_blocks(conn, f)
    File.close(f)
  end

  # (#656, owner decision) unload_timestamp: when the unload name is taken,
  # write to NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ... Each name
  # opens exclusive with no symlink follow, and a warning names the file. An
  # existing FIFO at NAME is still written as is.
  defp open_unload_stamped(conn, nil), do: open_ext_write(conn, nil, true)

  defp open_unload_stamped(conn, target) do
    first =
      if below_subdir?(conn, target),
        do: {:refused, "external-table path refused: #{inspect(target)} is below a subdirectory of local_data_dir (#122)"},
        else: open_ext_new(conn, target)

    case first do
      {:ok, f} ->
        f

      {:exists, _} ->
        {{y, mo, d}, {h, mi, sec}} = :calendar.local_time()
        ts = :io_lib.format("~4..0B~2..0B~2..0B-~2..0B~2..0B~2..0B", [y, mo, d, h, mi, sec])
        stamped = "#{target}.#{ts}"
        {f, used} = open_ext_log(conn, stamped, 1)
        # (#862) the name that this statement created
        if used != nil, do: Process.put({__MODULE__, :unload_used}, used)

        if used != nil,
          do: Logger.warning("smartwire: the unload file #{inspect(target)} exists; " <>
                               "the data was written to #{inspect(used)}")

        f

      {:refused, reason} ->
        ext_refuse(reason)
        elem(File.open(null_device(), [:append, :binary]), 1)

      {:error, reason} ->
        ext_refuse("cannot open #{target}: #{:file.format_error(reason)}")
        elem(File.open(null_device(), [:append, :binary]), 1)
    end
  end

  # (#656) The first free name of NAME, NAME.2, NAME.3, ... Returns {io, name}.
  @ext_log_max_tries 1000
  defp open_ext_log(_conn, nil, _k), do: {elem(File.open(null_device(), [:append, :binary]), 1), nil}

  defp open_ext_log(_conn, target, k) when k > @ext_log_max_tries do
    ext_refuse("no free name for #{inspect(target)} after #{@ext_log_max_tries} tries")
    {elem(File.open(null_device(), [:append, :binary]), 1), nil}
  end

  defp open_ext_log(conn, target, k) do
    cand = if k == 1, do: target, else: "#{target}.#{k}"
    # A name that exists (a symlink too) moves on to the next name before the
    # open, so the local_data_dir symlink refusal never drops the log. The
    # exclusive open below still guards a name that appears after this check.
    # A FIFO with the log's name counts as taken too.
    taken = match?({:ok, _}, File.lstat(cand))

    case if(taken, do: {:exists, nil}, else: open_ext_new(conn, cand)) do
      {:ok, f} ->
        {f, cand}

      {:exists, _} ->
        open_ext_log(conn, target, k + 1)

      {:refused, reason} ->
        ext_refuse(reason)
        {elem(File.open(null_device(), [:append, :binary]), 1), nil}

      {:error, reason} ->
        ext_refuse("cannot open #{cand}: #{:file.format_error(reason)}")
        {elem(File.open(null_device(), [:append, :binary]), 1), nil}
    end
  end

  defp receive_log_blocks(conn, f) do
    <<n::signed-32>> = read_n(conn, 4)
    if n > 0 do
      IO.binwrite(f, read_n(conn, n))
      receive_log_blocks(conn, f)
    end
  end

  # (#51) Open a path that checked_ext_path approved. Returns {:ok, io},
  # {:refused, reason} or {:error, posix}. With no local_data_dir this is the
  # plain File.open the driver always did.
  #
  # Erlang has no O_NOFOLLOW and cannot fstat an opened file, so the check is
  # best effort and NOT race free: read_link_info on the final component before
  # and after the open must show the same file (type, inode, device), never a
  # symlink or a directory, and a regular file must have link count 1. A swap
  # between the second read_link_info and the use of the handle is not
  # detected. A FIFO and a device both report type `other` and are both
  # allowed. For a load, the real path must still be inside the root.
  defp open_ext_file(%{local_data_dir: dir}, path, modes, _check_root) when dir in [nil, ""],
    do: File.open(path, modes)

  defp open_ext_file(%{local_data_dir: dir}, path, modes, check_root) do
    pre = File.lstat(path)
    refuse = fn why -> {:refused, "external-table path refused: #{inspect(path)} #{why}"} end

    case pre do
      {:ok, %{type: :symlink}} ->
        refuse.("is a symbolic link; local_data_dir forbids following links")

      _ ->
        case File.open(path, modes) do
          {:ok, f} ->
            case verify_opened(pre, dir, check_root, path) do
              :ok ->
                {:ok, f}

              {:refused, why} ->
                File.close(f)
                refuse.(why)
            end

          other ->
            other
        end
    end
  end

  defp verify_opened(pre, dir, check_root, path) do
    post = File.lstat(path)

    cond do
      match?({:ok, %{type: :symlink}}, post) ->
        {:refused, "became a symbolic link during the open"}

      not match?({:ok, _}, post) ->
        {:refused, "vanished during the open"}

      match?({:ok, _}, pre) and not same_file?(elem(pre, 1), elem(post, 1)) ->
        {:refused, "changed between the check and the open"}

      elem(post, 1).type == :directory ->
        {:refused, "is a directory"}

      elem(post, 1).type == :regular and elem(post, 1).links != 1 ->
        {:refused,
         "is a regular file with link count #{elem(post, 1).links}, not 1 (hard link); " <>
           "local_data_dir forbids it"}

      check_root ->
        prefix = String.trim_trailing(elem(realpath_or(dir), 1), "/") <> "/"

        case realpath(path) do
          {:ok, real} ->
            if String.starts_with?(real, prefix),
              do: :ok,
              else: {:refused, "resolves to #{inspect(real)}, outside the configured local_data_dir"}

          {:error, _} ->
            {:refused, "cannot be resolved"}
        end

      true ->
        :ok
    end
  end

  defp realpath_or(dir) do
    case realpath(dir) do
      {:ok, r} -> {:ok, r}
      _ -> {:ok, dir}
    end
  end

  # A test can set inode 0 on both sides, as Erlang gives on Windows.
  defp same_file?(a, b) do
    {ia, ib} = if Process.get({__MODULE__, :ext_test_inode0}), do: {0, 0}, else: {a.inode, b.inode}
    a.type == b.type and ia == ib and a.major_device == b.major_device
  end

  # Unload and log open: a refusal goes to the null device, as a containment
  # refusal does; the statement fails at ReadyForQuery.
  defp open_ext_write(_conn, nil, _excl), do: elem(File.open(null_device(), [:append, :binary]), 1)

  defp open_ext_write(conn, target, excl) do
    result =
      if below_subdir?(conn, target) do
        # (#122) Erlang has no openat or O_NOFOLLOW, so there is no safe
        # descriptor walk: a write below a subdirectory would follow a
        # directory swapped for a symlink and create the file outside the
        # root. Refuse it; a file directly in the root stays allowed.
        {:refused,
         "external-table path refused: #{inspect(target)} is below a subdirectory of " <>
           "local_data_dir, and this platform has no safe descriptor walk for a write there; " <>
           "write the file directly in local_data_dir (#122)"}
      else
        # (#122) The containment check of the opened file also runs for a write.
        if excl,
          do: open_ext_new(conn, target),
          else: open_ext_replace(conn, target)
      end

    case result do
      {:ok, f} ->
        # (#466, owner decision) An unload replaces the file: append made a
        # repeated export duplicate the rows. The truncate comes after the
        # checks, so a refused file keeps its content. A FIFO is left as is.
        # (#656) In exclusive mode the file is new or a FIFO: never truncate.
        # (#656 review) lstat, never stat: open_ext_replace verified that the
        # name is no link; truncate only a regular file.
        # (#656 re-review) the type of the OPENED handle decides, not the name.
        if not excl and match?({:ok, %{type: :regular}}, handle_info(f)) do
          {:ok, 0} = :file.position(f, 0)
          :ok = :file.truncate(f)
        end

        f

      {tag, reason} when tag in [:refused, :exists] ->
        ext_refuse(reason)
        {:ok, f} = File.open(null_device(), [:append, :binary])
        f

      {:error, reason} ->
        # (#237 review F1) The server streams the data or the log next. A
        # raise here would end the call inside the exchange, and the close
        # after it restarts NPS 7.2. Keep the protocol as for a refusal:
        # write to the null device and fail the statement at 'Z'.
        ext_refuse("cannot open #{target}: #{:file.format_error(reason)}")
        {:ok, f} = File.open(null_device(), [:append, :binary])
        f
    end
  end

  # (#656) Open a NEW file: :exclusive is O_CREAT|O_EXCL, so the open itself
  # fails when the name exists (a file or a symlink, which it never follows),
  # and no check-then-open race can replace a file. An existing FIFO stays
  # allowed: a write to a FIFO destroys no stored data. Its open uses append
  # mode, so a FIFO swapped for a file after the lstat is never emptied.
  defp open_ext_new(conn, target) do
    case open_ext_file(conn, target, [:write, :exclusive, :binary], true) do
      {:error, :eexist} ->
        case File.lstat(target) do
          {:ok, %{type: :other}} ->
            if real_fifo?(target),
              do: open_fifo_bounded(conn, target),
              else: {:exists, exists_refusal(target)}
          _ -> {:exists, exists_refusal(target)}
        end

      other ->
        other
    end
  end

  # (#656 review) lstat type :other is a FIFO, a socket or a device. Accept
  # only a real FIFO: test(1) -p does not follow a link once lstat showed none.
  # (#656 re-review) The handle's fstat and the name's lstat show the same
  # inode, device and type, and the name is no link.
  # A test sets {SmartWire, :ext_test_hook} in the process dictionary to swap
  # a file around the open (#656 re-review: swap-and-restore race). Unset in
  # normal use, so this is a no-op.
  defp ext_test_hook(stage, path) do
    case Process.get({__MODULE__, :ext_test_hook}) do
      nil -> :ok
      f -> f.(stage, path)
    end
  end

  # fstat of an open handle, as a File.Stat (Erlang returns a record).
  defp handle_info(f) do
    case :file.read_file_info(f) do
      {:ok, r} -> {:ok, File.Stat.from_record(r)}
      other -> other
    end
  end

  defp handle_matches?({:ok, h}, {:ok, n}),
    do: n.type != :symlink and same_file?(h, n)

  defp handle_matches?(_, _), do: false

  defp real_fifo?(path) do
    match?({:unix, _}, :os.type()) and
      match?({_, 0}, System.cmd("test", ["-p", path], stderr_to_stdout: true))
  end

  # (#656, coordinator rule) unload_overwrite replaces only a regular file and
  # never follows a symlink. Erlang has no O_NOFOLLOW, so lstat before the
  # open refuses a link, and lstat after the open must show the same file and
  # no link. The truncate in open_ext_write runs only after these checks. A
  # link that appears between the two lstat calls is refused before any byte
  # is written; at most O_CREAT made an empty file at a dangling link target.
  defp open_ext_replace(conn, target) do
    refuse = fn why -> {:refused, "external-table path refused: #{inspect(target)} #{why}"} end
    pre = File.lstat(target)

    cond do
      match?({:ok, %{type: :symlink}}, pre) ->
        refuse.("is a symbolic link, and the driver never follows a link for a write")

      match?({:ok, %{type: :other}}, pre) and not real_fifo?(target) ->
        refuse.("is not a regular file or a FIFO; the driver replaces only a regular file")

      match?({:ok, %{type: t}} when t not in [:regular, :other], pre) ->
        refuse.("is not a regular file or a FIFO; the driver replaces only a regular file")

      true ->
        ext_test_hook(:before_open, target)

        opened =
          if match?({:ok, %{type: :other}}, pre),
            do: open_fifo_bounded(conn, target),
            else: open_ext_file(conn, target, [:append, :binary], true)

        ext_test_hook(:after_open, target)

        case opened do
          {:ok, f} ->
            post = File.lstat(target)
            # (#656 re-review) Check the OPENED handle, not only the name: a
            # link swapped in and out around the open would make the open
            # follow it. The handle must be the file that lstat showed.
            handle = handle_info(f)

            same =
              handle_matches?(handle, post) and
              case {pre, post} do
                {_, {:ok, %{type: :symlink}}} -> false
                {{:ok, a}, {:ok, b}} -> same_file?(a, b)
                {{:error, _}, {:ok, %{type: :regular}}} -> true
                _ -> false
              end

            if same do
              {:ok, f}
            else
              File.close(f)
              refuse.("changed between the check and the open (symbolic link or swapped file)")
            end

          other ->
            other
        end
    end
  end

  # (#656 review) A write open of a FIFO blocks until a reader opens the other
  # end. Erlang has no O_NONBLOCK open, so a watchdog bounds the wait: after
  # @fifo_open_ms it opens the read end itself (raw), which releases the
  # blocked open, and the driver then refuses the FIFO with a clear reason.
  # The statement fails at 'Z' and the session stays usable. After the open,
  # lstat must still show a FIFO: no symlink is followed.
  @fifo_open_ms 5_000
  defp open_fifo_bounded(conn, target) do
    me = self()
    ref = make_ref()

    wd =
      spawn(fn ->
        receive do
          {^ref, :done} -> :ok
        after
          @fifo_open_ms ->
            case :file.open(target, [:read, :binary, :raw]) do
              {:ok, r} -> :file.close(r)
              _ -> :ok
            end

            send(me, {ref, :fired})
        end
      end)

    mon = Process.monitor(wd)
    result = open_ext_file(conn, target, [:append, :binary], true)
    send(wd, {ref, :done})
    receive do: ({:DOWN, ^mon, _, _, _} -> :ok)
    fired = receive do: ({^ref, :fired} -> true), after: (0 -> false)
    # (#656 re-review) the OPENED handle must be the FIFO that lstat shows.
    still_fifo =
      case result do
        {:ok, f} ->
          post = File.lstat(target)
          match?({:ok, %{type: :other}}, post) and real_fifo?(target) and
            handle_matches?(handle_info(f), post)

        _ ->
          true
      end

    case result do
      {:ok, f} when fired or not still_fifo ->
        File.close(f)

        if fired,
          do: {:refused, "external-table path refused: #{inspect(target)} is a FIFO with no " <>
                "reader within #{div(@fifo_open_ms, 1000)} s; start the reader before the statement"},
          else: {:refused, "external-table path refused: #{inspect(target)} changed during the open"}

      other ->
        other
    end
  end

  defp exists_refusal(target),
    do:
      "external-table write refused: the file #{inspect(target)} exists, and the driver " <>
        "does not replace an existing file. Remove the file, or, for an unload, connect with " <>
        "unload_overwrite: true to replace it"

  # (#122) True when the real directory of target is not the real root. An
  # unresolvable directory counts as below, so the caller refuses.
  defp below_subdir?(%{local_data_dir: dir}, _target) when dir in [nil, ""], do: false

  defp below_subdir?(%{local_data_dir: dir}, target) do
    with {:ok, root} <- realpath(dir),
         {:ok, parent} <- realpath(Path.dirname(target)) do
      String.trim_trailing(parent, "/") != String.trim_trailing(root, "/")
    else
      _ -> true
    end
  end

  defp null_device do
    if match?({:win32, _}, :os.type()), do: "NUL", else: "/dev/null"
  end

  # ---- external-table path containment (#48) -----------------------------------
  #
  # Compares CANONICAL paths. A string-prefix test is worthless: it passes "..",
  # an absolute path, a symlink pointing out, and a sibling directory that merely
  # shares the prefix ("/allowedevil" vs "/allowed"). The path often does not
  # exist yet (an unload creates it), so the PARENT is resolved and the file name
  # re-attached. Returns the resolved path, or nil when refused (the first reason
  # is recorded and raised at ReadyForQuery). With no local_data_dir: unchanged.
  defp checked_ext_path(%{local_data_dir: dir}, candidate) when dir in [nil, ""], do: candidate

  defp checked_ext_path(%{local_data_dir: dir}, candidate) do
    # (#466) A relative name resolves against local_data_dir, not the working
    # directory of the BEAM. All drivers use the same rule.
    candidate = strip_verbatim(candidate)
    candidate = if Path.type(candidate) == :relative, do: Path.join(dir, candidate), else: candidate
    base = Path.basename(candidate)

    with {:root, {:ok, root}} <- {:root, realpath(dir)},
         {:base, false} <- {:base, base in ["", ".", ".."]},
         {:parent, {:ok, parent}} <- {:parent, realpath(Path.dirname(candidate))} do
      resolved = Path.join(parent, base)
      prefix = String.trim_trailing(root, "/") <> "/"

      if resolved == root or String.starts_with?(resolved, prefix) do
        resolved
      else
        ext_refuse(
          "external-table path refused: the server asked for #{inspect(candidate)}, which " <>
            "resolves to #{inspect(resolved)}, outside the configured local_data_dir " <>
            "#{inspect(root)}. This is the #48 containment check; it fires when an appliance " <>
            "(or something impersonating one) names a path outside the allowlist."
        )
      end
    else
      {:root, {:error, why}} ->
        ext_refuse(
          "external-table containment: local_data_dir #{inspect(dir)} cannot be resolved: " <>
            "#{:file.format_error(why)}"
        )

      {:base, true} ->
        ext_refuse(
          "external-table path refused: the server asked for #{inspect(candidate)}, " <>
            "whose final component is not a file name"
        )

      {:parent, {:error, why}} ->
        ext_refuse(
          "external-table path refused: the server asked for #{inspect(candidate)}, " <>
            "whose directory cannot be resolved: #{:file.format_error(why)}"
        )
    end
  end

  # Keep the FIRST reason; the caller treats nil as "refused".
  defp ext_refuse(message) do
    if Process.get({__MODULE__, :ext_refused}) == nil,
      do: Process.put({__MODULE__, :ext_refused}, message)

    nil
  end

  # realpath(3) for a path that must exist: every symlink on the way is
  # resolved (at most 40 hops), ".." is applied to the already-real prefix.
  # WINDOWS CONTAINMENT (review of #1126): strip a \\?\ prefix BEFORE the
  # resolve and again after it, so a ".." inside such a path is applied
  # before any inside-root check.
  defp realpath(path) do
    [root | rest] = Path.split(Path.absname(strip_verbatim(path)))

    case realpath_walk(root, rest, 0) do
      {:ok, real} -> {:ok, strip_verbatim(real)}
      other -> other
    end
  end

  defp realpath_walk(cur, [], _hops), do: {:ok, cur}
  defp realpath_walk(cur, ["." | rest], hops), do: realpath_walk(cur, rest, hops)
  defp realpath_walk(cur, [".." | rest], hops), do: realpath_walk(Path.dirname(cur), rest, hops)

  defp realpath_walk(cur, [comp | rest], hops) do
    next = Path.join(cur, comp)

    case :file.read_link_all(String.to_charlist(next)) do
      {:ok, target} ->
        if hops >= 40 do
          {:error, :eloop}
        else
          target = to_string(target)

          case Path.split(target) do
            ["/" | parts] -> realpath_walk("/", parts ++ rest, hops + 1)
            parts -> realpath_walk(cur, parts ++ rest, hops + 1)
          end
        end

      {:error, :einval} ->
        # not a symlink: it must exist
        case :file.read_file_info(String.to_charlist(next)) do
          {:ok, _} -> realpath_walk(next, rest, hops)
          {:error, why} -> {:error, why}
        end

      {:error, why} ->
        {:error, why}
    end
  end

  # (#95) A NUL-terminated server-chosen name. Tail-recursive with a cap: a
  # peer that never sends the NUL cannot grow the stack or the binary.
  defp read_cstr(conn), do: read_cstr(conn, [], 0)

  defp read_cstr(conn, acc, n) do
    case read_byte(conn) do
      0 ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()

      _ when n >= @max_ext_name ->
        raise Error,
          message: "malformed server message: external-table name longer than #{@max_ext_name} bytes"

      b ->
        read_cstr(conn, [b | acc], n + 1)
    end
  end

  # ---- transport (message envelope is BIG-endian) ------------------------------

  defp send_msg(conn, payload) do
    # wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
    transport_send(conn, <<byte_size(payload) + 4::32>> <> payload)
  end

  defp transport_send(%{transport: :gen_tcp, sock: s}, data), do: check_send(:gen_tcp.send(s, data))
  defp transport_send(%{transport: :ssl, sock: s}, data), do: check_send(:ssl.send(s, data))

  # (#29) A closed socket is a clear error, not a MatchError.
  defp check_send(:ok), do: :ok
  defp check_send({:error, :closed}), do: raise(Error, message: "connection is closed")
  defp check_send({:error, why}), do: raise(Error, message: "send: #{inspect(why)}")

  # The read timeout is conn.timeout, or the time left before the drain
  # deadline after a cancel (#188).
  defp recv_timeout(conn) do
    case Process.get({__MODULE__, :deadline}) do
      nil ->
        # (#816 review) In a stream the timeout is one budget for all the
        # waits for the server of the statement, not a new limit per read.
        case Process.get({__MODULE__, :budget_until}) do
          nil ->
            base = conn.timeout || 30_000

            # (#1073) The read never waits past the query timeout moment.
            case Process.get({__MODULE__, :stmt_until}) do
              nil -> base
              u -> min(base, max(u - System.monotonic_time(:millisecond), 0))
            end

          u ->
            max(u - System.monotonic_time(:millisecond), 0)
        end

      d -> max(min(d, Process.get({__MODULE__, :resend_at}) || d) - System.monotonic_time(:millisecond), 0)
    end
  end

  defp transport_recv_t(%{transport: :gen_tcp, sock: s}, n, t), do: :gen_tcp.recv(s, n, t)
  defp transport_recv_t(%{transport: :ssl, sock: s}, n, t), do: :ssl.recv(s, n, t)

  # ---- no cancel after the complete answer (#1068, contract 9.10.1) ------------
  #
  # A cancel request that reaches NPS after the 'Z' of a statement, while the
  # session is idle in a transaction, aborts that transaction, and NPS 11.2
  # then sends an extra 'E' and 'Z'. So cancel/1 sends at once only when the
  # reader waits on the server. Else it holds the cancel, and the reader
  # takes the bytes that are already received. The reader sends the held
  # cancel at the first of: a probe read that finds no byte within 5 ms,
  # 8 MiB read, or 1 s of reading. A timer sends it after 30 s. A 'Z' makes
  # the held cancel void.
  @probe_ms 5
  @late_max_bytes 8 * 1024 * 1024
  @late_max_read_us 1_000_000
  @late_gap_us 10_000
  @late_wait_ms 500

  # The 1 s bound of reading after the timeout moment. A test can move it.
  defp late_read_us, do: Application.get_env(:smart_wire, :late_cancel_read_ms, div(@late_max_read_us, 1000)) * 1000

  defp late_cap_ms, do: Application.get_env(:smart_wire, :late_cancel_cap_ms, 30_000)

  # Every read of an answer goes through here while a statement runs.
  defp sock_read(%{state: st} = conn, n) when st != nil do
    run = :atomics.get(st, 1)

    if run != 0 and Process.get({__MODULE__, :busy}) do
      hold_at_query_timeout(conn, st, run)
      held = :atomics.get(st, 10) == run
      if held and late_bounds_passed?() do
        Logger.debug("smartwire: the held cancel request goes out at a read bound: #{inspect(Process.get({__MODULE__, :late}))}")
        release_held(conn, st, run)
      end

      timeout_cancel_sent(st, run)
      t0 = System.monotonic_time(:microsecond)

      case transport_recv_t(conn, n, @probe_ms) do
        {:ok, data} = ok ->
          if held, do: late_account(byte_size(data), t0)
          ok

        {:error, :timeout} ->
          # No byte within 5 ms: the reader now waits on the server. A
          # cancel/1 that comes from now on sends at once. The check of slot
          # 10 after the write of slot 9 closes the race with cancel/1, which
          # writes slot 10 and then reads slot 9.
          :atomics.put(st, 9, run)

          try do
            if :atomics.get(st, 10) == run do
              Logger.debug("smartwire: the held cancel request goes out: no byte came within #{@probe_ms} ms")
              release_held(conn, st, run)
            end

            timeout_cancel_sent(st, run)
            # The time left is read again here, after the probe: a wait that
            # ends before the deadline would look like the deadline itself.
            transport_recv_t(conn, n, recv_timeout(conn))
          after
            :atomics.put(st, 9, 0)
          end

        other ->
          other
      end
    else
      transport_recv_t(conn, n, recv_timeout(conn))
    end
  end

  defp sock_read(conn, n), do: transport_recv_t(conn, n, recv_timeout(conn))

  # (#1073 with 9.10.1) The query timeout moment came while the reader takes
  # bytes that are already received: the complete answer can be among them,
  # so the cancel is held, as for cancel/1. (When the moment comes while the
  # reader waits on the server, the read times out and on_timeout/2 sends
  # the cancel at once.)
  defp hold_at_query_timeout(conn, st, run) do
    u = Process.get({__MODULE__, :stmt_until})

    if u != nil and !Process.get({__MODULE__, :hold_timeout}) and !Process.get({__MODULE__, :cancelled}) and
         System.monotonic_time(:millisecond) >= u do
      Process.put({__MODULE__, :hold_timeout}, true)

      if conn.backend != nil and :atomics.get(st, 11) != run and :atomics.get(st, 10) != run do
        :atomics.put(st, 10, run)
        start_cap_timer(conn, run)
      end
    end
  end

  # The held cancel of the query timeout went out (from the reader, or from
  # the timer at the 30 s bound): from now on the statement is a cancelled
  # statement with ONE drain deadline, as after on_timeout/2.
  defp timeout_cancel_sent(st, run) do
    if Process.get({__MODULE__, :hold_timeout}) == true and !Process.get({__MODULE__, :cancelled}) and
         :atomics.get(st, 11) == run do
      Process.put({__MODULE__, :cancelled}, true)
      now = System.monotonic_time(:millisecond)
      Process.put({__MODULE__, :deadline}, now + drain_ms())
      Process.put({__MODULE__, :resend_at}, now + div(drain_ms(), 2))
    end
  end

  # The time in the reads and the short gaps between them, after the
  # reader first saw the held cancel. A long gap is the caller's own work
  # (a paused stream) and does not count.
  defp late_account(bytes, t0) do
    t1 = System.monotonic_time(:microsecond)
    {b, r, last} = Process.get({__MODULE__, :late}, {0, 0, nil})
    gap = if last != nil and t0 - last < @late_gap_us, do: max(t0 - last, 0), else: 0
    Process.put({__MODULE__, :late}, {b + bytes, r + (t1 - t0) + gap, t1})
  end

  defp late_bounds_passed? do
    {b, r, _} = Process.get({__MODULE__, :late}, {0, 0, nil})
    b >= @late_max_bytes or r >= late_read_us()
  end

  # Only one cancel goes out for one run. Slot 11 holds the run whose cancel
  # went out, or minus the run whose 'Z' the reader read first.
  defp claim_cancel(st, run) do
    cur = :atomics.get(st, 11)

    cond do
      run == 0 or cur == run or cur == -run -> false
      :atomics.get(st, 1) != run -> false
      :atomics.compare_exchange(st, 11, cur, run) == :ok -> true
      true -> claim_cancel(st, run)
    end
  end

  defp release_held(conn, st, run) do
    if claim_cancel(st, run), do: send_cancel(conn)
    :ok
  end

  # At 'Z': a held cancel is void. Returns true when a cancel of this run
  # went out before the 'Z' (it can cross the complete answer).
  defp mark_complete(st, run) do
    :atomics.put(st, 10, 0)
    cur = :atomics.get(st, 11)

    cond do
      run == 0 or cur == -run -> false
      cur == run -> true
      :atomics.compare_exchange(st, 11, cur, -run) == :ok -> false
      true -> mark_complete(st, run)
    end
  end

  # (#1068, 9.10.1 rule 2.1) A cancel of this run went out, the answer
  # ended without an error, and the session is in a transaction: the
  # cancel may have aborted it after the 'Z'. Wait at most 0.5 s for the
  # late 'E' and its 'Z'. When none comes, the next statement looks first.
  defp late_after_z(%{state: st} = conn) when st != nil do
    run = :atomics.get(st, 1)

    cond do
      not mark_complete(st, run) or not tx_open?(conn) ->
        :ok

      tx_failed?(conn) ->
        # The answer ended with an error: as a rule the cancel caused it, and
        # no second 'E' comes. Not certain (the statement can fail by itself
        # while the cancel crosses), so the next statement looks first. No
        # wait here: every cancel in a transaction would pay it.
        :atomics.put(st, 13, 1)

      true ->
        # A cancel/1 of another process can still be on its way: wait until
        # the server has applied it (its connection is closed), and only then
        # start the 0.5 s wait for the late 'E'.
        wait_cancels(st, System.monotonic_time(:millisecond) + @cancel_ms)

        case late_answer(conn, @late_wait_ms) do
          nil ->
            :atomics.put(st, 13, 1)

          text ->
            set_tx(conn, 1, 1)
            Process.put({__MODULE__, :late_err}, text)
        end
    end

    :ok
  end

  defp late_after_z(_conn), do: :ok

  # (#1068, 9.10.1 rule 2.2) Before the next statement or COMMIT: read a
  # late 'E' that is already here. It never becomes the answer of the next
  # statement, and the connection stays open.
  defp absorb_late(%{state: st} = conn) when st != nil do
    if :atomics.exchange(st, 13, 0) == 1 do
      case late_answer(conn, @probe_ms) do
        nil ->
          # Not here yet. It can still come in front of the answer of the
          # statement that is sent now: first_message/2 looks for it.
          Process.put({__MODULE__, :late_pending}, true)
          :ok

        text ->
          if tx_open?(conn), do: set_tx(conn, 1, 1)

          Logger.warning(
            "smartwire: a cancel request reached the server after the last statement had " <>
              "ended; the server aborted the open transaction (server: #{text})"
          )
      end
    end

    :ok
  end

  defp absorb_late(_conn), do: :ok

  # (#1068, 9.10.1 rule 2.2) The first message of an answer, when a late 'E'
  # was possible and had not come before the send. An 'E' with the cancel
  # text, for a statement whose own cancel did not go out, is that late 'E':
  # the server sent it and its 'Z' before it read this statement. Read both,
  # fail the transaction and go on: the real answer of this statement
  # follows. Without this the statement took the late 'E' as its answer and
  # every later statement read the answer of the statement before it.
  # Returns :late, {:err, text} (another 'E': its body is read) or :no.
  defp first_message(%{state: st} = conn, r) do
    pending = Process.delete({__MODULE__, :late_pending})

    if pending == true and r == ?E and st != nil do
      text = read_body(conn) |> :binary.split(<<0>>) |> hd() |> String.trim()
      run = :atomics.get(st, 1)

      if String.contains?(String.downcase(text), "cancel") and :atomics.get(st, 11) != run do
        case read_byte(conn) do
          ?Z ->
            read_n(conn, 4)
            read_body(conn)

          other ->
            raise Error, message: "the server sent message #{other} after a late cancel error, not ReadyForQuery"
        end

        if tx_open?(conn), do: set_tx(conn, 1, 1)
        co_put(late_abort: true)

        Logger.warning(
          "smartwire: a cancel request reached the server after the last statement had " <>
            "ended; the server aborted the open transaction (server: #{text})"
        )

        :late
      else
        {:err, text}
      end
    else
      :no
    end
  end

  # The late answer: 'E' and then 'Z'. nil when no byte comes in `wait` ms.
  # Any other message after a 'Z' means the stream is out of step: close.
  defp late_answer(conn, wait) do
    case transport_recv_t(conn, 1, wait) do
      {:error, :timeout} ->
        nil

      {:ok, "E"} ->
        read_n(conn, 4)
        text = read_body(conn) |> :binary.split(<<0>>) |> hd() |> String.trim()

        case read_byte(conn) do
          ?Z ->
            read_n(conn, 4)
            read_body(conn)
            text

          other ->
            close_now(conn)
            raise Error, message: "the server sent message #{other} after a late cancel error, " <>
                                    "not ReadyForQuery; the connection is closed"
        end

      {:ok, <<b>>} ->
        close_now(conn)
        raise Error, message: "the server sent message #{b} after ReadyForQuery, before the " <>
                                "next statement; the connection is closed"

      {:error, why} ->
        raise Error, message: "recv: #{inspect(why)}"
    end
  end

  defp late_text(text),
    do:
      "the statement ended, but its cancel request reached the server after the end: the " <>
        "server aborted the open transaction; roll back (server: #{text}) (SQLSTATE 57014)"

  defp read_n(_conn, 0), do: <<>>
  defp read_n(conn, n) do
    # #188: during a drain, check the absolute deadline (and the resend
    # time) before every read, not only when a read times out.
    case Process.get({__MODULE__, :deadline}) do
      nil -> read_n_now(conn, n)
      d ->
        due = min(d, Process.get({__MODULE__, :resend_at}) || d)
        if System.monotonic_time(:millisecond) >= due, do: on_timeout(conn, n), else: read_n_now(conn, n)
    end
  end

  defp read_n_now(conn, n) do
    case sock_read(conn, n) do
      {:ok, data} when byte_size(data) == n -> idle_after_abort(); data
      {:ok, data} -> data <> read_n(conn, n - byte_size(data))
      {:error, :timeout} -> on_timeout(conn, n)
      {:error, why} -> raise Error, message: "recv: #{inspect(why)}"
    end
  end

  # #188: a read timed out. A recv that times out keeps the bytes it has
  # received, so the stream position is known. While a statement runs: send
  # the cancel request, then go on reading with ONE drain deadline. When the
  # drain deadline passes: close, because the statement did not end.
  defp on_timeout(conn, n) do
    resend_at = Process.get({__MODULE__, :resend_at})

    cond do
      # At half the drain deadline, send the cancel once more: a first cancel
      # can be lost (sent before the query started, or ignored).
      resend_at != nil and System.monotonic_time(:millisecond) >= resend_at ->
        Process.delete({__MODULE__, :resend_at})
        send_cancel(conn)
        read_n(conn, n)

      # A read that ends before the drain deadline is not the deadline: read
      # on. Without this an early wake closed the session at half time.
      (d = Process.get({__MODULE__, :deadline})) != nil and System.monotonic_time(:millisecond) < d ->
        read_n(conn, n)

      Process.get({__MODULE__, :deadline}) != nil ->
        # (#292) After a failed load the guard sends a cancel at the full
        # deadline too, then closes (the cancel first: a close under a running
        # statement restarts NPS 7.2).
        if Process.get({__MODULE__, :ext_load_err}) || Process.get({__MODULE__, :ext_abort}) do
          cancel_then_close(conn)
          # the close is done: query_multi/2 must not cancel a third time
          Process.delete({__MODULE__, :busy})
        else
          close_now(conn)
        end

        raise Error,
          message: guard_error_text()

      Process.get({__MODULE__, :busy}) && conn.backend != nil ->
        Process.put({__MODULE__, :cancelled}, true)
        # (#1068) The read waited on the server, so send at once; but only
        # one cancel per run (a cancel/1 may have sent it already).
        st = conn.state
        if st == nil or claim_cancel(st, :atomics.get(st, 1)), do: send_cancel(conn)
        now = System.monotonic_time(:millisecond)
        Process.put({__MODULE__, :deadline}, now + drain_ms())
        Process.put({__MODULE__, :resend_at}, now + div(drain_ms(), 2))
        read_n(conn, n)

      true ->
        raise Error, message: "recv: :timeout"
    end
  end

  # N1 (review of #1119): after a parser abort 'x' the server still sends the
  # log files ('e') and then 'E' and 'Z'. While data arrives the guard waits:
  # each read moves the deadline and the half-time cancel on, so a large
  # .nzlog is never cancelled mid-stream. Only a server that goes quiet for
  # half the drain time gets the cancel. Once a cancel has gone out (no
  # resend time left) the deadline stays fixed.
  defp idle_after_abort do
    if Process.get({__MODULE__, :ext_abort}) && Process.get({__MODULE__, :resend_at}) &&
         !Process.get({__MODULE__, :ext_load_err}) do
      now = System.monotonic_time(:millisecond)
      Process.put({__MODULE__, :deadline}, now + drain_ms())
      Process.put({__MODULE__, :resend_at}, now + div(drain_ms(), 2))
    end
  end

  defp read_byte(conn), do: read_n(conn, 1) |> :binary.first()
  defp read_body(conn) do
    <<len::signed-32>> = read_n(conn, 4)
    read_n(conn, len)
  end

  defp expect_n(conn, step) do
    case read_byte(conn) do
      ?N -> :ok
      # (#273) the server refused this handshake step: keep its reason
      ?E -> raise Error, message: "#{step}: refused by the server: #{handshake_error_text(conn)}"
      other -> raise Error, message: "#{step}: expected 'N' got #{other}"
    end
  end
end

defmodule SmartWire.RowStream do
  @moduledoc """
  The enumerable that `SmartWire.stream/3` returns (#816). It marks an
  exception that the caller's own code raises, so that the early end of the
  stream keeps that exception and only logs a drain error.
  """
  defstruct [:inner]

  defimpl Enumerable do
    def reduce(%{inner: inner}, acc, fun) do
      wrapped = fn x, a ->
        try do
          fun.(x, a)
        catch
          kind, why ->
            Process.put({SmartWire, :caller_raised}, true)
            :erlang.raise(kind, why, __STACKTRACE__)
        end
      end

      Enumerable.reduce(inner, acc, wrapped)
    end

    def count(_), do: {:error, __MODULE__}
    def member?(_, _), do: {:error, __MODULE__}
    def slice(_), do: {:error, __MODULE__}
  end
end

# (#1039) The catalog module uses this module, so a script loads it after it.
case Code.ensure_compiled(SmartWire.Catalog) do
  {:module, _} -> :ok
  _ -> Code.require_file("smart_wire/catalog.ex", __DIR__)
end

# (CATALOG-AND-LOAD.md section 7) The load module uses both.
case Code.ensure_compiled(SmartWire.Load) do
  {:module, _} -> :ok
  _ -> Code.require_file("smart_wire/load.ex", __DIR__)
end
