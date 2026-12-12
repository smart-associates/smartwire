defmodule SmartWire.Session do
  @moduledoc """
  The session settings of `docs/session-settings.md` (#1073).

  A user gives NPS session settings (time zone, client name, priority,
  optimizer switches, query timeout) once: in the machine file, the user
  file, an environment variable `SMARTWIRE_SESSION_<NAME>` or the connect
  option `session: %{name => value}`. A higher source replaces the value of
  a lower source, setting by setting. The driver applies them after the
  login, in `rule_order`, one statement each.

  Every rule is a row of `priv/session-settings.json`, an exact copy of the
  shared catalog. The file named by `SMARTWIRE_SESSION_CATALOG` can replace a
  row or add one, with no driver release.

  The driver never puts raw input into SQL: it checks the value by the type
  of the row and builds the literal from the checked value only.

  Limit on Windows: Erlang cannot read the owner or the access list of a
  file, so the driver cannot do the trust check of the contract there. A
  session file or site catalog that exists on Windows is refused with an
  error (fail closed). Use the environment variables or the connect option,
  or switch the file off with an empty `SMARTWIRE_SESSION_MACHINE_FILE` or
  `SMARTWIRE_SESSION_USER_FILE`.
  """

  require Logger
  import Bitwise

  @shipped_path Path.expand("../../priv/session-settings.json", __DIR__)
  @external_resource @shipped_path
  @shipped_text File.read!(@shipped_path)

  @prefix "SMARTWIRE_SESSION_"
  # These variables configure the feature; they are not settings.
  @control_vars ~w(MACHINE_FILE USER_FILE CATALOG)
  @max_file 1024 * 1024
  @client_rows ["query_timeout"]
  @offset_re ~r/(^[+\-0-9])|((^|\/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]/i
  @int_re ~r/\A[+-]?[0-9]+\z/
  @number_re ~r/\A[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?\z/

  @doc false
  def shipped_text, do: @shipped_text

  @doc "The one name function of the contract: trim, lower case, `-`, `.` and space become `_`."
  def normalise(name) do
    name |> to_string() |> String.trim() |> String.downcase() |> String.replace(["-", ".", " "], "_")
  end

  @doc """
  Resolve the settings of one connection. Returns
  `{:ok, %{sets: [%{name:, sql:, source:, literal:}], query_timeout: seconds | nil, timeout_source: text | nil}}`
  in `rule_order`, or `{:error, message}`. `env` is a map of the environment
  (tests give their own); `os` is `:os.type/0`. `root_uid` is the uid that
  must own a machine file and a site catalog: always 0, except in a test
  that does not run as root. `SmartWire.connect/1` never gives another value.
  """
  def resolve(host, port, database, session \\ nil, env \\ System.get_env(), os \\ :os.type(), root_uid \\ 0) do
    Process.put({__MODULE__, :root_uid}, root_uid)
    index = load_catalog(env, os)
    {machine, user} = default_paths(env, os)

    layers =
      [
        machine && read_file(machine, :machine, host, port, database, index, os),
        user && read_file(user, :user, host, port, database, index, os),
        env_layer(env, index),
        option_layer(session, index)
      ]
      |> Enum.reject(&is_nil/1)

    # A higher source replaces a lower one, setting by setting.
    merged = Enum.reduce(layers, %{}, &Map.merge(&2, &1))

    resolved =
      merged
      |> Map.values()
      |> Enum.map(fn {row, value, source, _given} -> {row, to_literal(row, value, source), source} end)
      |> Enum.sort_by(fn {row, _, _} -> row["rule_order"] end)

    sets =
      for {%{"apply" => "set"} = row, lit, source} <- resolved do
        # String.replace/3 with a binary pattern and a binary replacement puts
        # the literal in as it is: no "$1" or "\\1" in a value is read.
        %{name: row["name"], sql: String.replace(row["sql_template"], "{value}", lit), source: source, literal: lit}
      end

    {qt, qt_source} =
      case Enum.find(resolved, fn {row, _, _} -> row["name"] == "query_timeout" end) do
        {_, lit, source} -> {String.to_integer(lit), source}
        nil -> {nil, nil}
      end

    {:ok, %{sets: sets, query_timeout: qt, timeout_source: qt_source}}
  catch
    {:setting, msg} -> {:error, msg}
  after
    Process.delete({__MODULE__, :root_uid})
  end

  defp bad(msg), do: throw({:setting, msg})

  # ---- the catalog ---------------------------------------------------------------

  @doc false
  # %{normalised name or alias => row} of the merged catalog.
  def load_catalog(env, os \\ :os.type()) do
    shipped =
      case :persistent_term.get({__MODULE__, :shipped}, nil) do
        nil ->
          rows = parse_catalog(@shipped_text, "file", @shipped_path)
          :persistent_term.put({__MODULE__, :shipped}, rows)
          rows

        rows ->
          rows
      end

    site =
      case Map.get(env, @prefix <> "CATALOG") do
        nil -> []
        "" -> []
        path -> site_rows(path, os)
      end

    build_index(shipped, site)
  end

  defp parse_catalog(text, label, path) do
    doc =
      case SmartWire.Json.decode(text) do
        {:ok, doc} -> doc
        {:error, why} -> bad("cannot read the session catalog #{label} #{path}: #{why}")
      end

    rows = is_map(doc) && doc["settings"]
    unless is_list(rows), do: bad("the session catalog #{label} #{path} has no 'settings' list")
    Enum.each(rows, &check_row(&1, label, path))
    rows
  end

  defp check_row(row, label, path) do
    name = is_map(row) && row["name"]

    unless is_binary(name) and name != "",
      do: bad("the session catalog #{label} #{path}: a row has no 'name'")

    fail = fn why -> bad("the session catalog #{label} #{path}: row '#{name}': #{why}") end
    unless is_integer(row["rule_order"]), do: fail.("rule_order must be an integer")
    unless is_boolean(row["is_active"]), do: fail.("is_active must be true or false")
    unless is_list(row["aliases"] || []) and Enum.all?(row["aliases"] || [], &is_binary/1), do: fail.("aliases must be a list of names")

    case row["apply"] do
      "client" ->
        # (9.1.2) Only a client setting that this driver implements.
        unless normalise(name) in @client_rows,
          do: bad("session setting '#{name}': apply=client is not implemented by this driver")

      "set" ->
        t = row["sql_template"]

        cond do
          t == nil and row["is_active"] == true -> fail.("an active row needs a sql_template")
          t == nil -> :ok
          not is_binary(t) -> fail.("sql_template must be a text")
          length(String.split(t, "{value}")) != 2 -> fail.("sql_template must contain {value} exactly once")
          not Regex.match?(~r/\A(SET |ALTER SESSION SET )/i, t) -> fail.("sql_template must start with SET or ALTER SESSION SET")
          true ->
            for banned <- [";", "'", "\"", "--", "/*"], String.contains?(t, banned),
              do: fail.("sql_template must not contain #{inspect(banned)}")
        end

      other ->
        fail.("apply must be 'set' or 'client', not #{inspect(other)}")
    end

    if row["type"] == "enum" do
      allowed = row["allowed"]
      unless is_list(allowed) and allowed != [], do: fail.("an enum row needs 'allowed' values")

      for a <- allowed, not (is_binary(a) and Regex.match?(~r/\A[A-Za-z0-9_]+\z/, a)),
        do: fail.("allowed value #{inspect(a)} is not a plain word (letters, digits, '_')")
    end

    :ok
  end

  # The site catalog: the trust check runs on every connect (9.9.1); only the
  # parse is cached, by path, size and modification time (9.8).
  defp site_rows(path, os) do
    unless Path.type(path) == :absolute, do: bad("the session catalog path #{inspect(path)} is not absolute")

    case open_checked(path, :catalog, os) do
      :missing ->
        bad("cannot read the session catalog site file #{path}: the file does not exist")

      {text, key} ->
        case :persistent_term.get({__MODULE__, :site}, nil) do
          {^key, rows} ->
            rows

          _ ->
            rows = parse_catalog(text, "site file", path)
            :persistent_term.put({__MODULE__, :site}, {key, rows})
            rows
        end
    end
  end

  defp build_index(shipped, site) do
    # (9.9.6) A site row replaces the shipped row with the same name after
    # normalisation, or adds a row.
    site_names = MapSet.new(site, &normalise(&1["name"]))
    rows = Enum.reject(shipped, &MapSet.member?(site_names, normalise(&1["name"]))) ++ site

    Enum.reduce(rows, %{}, fn row, index ->
      Enum.reduce([row["name"] | row["aliases"] || []], index, fn n, index ->
        key = normalise(n)

        case index do
          %{^key => other} ->
            # (9.1.5) also two site rows with the same name
            bad("the session catalog: the name '#{n}' of row '#{row["name"]}' collides with row '#{other["name"]}'")

          _ ->
            Map.put(index, key, row)
        end
      end)
    end)
  end

  @doc false
  def lookup(index, name, source) do
    case Map.get(index, normalise(name)) do
      nil ->
        bad("unknown session setting '#{name}' (from #{source})")

      %{"is_active" => true} = row ->
        row

      row ->
        bad("session setting '#{name}' is not enabled: #{row["reason_excluded"] || "the row is not active"} (from #{source})")
    end
  end

  # ---- values -----------------------------------------------------------------------

  @doc false
  # The SQL literal of a checked value. Raw input never reaches SQL.
  def literal(row, value, source) do
    {:ok, to_literal(row, value, source)}
  catch
    {:setting, msg} -> {:error, msg}
  end

  defp to_literal(row, value, source) do
    name = row["name"]
    fail = fn why -> bad("session setting '#{name}': #{why} (from #{source})") end

    text =
      case value do
        v when is_binary(v) -> if String.valid?(v), do: String.trim(v), else: fail.("the value is not valid UTF-8")
        v when is_boolean(v) -> to_string(v)
        v when is_integer(v) -> Integer.to_string(v)
        v when is_float(v) -> Float.to_string(v)
        v when is_atom(v) and v != nil -> Atom.to_string(v)
        v -> fail.("a text, a number or a boolean is needed, not #{inspect(v)}")
      end

    case row["type"] do
      "bool" ->
        case String.downcase(text) do
          t when t in ~w(true on 1 yes) -> "TRUE"
          t when t in ~w(false off 0 no) -> "FALSE"
          _ -> fail.("#{inspect(text)} is not true/false/on/off/1/0/yes/no")
        end

      "int" ->
        # (9.9.2) the length check comes before any parse
        if String.length(text) > 64, do: fail.("#{String.length(text)} characters is too long for a number")
        unless Regex.match?(@int_re, text), do: fail.("#{inspect(text)} is not a decimal integer")
        n = String.to_integer(text)
        if n < -9_223_372_036_854_775_808 or n > 9_223_372_036_854_775_807, do: fail.("#{inspect(text)} does not fit in a 64-bit integer")
        check_range(row, n, fail)
        Integer.to_string(n)

      "number" ->
        if String.length(text) > 64, do: fail.("#{String.length(text)} characters is too long for a number")
        unless Regex.match?(@number_re, text), do: fail.("#{inspect(text)} is not a decimal number")

        f =
          case parse_float(text) do
            {:ok, f} -> f
            :error -> fail.("#{inspect(text)} is not a finite number")
          end

        check_range(row, f, fail)
        number_literal(f)

      "enum" ->
        case Enum.find(row["allowed"], &(String.downcase(&1) == String.downcase(text))) do
          nil -> fail.("#{inspect(text)} is not one of #{Enum.join(row["allowed"], ", ")}")
          a -> String.upcase(a)
        end

      "string" ->
        # The value as given, not trimmed: a string may start or end with a blank.
        raw = if is_binary(value), do: value, else: text

        unless raw |> :binary.bin_to_list() |> Enum.all?(&(&1 in 0x20..0x7E)),
          do: fail.("only printable ASCII (0x20..0x7E) is accepted")

        max = row["max_length"]
        if is_integer(max) and byte_size(raw) > max, do: fail.("#{byte_size(raw)} characters is more than the maximum #{max}")
        quote_literal(raw)

      "timezone" ->
        # NPS takes any text and falls back to UTC in silence for an offset
        # or an unknown name (measured on 7.2 and 11.2).
        if Regex.match?(@offset_re, text),
          do: fail.("#{inspect(text)} is an offset; give an IANA zone name such as Europe/Warsaw")

        low = String.downcase(text)

        zone =
          cond do
            low == "utc" -> "UTC"
            low == "etc/utc" -> "Etc/UTC"
            true ->
              case zones() do
                nil ->
                  fail.("the time zone cannot be checked: this client has no time zone database " <>
                          "(no zoneinfo folder and no Tzdata application)")

                map ->
                  Map.get(map, low) || fail.("#{inspect(text)} is not a time zone name that this client knows")
              end
          end

        quote_literal(zone)

      other ->
        fail.("the catalog type #{inspect(other)} is not supported by this driver")
    end
  end

  defp quote_literal(text), do: "'" <> String.replace(text, "'", "''") <> "'"

  defp check_range(row, n, fail) do
    lo = row["min"]
    hi = row["max"]
    if is_number(lo) and n < lo, do: fail.("#{fmt_num(n)} is less than the minimum #{fmt_num(lo)}")
    if is_number(hi) and n > hi, do: fail.("#{fmt_num(n)} is more than the maximum #{fmt_num(hi)}")
    :ok
  end

  defp fmt_num(n) when is_integer(n), do: Integer.to_string(n)
  defp fmt_num(n), do: number_literal(n)

  # Float.parse/1 needs a digit on each side of the point and no '+' sign.
  defp parse_float(text) do
    t = String.trim_leading(text, "+")
    {sign, t} = if String.starts_with?(t, "-"), do: {"-", String.slice(t, 1..-1//1)}, else: {"", t}
    [mant | exp] = String.split(t, ~r/[eE]/)
    mant = if String.starts_with?(mant, "."), do: "0" <> mant, else: mant
    mant = cond do
      String.ends_with?(mant, ".") -> mant <> "0"
      not String.contains?(mant, ".") -> mant <> ".0"
      true -> mant
    end
    exp = case exp do [] -> ""; [e] -> "e" <> String.trim_leading(e, "+") end

    case Float.parse(sign <> mant <> exp) do
      {f, ""} -> {:ok, f}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc false
  # (9.9.5) An integral value below 1e15 is its integer digits. Every other
  # value is the scientific form of its shortest round-trip digits.
  def number_literal(f) when is_integer(f), do: Integer.to_string(f)

  def number_literal(f) when is_float(f) do
    if f == Float.floor(f) and abs(f) < 1.0e15 do
      Integer.to_string(trunc(f))
    else
      s = Float.to_string(f)
      {neg, s} = if String.starts_with?(s, "-"), do: {"-", String.slice(s, 1..-1//1)}, else: {"", s}
      {mant, exp} = case String.split(s, "e") do [m, e] -> {m, String.to_integer(e)}; [m] -> {m, 0} end
      [int, frac] = case String.split(mant, ".") do [i, f] -> [i, f]; [i] -> [i, ""] end
      digits = int <> frac
      exp = exp + String.length(int) - 1
      lead = String.length(digits) - String.length(String.trim_leading(digits, "0"))
      digits = digits |> String.trim_leading("0") |> String.trim_trailing("0")
      exp = exp - lead
      <<first::binary-size(1), rest::binary>> = digits
      neg <> first <> if(rest == "", do: "", else: "." <> rest) <> "e" <> Integer.to_string(exp)
    end
  end

  # ---- the time zone list ---------------------------------------------------------

  @doc false
  # %{lower-case name => canonical name}, or nil when the client has no list.
  # Built once per VM (9.8).
  def zones do
    case :persistent_term.get({__MODULE__, :zones}, :unset) do
      :unset ->
        z = load_zones()
        :persistent_term.put({__MODULE__, :zones}, z)
        z

      z ->
        z
    end
  end

  defp load_zones do
    names =
      cond do
        # An application that has the Tzdata package: its list.
        Code.ensure_loaded?(Tzdata) and function_exported?(Tzdata, :zone_list, 0) ->
          apply(Tzdata, :zone_list, []) ++ (if function_exported?(Tzdata, :link_list, 0), do: apply(Tzdata, :link_list, []), else: [])

        true ->
          dirs = [System.get_env("TZDIR"), "/usr/share/zoneinfo", "/usr/lib/zoneinfo", "/usr/share/lib/zoneinfo", "/etc/zoneinfo"]
          Enum.find_value(dirs, [], fn d -> if d && File.dir?(d), do: zone_files(d, ""), else: nil end)
      end

    if names == [], do: nil, else: Map.new(names, &{String.downcase(&1), &1})
  end

  # The zone files of a zoneinfo folder: every file that starts with "TZif".
  # The folders posix and right hold copies under other rules.
  defp zone_files(root, rel) do
    case File.ls(Path.join(root, rel)) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn e ->
          r = if rel == "", do: e, else: rel <> "/" <> e
          full = Path.join(root, r)

          cond do
            rel == "" and e in ["posix", "right"] -> []
            File.dir?(full) -> zone_files(root, r)
            tzif?(full) -> [r]
            true -> []
          end
        end)

      _ ->
        []
    end
  end

  defp tzif?(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        r = :file.read(fd, 4)
        :file.close(fd)
        r == {:ok, "TZif"}

      _ ->
        false
    end
  end

  # ---- the files -----------------------------------------------------------------------

  @doc false
  # {machine path | nil, user path | nil}. An empty variable switches the
  # file off. The driver never uses a relative path (9.4).
  def default_paths(env, os \\ :os.type()) do
    windows = match?({:win32, _}, os)

    folder = fn var, which ->
      case Map.get(env, var) do
        v when v in [nil, ""] ->
          Logger.debug("smartwire: #{var} is not set, so there is no #{which} session file")
          nil

        v ->
          v
      end
    end

    pick = fn var, default ->
      case Map.get(env, var) do
        nil -> default.()
        "" -> nil
        path -> if Path.type(path) == :absolute, do: path, else: bad("the session file path #{inspect(path)} (#{var}) is not absolute")
      end
    end

    machine =
      pick.(@prefix <> "MACHINE_FILE", fn ->
        if windows,
          do: (d = folder.("ProgramData", "machine")) && d <> "\\SmartWire\\session.conf",
          else: "/etc/smartwire/session.conf"
      end)

    user =
      pick.(@prefix <> "USER_FILE", fn ->
        if windows,
          do: (d = folder.("APPDATA", "user")) && d <> "\\SmartWire\\session.conf",
          else: (d = folder.("HOME", "user")) && Path.type(d) == :absolute && Path.join(d, ".smartwire/session.conf") || nil
      end)

    {machine, user}
  end

  # The current numeric user id (POSIX), found once per VM. Erlang has no
  # call for it, so the driver asks the system tool by its absolute path
  # (never through PATH), or reads the owner of /proc/self.
  defp current_uid do
    case :persistent_term.get({__MODULE__, :uid}, :unset) do
      :unset ->
        uid =
          Enum.find_value(["/usr/bin/id", "/bin/id"], fn exe ->
            with true <- File.regular?(exe),
                 {out, 0} <- System.cmd(exe, ["-u"], stderr_to_stdout: true),
                 {n, ""} <- Integer.parse(String.trim(out)) do
              n
            else
              _ -> nil
            end
          end) ||
            case :file.read_file_info(~c"/proc/self") do
              {:ok, info} -> elem(info, 12)
              _ -> nil
            end

        :persistent_term.put({__MODULE__, :uid}, uid)
        uid

      uid ->
        uid
    end
  end

  @doc false
  # Test hook: the uid that the trust check takes as the current user.
  def put_current_uid(uid), do: :persistent_term.put({__MODULE__, :uid}, uid)

  defp kind_text(:machine), do: "machine session file"
  defp kind_text(:user), do: "user session file"
  defp kind_text(:catalog), do: "session catalog site file"

  # Check the file, then read the SAME open file (4.1): nobody can swap the
  # file between the check and the read. Returns :missing, or {text, key}
  # where key is {path, size, mtime}. A refused file is an error.
  defp open_checked(path, kind, os) do
    what = kind_text(kind)
    refuse = fn why -> bad("the #{what} #{path} is refused: #{why}") end

    case :file.read_link_info(path) do
      {:error, reason} when reason in [:enoent, :enotdir] ->
        :missing

      {:error, reason} ->
        bad("cannot read the #{what} #{path}: #{:file.format_error(reason)}")

      {:ok, link_info} ->
        if match?({:win32, _}, os) do
          refuse.("this driver cannot check the owner and the access rights of a file on Windows; " <>
                    "give the settings in SMARTWIRE_SESSION_<NAME> variables or in the connect option, " <>
                    "or switch the file off with an empty SMARTWIRE_SESSION_MACHINE_FILE or SMARTWIRE_SESSION_USER_FILE")
        end

        if elem(link_info, 2) == :symlink, do: refuse.("it is a symbolic link")
        if elem(link_info, 2) != :regular, do: refuse.("it is not a regular file")

        dir = Path.dirname(path)

        case :file.read_link_info(dir) do
          {:ok, d} -> if elem(d, 2) == :symlink, do: refuse.("its folder #{dir} is a symbolic link")
          {:error, reason} -> bad("cannot read the folder of the #{what} #{path}: #{:file.format_error(reason)}")
        end

        case :file.open(path, [:read, :raw, :binary]) do
          {:error, reason} ->
            bad("cannot read the #{what} #{path}: #{:file.format_error(reason)}")

          {:ok, fd} ->
            try do
              info =
                case :file.read_file_info(fd) do
                  {:ok, info} -> info
                  {:error, reason} -> bad("cannot read the #{what} #{path}: #{:file.format_error(reason)}")
                end

              {:file_info, size, type, _acc, _at, mtime, _ct, mode, _links, major, _minor, inode, uid, _gid} = info
              # Erlang has no open flag that refuses a link. The open file
              # must be the file that the link check saw (same device and
              # inode): a swap to a link between the two steps is refused.
              if {major, inode} != {elem(link_info, 9), elem(link_info, 11)},
                do: refuse.("the open file is not the file that was checked (the path changed during the check)")

              if type != :regular, do: refuse.("it is not a regular file")
              if (mode &&& 0o022) != 0, do: refuse.("it is group-writable or world-writable")

              # (9.5) The owner by numeric uid, never by name.
              owner_ok =
                case kind do
                  :user -> uid == 0 or (current_uid() != nil and uid == current_uid())
                  _ -> uid == Process.get({__MODULE__, :root_uid}, 0)
                end

              unless owner_ok do
                need = if kind == :user, do: "the current user or root", else: "root"
                refuse.("it is owned by uid #{uid}, not by #{need}")
              end

              if size > @max_file, do: refuse.("it is larger than #{@max_file} bytes")

              text =
                case :file.read(fd, @max_file + 1) do
                  {:ok, data} -> data
                  :eof -> ""
                  {:error, reason} -> bad("cannot read the #{what} #{path}: #{:file.format_error(reason)}")
                end

              if byte_size(text) > @max_file, do: refuse.("it is larger than #{@max_file} bytes")
              {text, {path, size, mtime}}
            after
              :file.close(fd)
            end
        end
    end
  end

  # %{row name => {row, value, source}} of one file, or nil when it is missing.
  defp read_file(path, kind, host, port, database, index, os) do
    case open_checked(path, kind, os) do
      :missing ->
        nil

      {text, _key} ->
        what = kind_text(kind)
        unless String.valid?(text), do: bad("cannot parse the #{what} #{path}: the file is not valid UTF-8")
        target = String.downcase("#{host}:#{port}/#{database}")

        {sections, _cur} =
          text
          |> String.split(~r/\r?\n/)
          |> Enum.with_index(1)
          |> Enum.reduce({%{}, nil}, fn {line, no}, {sections, cur} ->
            l = String.trim(line)
            err = fn why -> bad("cannot parse the #{what} #{path}: line #{no}: #{why}") end

            cond do
              l == "" or String.starts_with?(l, "#") or String.starts_with?(l, ";") ->
                {sections, cur}

              String.starts_with?(l, "[") ->
                unless String.ends_with?(l, "]") and byte_size(l) > 2, do: err.("a section header must be [name]")
                name = l |> String.slice(1..-2//1) |> String.trim()
                low = String.downcase(name)
                which = cond do low == "default" -> :default; low == target -> :target; true -> :other end

                case sections do
                  %{^which => {_, first_no}} when which != :other ->
                    # (9.5) two headers that both match the connection
                    err.("the section [#{name}] matches this connection, and so does the section at line #{first_no}")

                  _ ->
                    {if(which == :other, do: sections, else: Map.put(sections, which, {[], no})), which}
                end

              true ->
                case String.split(l, "=", parts: 2) do
                  [k, v] ->
                    k = String.trim(k)
                    if k == "", do: err.("a setting has no name")
                    if cur == nil, do: err.("the setting '#{k}' comes before the first section header")

                    if cur == :other do
                      {sections, cur}
                    else
                      {items, first_no} = sections[cur]
                      {Map.put(sections, cur, {[{k, String.trim(v), no} | items], first_no}), cur}
                    end

                  _ ->
                    err.("the line is not a comment, a [section] or 'name = value'")
                end
            end
          end)

        layer = fn which, label ->
          case sections[which] do
            nil -> %{}
            {items, _} -> one_source(Enum.reverse(items) |> Enum.map(fn {k, v, _} -> {k, v} end), "#{label} of the #{what} #{path}", index)
          end
        end

        # The target section wins over [default], setting by setting (9.2).
        Map.merge(layer.(:default, "section [default]"), layer.(:target, "section [#{host}:#{port}/#{database}]"))
    end
  end

  defp env_layer(env, index) do
    env
    |> Enum.filter(fn {k, _} -> String.starts_with?(k, @prefix) and String.replace_prefix(k, @prefix, "") not in @control_vars end)
    |> Enum.sort()
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      source = "the environment variable #{k}"
      row = lookup(index, String.replace_prefix(k, @prefix, ""), source)
      put_once(acc, row, k, v, source, "the environment")
    end)
  end

  defp option_layer(nil, _index), do: %{}

  defp option_layer(session, index) when is_map(session) or is_list(session) do
    pairs =
      try do
        Enum.map(session, fn {k, v} -> {to_string(k), v} end)
      rescue
        _ -> bad("the connect option session must be a map or a keyword list of name => value")
      end

    one_source(pairs, "the connect option session", index)
  end

  defp option_layer(other, _index),
    do: bad("the connect option session must be a map or a keyword list, not #{inspect(other)}")

  defp one_source(pairs, source, index) do
    Enum.reduce(pairs, %{}, fn {k, v}, acc ->
      row = lookup(index, k, source)
      put_once(acc, row, k, v, source, source)
    end)
  end

  # (9.2) A setting given twice in one source, by name or by alias, is an error.
  defp put_once(acc, row, given, value, source, where) do
    name = row["name"]

    case acc do
      %{^name => {_, _, _, first}} ->
        bad("session setting '#{row["name"]}' is given twice in #{where} (as '#{first}' and '#{given}')")

      _ ->
        Map.put(acc, name, {row, value, source, given})
    end
  end
end
