defmodule SmartWire.LoadResult do
  @moduledoc """
  The result of `SmartWire.load_rows/4` and `SmartWire.load_csv/4`
  (CATALOG-AND-LOAD.md section 7).

  - `table`: the target as `"SCHEMA"."TABLE"`.
  - `sent`: the number of rows that the driver wrote to the load file.
  - `inserted`: the count of the INSERT command tag, never the count sent.
  - `rejected`: `sent - inserted`.
  - `created`: true when the load created the table.
  - `bad_rows`: the rows that the server logged as bad: maps with `:row`
    (the 1-based record of the load), `:line` (the CSV line, or nil),
    `:column`, `:column_type` (the type that the driver loaded, or nil),
    `:type` (the type in the server log) and `:reason` (the full server
    text, which can hold the field). A message or a log line above DEBUG
    never shows `:reason`.
  """
  defstruct [:table, :sent, :inserted, :rejected, :created, bad_rows: []]
end

defmodule SmartWire.LoadError do
  @moduledoc """
  A failed load (CATALOG-AND-LOAD.md section 7).

  `kind` says what failed:

  - `:programming`: a wrong call (a name, a column list, an option). Nothing
    was sent to the server.
  - `:data`: a value that cannot load. The message names the row (and the
    CSV line) and the column.
  - `:not_found`: the table does not exist and `create: :never`.
  - `:bad_rows`: the server refused more rows than `max_errors` allows.
    `bad_rows` names them (with the full server reason), `sentqty` is the
    number of rows sent, and `sqlstate` is "22000".
  - `:server`: another server error. `sqlstate` is the code of that error
    (for example "57014" for a cancel), and `bad_rows` lists the rows that
    the server logged before it.
  - `:operational`: the server did not read the load file, or its answer is
    not an INSERT count.
  - `:rules`: the shipped `bulk-load.json` is damaged or has no rule for a
    case.

  The message never holds a field value (LOG and EXCEPTION PRIVACY): it names
  the row, the line, the column and the error class only.
  """
  defexception [:message, :sqlstate, kind: :programming, bad_rows: [], sent: nil]
end

defmodule SmartWire.Load do
  @moduledoc false
  # Bulk load for NPS: SmartWire.load_rows/4 and SmartWire.load_csv/4
  # (CATALOG-AND-LOAD.md section 7; the Python driver's smartwire/load.py is
  # the reference).
  #
  # Both functions load through ONE external-table statement
  # INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (...) from a
  # private temporary client file, with the driver's own REMOTESOURCE 'odbc'
  # handling, so the load works on NPS 7.2 and NPS 11.2.
  #
  # Every rule is DATA: priv/bulk-load.json, a byte-equal copy of
  # smartwire-drivers/bulk-load.json. The SQL text, the USING options, the
  # type of a new column, the CSV reading of a value, the encoding of a column
  # and the escaping of a value come from the file. The only list in this
  # module is the map from an Elixir value to a kind (value_kind/1).

  require Logger
  alias SmartWire.{Catalog, LoadError, LoadResult}

  @path Path.expand("../../priv/bulk-load.json", __DIR__)
  @external_resource @path
  @text File.read!(@path)
  @supported_version 1

  @doc false
  def shipped_text, do: @text

  # ---------------------------------------------------------------- errors

  defp prog(msg), do: raise(LoadError, message: msg, kind: :programming)
  defp data(msg), do: raise(LoadError, message: msg, kind: :data)
  defp rules_error(msg), do: raise(LoadError, message: "bulk-load.json: " <> msg, kind: :rules)

  # ---------------------------------------------------------------- the file

  @doc false
  # The parsed shipped file, once per VM. A damaged file raises :rules.
  def doc do
    case :persistent_term.get({__MODULE__, :doc}, nil) do
      nil ->
        d = parse(@text)
        :persistent_term.put({__MODULE__, :doc}, d)
        d

      d ->
        d
    end
  end

  @doc false
  def parse(text) do
    d =
      case SmartWire.Json.decode(text) do
        {:ok, d} -> d
        {:error, why} -> rules_error("the file is not valid JSON: #{why}")
      end

    if not is_map(d) or d["version"] != @supported_version,
      do: rules_error("the file version #{inspect(is_map(d) && d["version"])} is not supported (this driver reads version #{@supported_version})")

    for name <- ~w(statements using_options kind_merge type_rules text_rules column_encodings float_text_rules value_refusals target_relation_types value_kinds),
        not is_list(d[name]),
        do: rules_error("#{inspect(name)} must be a list")

    for name <- ~w(escape_rules csv_rules), not is_map(d[name]), do: rules_error("#{inspect(name)} must be an object")
    check_rule_keys(d)
    d
  end

  # RULE KEYS (review of jdbc #1117): every key of csv_rules and escape_rules,
  # and every encoding, form and kind value, is one that this reader
  # implements. Another key or value is an error at load time, never a silent
  # hard-coded behaviour (and never an unknown encoding read as ASCII).
  @csv_keys ~w(encoding strip_bom unquoted_empty quoted_empty record_ends skip_empty_lines conflict_kind about)
  @esc_keys ~w(delimiter escape null_marker record_end escaped_characters refused_characters about proof)
  @encodings ~w(latin9 utf-8 ascii binary)
  @text_kinds ~w(integer decimal float boolean date timestamp time text)
  @stats ~w(min_value max_value precision scale max_chars max_bytes)
  @placeholder ~r/\{([a-z_]+)\}/

  defp check_rule_keys(d) do
    bad = fn what -> rules_error("#{what}; this driver does not implement it") end
    csv = d["csv_rules"]
    for k <- Map.keys(csv), k not in @csv_keys, do: bad.("csv_rules has the key #{inspect(k)}")
    if csv["encoding"] != "utf-8", do: bad.("csv_rules.encoding is #{inspect(csv["encoding"])} (only utf-8 is known)")
    if csv["unquoted_empty"] != "null", do: bad.("csv_rules.unquoted_empty is #{inspect(csv["unquoted_empty"])} (only null is known)")

    if csv["quoted_empty"] != "empty_string",
      do: bad.("csv_rules.quoted_empty is #{inspect(csv["quoted_empty"])} (only empty_string is known)")

    if not is_boolean(csv["strip_bom"]), do: bad.("csv_rules.strip_bom is not true or false")
    if not is_boolean(csv["skip_empty_lines"]), do: bad.("csv_rules.skip_empty_lines is not true or false")

    if not (is_list(csv["record_ends"]) and Enum.sort(csv["record_ends"]) == Enum.sort(["\r\n", "\n", "\r"])),
      do: bad.("csv_rules.record_ends is not [CR LF, LF, CR] (the only record ends that the reader knows)")

    kinds = for r <- d["value_kinds"], is_map(r), do: r["kind"]
    if csv["conflict_kind"] not in kinds, do: bad.("csv_rules.conflict_kind is #{inspect(csv["conflict_kind"])}, not a value kind")

    esc = d["escape_rules"]
    for k <- Map.keys(esc), k not in @esc_keys, do: bad.("escape_rules has the key #{inspect(k)}")

    for k <- ~w(delimiter escape null_marker record_end) do
      v = esc[k]
      if not (is_binary(v) and v != "" and ascii?(v)), do: bad.("escape_rules.#{k} is not an ASCII text")
    end

    if byte_size(esc["escape"]) != 1, do: bad.("escape_rules.escape is not one character")

    for k <- ~w(escaped_characters refused_characters) do
      v = esc[k]

      if not (is_list(v) and Enum.all?(v, &(is_binary(&1) and String.length(&1) == 1))),
        do: bad.("escape_rules.#{k} is not a list of single characters")
    end

    for c <- esc["escaped_characters"], not ascii?(c), do: bad.("escape_rules.escaped_characters holds a character that is not ASCII")

    # RULE KEYS AND is_active: only an active row must name a value that this
    # reader implements; a row that is switched off may name a value for a
    # later driver (team rule: keep unused rows, switched off).
    on = fn section -> Enum.filter(d[section], &(&1["is_active"] == true)) end

    for r <- on.("column_encodings"), r["encoding"] not in @encodings,
        do: bad.("column_encodings has the encoding #{inspect(r["encoding"])} (known: #{Enum.join(@encodings, ", ")})")

    for r <- on.("float_text_rules"), r["form"] not in ["positional", "shortest"],
        do: bad.("float_text_rules has the form #{inspect(r["form"])} (known: positional, shortest)")

    for r <- on.("text_rules"), r["kind"] not in @text_kinds,
        do: bad.("text_rules has the kind #{inspect(r["kind"])}, which cannot come from CSV text")

    for r <- on.("value_refusals"), not is_boolean(r["ignore_case"]), do: bad.("value_refusals.ignore_case is not true or false")

    # RULE KEYS DETAIL (ruby #1121 review): (a) a limit names a known stat
    # and has only the keys stat, min and max; (b) a template names only
    # known stats (an unknown placeholder would render as "" and send
    # NUMERIC(,0)); (c) a USING value names only {maxerrors} or {logdir}.
    # All three are refused when the file is read, never at load time.
    for r <- on.("type_rules"), lim <- List.wrap(r["limits"]),
        not (is_map(lim) and lim["stat"] in @stats and Enum.all?(Map.keys(lim), &(&1 in ~w(stat min max)))),
        do: bad.("type_rules has the limit #{inspect(lim)} (known stats: #{Enum.join(@stats, ", ")}; keys stat, min, max)")

    for r <- on.("type_rules"), [_, name] <- Regex.scan(@placeholder, to_string(r["template"])), name not in @stats,
        do: bad.("type_rules has the template placeholder {#{name}}")

    for r <- on.("using_options"), [_, name] <- Regex.scan(@placeholder, to_string(r["value"])), name not in ~w(maxerrors logdir),
        do: bad.("using_options has the placeholder {#{name}} (known: {maxerrors}, {logdir})")
    if d["null_kind"] not in kinds, do: bad.("null_kind is #{inspect(d["null_kind"])}, not a value kind")
    :ok
  end

  defp ascii?(t), do: is_binary(t) and :binary.bin_to_list(t) |> Enum.all?(&(&1 < 128))

  # A bound compares on as many numbers as it has: max_nps "7.2" holds
  # 7.2.1.11. A row with no bounds holds every version.
  defp in_range?(row, version) do
    lo = row["min_nps"]
    hi = row["max_nps"]

    (lo == nil or (b = Catalog.parse_version(lo); Enum.take(version, length(b)) >= b)) and
      (hi == nil or (b = Catalog.parse_version(hi); Enum.take(version, length(b)) <= b))
  end

  @doc false
  # The active rows in the version range, in rule_order.
  def active(rows, version),
    do: rows |> Enum.sort_by(& &1["rule_order"]) |> Enum.filter(&(&1["is_active"] == true and in_range?(&1, version)))


  defp fill(template, values, what) do
    Regex.replace(@placeholder, template, fn _, k ->
      case Map.fetch(values, k) do
        {:ok, v} -> v
        :error -> rules_error("#{what}: unknown placeholder {#{k}}")
      end
    end)
  end

  defp statement(d, key, version, values) do
    case Enum.find(active(d["statements"], version), &(&1["key"] == key)) do
      nil -> rules_error("no active statement #{inspect(key)} for NPS #{Enum.join(version, ".")}")
      row -> fill(row["sql"], values, "statement #{inspect(key)}")
    end
  end

  # A pattern of the file matches the START of the text (the Python
  # re.match rule); full_match?/2 the WHOLE text. '.' matches every
  # character, and '$' does not match before a final newline.
  defp start_re(pattern, flags \\ ""), do: Regex.compile!("\\A(?:" <> pattern <> ")", "su" <> flags)
  defp full_re(pattern, flags \\ ""), do: Regex.compile!("\\A(?:" <> pattern <> ")\\z", "su" <> flags)

  defp first_match(d, section, version, field, text) do
    Enum.find(active(d[section], version), &Regex.match?(start_re(&1[field]), text)) ||
      rules_error("no active #{section} row for #{inspect(text)}")
  end

  # ---------------------------------------------------------------- names

  defp check_name(what, name) do
    if not (is_binary(name) and name != "" and String.valid?(name) and not String.contains?(name, <<0>>)),
      do: prog("#{what} must be a non-empty UTF-8 name with no NUL character (got #{inspect(name)})")

    name
  end

  @doc false
  # The load uses the catalog fold (Catalog.fold_name/3) as its ONLY parser
  # of a name (contract 7.2 rule 5, review of PR #1118). It refuses four
  # inputs BEFORE the fold and before any statement: an empty quoted name
  # (""), a plain name with a double quote inside (a"b), a quoted name that
  # is not complete (a lone quote), and a plain name with a '.' (sales.orders:
  # the caller must quote it or give the schema; else the load would create
  # a table named SALES.ORDERS). A quoted "a.b" stays allowed. The trim is the
  # one of the fold (NAME TRIM).
  def check_load_name(what, name) do
    check_name(what, name)
    t = Catalog.trim_name(name)

    cond do
      t == "" ->
        prog("#{what} #{inspect(name)} must be a non-empty name, not only blanks")

      String.starts_with?(t, "\"") ->
        inner = if byte_size(t) >= 2 and String.ends_with?(t, "\""), do: binary_part(t, 1, byte_size(t) - 2)

        if inner == nil or String.contains?(String.replace(inner, "\"\"", ""), "\""),
          do: prog("#{what} #{inspect(name)}: a quoted name must start and end with a double quote, with \"\" for a double quote inside")

        if inner == "", do: prog("#{what} #{inspect(name)}: a quoted name must not be empty")

      String.contains?(t, "\"") ->
        prog("#{what} #{inspect(name)}: a plain name must not hold a double quote; write the name in double quotes, with \"\" for a double quote inside")

      String.contains?(t, ".") ->
        prog("#{what} #{inspect(name)}: a plain name must not hold a '.'; give the schema in the schema option, or write the name in double quotes")

      true ->
        :ok
    end

    name
  end

  defp resolve_name(what, name, fold), do: fold.(check_load_name(what, name))

  defp ident(name), do: "\"" <> String.replace(name, "\"", "\"\"") <> "\""
  defp literal(text), do: "'" <> String.replace(text, "'", "''") <> "'"

  # A column type that a caller gives goes into the SQL text: words, and an
  # optional (n) or (n,m). Nothing else.
  @sql_type ~r/\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\z/

  # nil, or [{name, TYPE or nil}] from names and {name, type} pairs.
  defp parse_columns(nil), do: nil

  defp parse_columns(cols) when is_list(cols) and cols != [] do
    {out, _} =
      Enum.reduce(cols, {[], MapSet.new()}, fn item, {acc, seen} ->
        {name, type} =
          case item do
            n when is_binary(n) -> {n, nil}
            {n, t} when is_binary(n) and (is_binary(t) or is_nil(t)) -> {n, t}
            other -> prog("columns: #{inspect(other)} is not a name or a {name, type} pair")
          end

        check_name("a column name", name)

        type =
          if type do
            t = type |> String.split() |> Enum.join(" ")

            if not Regex.match?(@sql_type, t),
              do: prog("columns: #{inspect(type)} is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)")

            String.upcase(t)
          end

        if MapSet.member?(seen, name), do: prog("columns: #{inspect(name)} is given twice")
        {[{name, type} | acc], MapSet.put(seen, name)}
      end)

    Enum.reverse(out)
  end

  defp parse_columns(_), do: prog("columns must be a non-empty list of names or {name, type} pairs")

  # ---------------------------------------------------------------- value kinds

  @doc false
  # The kind of an Elixir value (bulk-load.json value_kinds), or nil for nil.
  # The only list of types in this module. A binary that is valid UTF-8 is
  # text; another binary is bytes.
  def value_kind(nil), do: nil
  def value_kind(v) when is_boolean(v), do: "boolean"
  def value_kind(v) when is_integer(v), do: "integer"
  def value_kind(v) when is_float(v), do: "float"
  def value_kind(v) when is_struct(v, Decimal), do: "decimal"
  def value_kind(v) when is_struct(v, NaiveDateTime), do: "timestamp"
  def value_kind(v) when is_struct(v, DateTime), do: "timestamp"
  def value_kind(v) when is_struct(v, Date), do: "date"
  def value_kind(v) when is_struct(v, Time), do: "time"
  def value_kind(v) when is_binary(v), do: if(String.valid?(v), do: "text", else: "bytes")

  def value_kind(v),
    do: prog("a value of type #{type_name(v)} cannot load; give an integer, a float, a Decimal, a boolean, a Date, a NaiveDateTime, a Time, a string or a binary")

  defp type_name(v) when is_struct(v), do: inspect(v.__struct__)
  defp type_name(v) when is_atom(v), do: "atom"
  defp type_name(v) when is_list(v), do: "list"
  defp type_name(v) when is_tuple(v), do: "tuple"
  defp type_name(v) when is_map(v), do: "map"
  defp type_name(_), do: "other"

  # The text form of an Elixir value (bulk-load.json value_kinds), as
  # {:text, t} or {:bytes, b}. {:error, why} says why a value cannot load.
  defp value_text(v, "boolean", _), do: {:text, if(v, do: "1", else: "0")}
  defp value_text(v, "integer", _), do: {:text, Integer.to_string(v)}

  defp value_text(%{coef: coef} = v, "decimal", _) do
    if is_integer(coef), do: {:text, decimal_text(v)}, else: {:error, "a NaN or infinite Decimal cannot load"}
  end

  defp value_text(v, "float", "positional"), do: {:text, positional(:erlang.float_to_binary(v, [:short]))}
  defp value_text(v, "float", _), do: {:text, :erlang.float_to_binary(v, [:short])}

  defp value_text(%DateTime{}, "timestamp", _),
    do: {:error, "a DateTime has a time zone, and NPS TIMESTAMP has none; give a NaiveDateTime"}

  defp value_text(v, "timestamp", _), do: {:text, NaiveDateTime.to_string(v)}
  defp value_text(v, "date", _), do: {:text, Date.to_string(v)}
  defp value_text(v, "time", _), do: {:text, Time.to_string(v)}
  defp value_text(v, "bytes", _), do: {:bytes, v}
  defp value_text(v, "text", _), do: {:text, v}

  # A Decimal (sign, coef, exp) as positional digits. The Decimal library is
  # an optional dependency, so this module reads the struct fields itself.
  defp decimal_text(%{sign: sign, coef: coef, exp: exp}) do
    digits = Integer.to_string(coef)
    body = shift_point(digits, String.length(digits) + exp)
    if sign < 0 and coef != 0, do: "-" <> body, else: body
  end

  # The shortest float text ("1.5e-7", "1.0e20", "0.1") in positional form
  # (no exponent) for a NUMERIC column, as Python format(Decimal(repr(f)), "f").
  @doc false
  def positional(short) do
    {sign, t} = if String.starts_with?(short, "-"), do: {"-", binary_part(short, 1, byte_size(short) - 1)}, else: {"", short}
    {mant, exp} = case String.split(t, "e") do
      [m, e] -> {m, String.to_integer(e)}
      [m] -> {m, 0}
    end

    {int, frac} = case String.split(mant, ".") do
      [i, f] -> {i, f}
      [i] -> {i, ""}
    end

    sign <> shift_point(int <> frac, String.length(int) + exp)
  end

  # digits with the point after `point` digits (it may be outside them).
  defp shift_point(digits, point) do
    n = String.length(digits)

    out =
      cond do
        point <= 0 -> "0." <> String.duplicate("0", -point) <> digits
        point >= n -> digits <> String.duplicate("0", point - n)
        true -> String.slice(digits, 0, point) <> "." <> String.slice(digits, point, n - point)
      end

    # No leading zeros in the whole part ("0.5" keeps its one zero).
    case String.split(out, ".", parts: 2) do
      [w, f] -> (String.trim_leading(w, "0") |> zero_if_empty()) <> "." <> f
      [w] -> String.trim_leading(w, "0") |> zero_if_empty()
    end
  end

  defp zero_if_empty(""), do: "0"
  defp zero_if_empty(t), do: t

  # CSV: after a text_rules pattern matches, the value must also convert to
  # its kind; else the next rule is tried ("2024-13-45" is text).
  defp text_check("integer", _t), do: true
  defp text_check("decimal", _t), do: true
  defp text_check("float", _t), do: true
  defp text_check("boolean", t), do: t in ["1", "0"]
  defp text_check("date", t), do: match?({:ok, _}, Date.from_iso8601(t))
  defp text_check("timestamp", t), do: match?({:ok, _}, NaiveDateTime.from_iso8601(t))
  defp text_check("time", t), do: match?({:ok, _}, Time.from_iso8601(t))
  defp text_check("text", _t), do: true

  defp text_rules(d, version) do
    for r <- active(d["text_rules"], version), do: {full_re(r["pattern"]), r["kind"]}
  end

  defp text_kind(rules, text) do
    Enum.find_value(rules, fn {re, kind} -> Regex.match?(re, text) and text_check(kind, text) and kind end) ||
      rules_error("text_rules: no rule reads a CSV value")
  end

  # ---------------------------------------------------------------- columns

  # One loaded column: its name, its SQL type, how its values are written,
  # and (for a new column) the statistics of its values.
  defp new_col(name, type),
    do: %{name: name, key: name, sql_type: type, kinds: MapSet.new(), min_value: nil, max_value: nil, int_digits: 0,
          scale: 0, max_chars: 0, max_bytes: 0, encoding: nil, float_form: nil, refusals: []}

  # Collect the kind and the statistics of one value (pass 1). csv_text: in
  # load_csv a conflict of kinds makes the column text, so the length of
  # every value counts.
  defp observe(col, kind, value, csv_text) do
    col = %{col | kinds: MapSet.put(col.kinds, kind)}
    col = if csv_text, do: %{col | max_chars: max(col.max_chars, String.length(csv_text))}, else: col

    case kind do
      "integer" ->
        v = if is_integer(value), do: value, else: String.to_integer(String.trim_leading(value, "+"))
        %{col | min_value: min2(col.min_value, v), max_value: max2(col.max_value, v),
                int_digits: max(col.int_digits, byte_size(Integer.to_string(abs(v))))}

      "decimal" ->
        t = if is_binary(value), do: value, else: decimal_text(value)
        t = String.trim_leading(t, "-") |> String.trim_leading("+")
        {whole, frac} = case String.split(t, ".", parts: 2) do
          [w, f] -> {w, f}
          [w] -> {w, ""}
        end

        %{col | int_digits: max(col.int_digits, byte_size(String.trim_leading(whole, "0"))), scale: max(col.scale, byte_size(frac))}

      "text" ->
        %{col | max_chars: max(col.max_chars, String.length(value))}

      "bytes" ->
        %{col | max_bytes: max(col.max_bytes, byte_size(value))}

      _ ->
        col
    end
  end

  defp min2(nil, v), do: v
  defp min2(a, v), do: min(a, v)
  defp max2(nil, v), do: v
  defp max2(a, v), do: max(a, v)

  defp stats(col),
    do: %{"min_value" => col.min_value, "max_value" => col.max_value, "precision" => max(1, col.int_digits + col.scale),
          "scale" => col.scale, "max_chars" => max(1, col.max_chars), "max_bytes" => max(1, col.max_bytes)}

  defp merge_kind(d, version, col, conflict_kind, label) do
    case Enum.sort(MapSet.to_list(col.kinds)) do
      [] ->
        d["null_kind"]

      [k | rest] ->
        Enum.reduce(rest, k, fn other, kind ->
          row = Enum.find(active(d["kind_merge"], version), &(MapSet.new(&1["kinds"]) == MapSet.new([kind, other])))

          cond do
            row != nil -> row["result"]
            conflict_kind == nil -> prog("#{label}: column #{col.name} holds #{kind} and #{other} values; give its type in columns")
            true -> throw({:conflict, conflict_kind})
          end
        end)
    end
  catch
    {:conflict, k} -> k
  end

  defp type_for(d, version, col, kind, label) do
    st = stats(col)

    row =
      Enum.find(active(d["type_rules"], version), fn r ->
        r["kind"] == kind and
          Enum.all?(r["limits"], fn lim ->
            v = st[lim["stat"]]
            v != nil and (lim["min"] == nil or v >= lim["min"]) and (lim["max"] == nil or v <= lim["max"])
          end)
      end)

    if row == nil do
      # TYPE-RULE MESSAGE (node #1114 and dotnet #1122 reviews): min_value and
      # max_value are field values, so the message shows only the size
      # statistics.
      shown =
        st
        |> Map.take(["precision", "scale", "max_chars", "max_bytes"])
        |> Enum.sort()
        |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)

      raise LoadError, kind: :rules,
        message: "#{label}: no type rule of bulk-load.json fits the #{kind} values of column #{col.name} (#{shown}); give its type in columns"
    end

    Regex.replace(@placeholder, row["template"], fn _, k -> to_string(st[k]) end)
  end

  # The write rules of the column type (column_encodings, float_text_rules,
  # value_refusals).
  defp bind_rules(col, d, version) do
    t = String.upcase(col.sql_type)

    refusals =
      for r <- active(d["value_refusals"], version), Regex.match?(start_re(r["format_type_pattern"]), t),
          do: {full_re(r["text_pattern"], if(r["ignore_case"], do: "i", else: "")), r["reason"]}

    %{col | encoding: first_match(d, "column_encodings", version, "format_type_pattern", t)["encoding"],
            float_form: first_match(d, "float_text_rules", version, "format_type_pattern", t)["form"],
            refusals: refusals}
  end

  # ---------------------------------------------------------------- the writer

  # Escapes and encodes the fields of one record (escape_rules).
  defp writer(rules) do
    %{null: rules["null_marker"], delim: rules["delimiter"], end: rules["record_end"], escape: rules["escape"],
      escaped: rules["escaped_characters"], refused: rules["refused_characters"]}
  end

  # The bytes of one field: value is nil, {:text, t} or {:bytes, b}.
  # {:error, why} says why the value cannot load. The why text never holds
  # the value (EXCEPTION PRIVACY).
  defp field(_w, _col, nil), do: {:ok, nil}

  defp field(w, %{encoding: "binary"} = col, value) do
    case value do
      {:bytes, b} ->
        case Enum.find(w.refused, &String.contains?(b, &1)) do
          nil -> {:ok, escape(w, b)}
          c -> {:error, "the byte 0x#{Base.encode16(c)} at byte position #{byte_pos(b, c)} cannot load (the server refuses it)"}
        end

      {:text, _} ->
        {:error, "the column type #{col.sql_type} takes bytes, not text"}
    end
  end

  defp field(_w, col, {:bytes, _}), do: {:error, "bytes (not UTF-8 text) cannot load into the column type #{col.sql_type}"}

  defp field(w, col, {:text, t}) do
    cond do
      c = Enum.find(w.refused, &String.contains?(t, &1)) ->
        cp = c |> String.to_charlist() |> hd()
        {:error, "the character U+#{hex4(cp)} at position #{char_pos(t, cp)} cannot load (the server refuses it)"}

      r = Enum.find(col.refusals, fn {re, _} -> Regex.match?(re, t) end) ->
        {:error, "the value cannot load into #{col.sql_type}: #{elem(r, 1)}"}

      true ->
        # The check runs on the escaped text; the position is that of the
        # caller's value (contract 7.5 rule 8: code point and position, never
        # the value itself).
        case encode(col, escape(w, t)) do
          {:error, {cp, msg}} -> {:error, "#{msg} at position #{char_pos(t, cp)}"}
          ok -> ok
        end
    end
  end

  # The 1-based character position of the first code point cp in t.
  defp char_pos(t, cp), do: Enum.find_index(String.to_charlist(t), &(&1 == cp)) + 1

  # The 1-based byte position of the first sub in b.
  defp byte_pos(b, sub), do: elem(:binary.match(b, sub), 0) + 1

  # The escape character before each escaped character, in one pass.
  defp escape(w, t), do: String.replace(t, w.escaped, &(w.escape <> &1))

  defp encode(%{encoding: "utf-8"}, t), do: {:ok, t}

  defp encode(%{encoding: "ascii"} = col, t) do
    case Enum.find(String.to_charlist(t), &(&1 > 127)) do
      nil -> {:ok, t}
      c -> {:error, {c, "the column type #{col.sql_type} takes ASCII only, and cannot hold the character U+#{hex4(c)}"}}
    end
  end

  # Never replace a character: the caller must see the value.
  defp encode(%{encoding: "latin9"}, t) do
    case latin9(String.to_charlist(t), []) do
      {:ok, b} -> {:ok, b}
      {:error, c} -> {:error, {c, "LATIN9 cannot hold the character U+#{hex4(c)}"}}
    end
  end

  defp hex4(c), do: c |> Integer.to_string(16) |> String.pad_leading(4, "0")

  # ISO-8859-15: Latin-1 with eight positions changed.
  @latin9_special %{0x20AC => 0xA4, 0x0160 => 0xA6, 0x0161 => 0xA8, 0x017D => 0xB4, 0x017E => 0xB8,
                    0x0152 => 0xBC, 0x0153 => 0xBD, 0x0178 => 0xBE}
  @latin9_moved [0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC, 0xBD, 0xBE]

  @doc false
  def latin9([], acc), do: {:ok, acc |> Enum.reverse() |> :binary.list_to_bin()}

  def latin9([c | rest], acc) do
    cond do
      c < 0x100 and c not in @latin9_moved -> latin9(rest, [c | acc])
      b = @latin9_special[c] -> latin9(rest, [b | acc])
      true -> {:error, c}
    end
  end

  # ---------------------------------------------------------------- common checks

  defp check_common(table, opts, label) do
    allowed = if label == "load_csv", do: [:columns, :schema, :create, :max_errors, :header, :delimiter, :quote],
                                     else: [:columns, :schema, :create, :max_errors]

    if not Keyword.keyword?(opts), do: prog("#{label}: the options must be a keyword list")

    case Keyword.keys(opts) -- allowed do
      [] -> :ok
      unknown -> prog("#{label}: unknown option #{Enum.map_join(unknown, ", ", &inspect/1)} (known: #{Enum.map_join(allowed, ", ", &inspect/1)})")
    end

    check_name("table", table)
    schema = Keyword.get(opts, :schema)
    if schema != nil, do: check_name("schema", schema)

    create =
      case Keyword.get(opts, :create, :if_missing) do
        c when c in [:if_missing, "if_missing"] -> :if_missing
        c when c in [:never, "never"] -> :never
        other -> prog("create must be :if_missing or :never (got #{inspect(other)})")
      end

    max_errors = Keyword.get(opts, :max_errors, 0)
    if not (is_integer(max_errors) and max_errors >= 0), do: prog("max_errors must be an integer of 0 or more (got #{inspect(max_errors)})")
    {schema, create, max_errors}
  end

  # ---------------------------------------------------------------- the load

  # (schema, [{name, FORMAT_TYPE}] or nil when the table does not exist). The
  # columns come from the catalog 'columns' query, with the names as NPS
  # stores them (no second fold).
  defp target(conn, d, version, table, schema) do
    schema =
      if schema == nil do
        case SmartWire.query_struct(conn, statement(d, "current_schema", version, %{})) do
          {:ok, results} ->
            case List.last(results) do
              %{rows: [[s | _] | _]} when is_binary(s) and s != "" -> s
              other -> raise LoadError, kind: :operational, message: "load: the server gave no current schema (#{inspect(other && other.rows)})"
            end

          {:error, e} ->
            raise LoadError, kind: :server, sqlstate: e.sqlstate, message: "load: the current schema query failed: #{e.message}"
        end
      else
        schema
      end

    row = Catalog.query_row("columns", version)
    {sql, cols} = Catalog.build(row, %{"schema" => schema, "relation" => table})

    rows =
      case SmartWire.query_struct(conn, sql) do
        {:ok, results} -> List.last(results).rows
        {:error, e} -> raise LoadError, kind: :server, sqlstate: e.sqlstate, message: "load: the catalog query of the columns failed: #{e.message}"
      end

    maps =
      for r <- rows do
        if length(r) != length(cols), do: raise(LoadError, kind: :operational, message: "load: the columns query gave #{length(r)} columns, not #{length(cols)}")
        Map.new(Enum.zip(cols, r))
      end

    case maps do
      [] ->
        {schema, nil}

      [first | _] ->
        if first["relation_type"] not in d["target_relation_types"],
          do: prog("load: #{schema}.#{table} is a #{first["relation_type"]}, not a table")

        {schema, for(m <- maps, do: {m["attname"], String.upcase(m["format_type"])})}
    end
  end

  # The column list in load order. names is nil when only the table or the
  # columns option can give them.
  defp plan(label, names, given, existing, schema, table) do
    given_types = if given, do: Map.new(given), else: %{}
    names = if given, do: Enum.map(given, &elem(&1, 0)), else: names

    # Review of PR #1110 (N3): two names that are one column never reach the
    # server. Same check for a new and an existing table, and before any
    # temporary file exists.
    Enum.reduce(names || [], MapSet.new(), fn n, seen ->
      if MapSet.member?(seen, n), do: prog("#{label}: the column #{inspect(n)} is given twice")
      MapSet.put(seen, n)
    end)

    cond do
      existing != nil ->
        by_name = Map.new(existing)
        names = names || Enum.map(existing, &elem(&1, 0))

        for n <- names do
          case Map.fetch(by_name, n) do
            {:ok, type} ->
              # The type of the table decides, also when columns gives one.
              new_col(n, type)

            :error ->
              prog("#{label}: #{schema}.#{table} has no column #{inspect(n)} (a plain name folds to the case of the server; " <>
                     "the columns are #{Enum.map_join(existing, ", ", &elem(&1, 0))})")
          end
        end

      names == nil ->
        prog("#{label}: #{schema}.#{table} does not exist, and the rows give no column names: pass columns")

      true ->
        for n <- names, do: new_col(n, Map.get(given_types, n))
    end
  end

  # The bad rows that the server logged in the .nzlog text of the load
  # ("Found bad records"): row is the 1-based record of the file.
  @bad_re ~r/^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$/u

  defp bad_rows(log, cols, line_map) do
    ncols = length(cols)
    names = List.to_tuple(Enum.map(cols, & &1.name))
    types = List.to_tuple(Enum.map(cols, & &1.sql_type))

    log
    |> String.split(["\r\n", "\n"])
    |> Enum.flat_map(fn line ->
      # The server log is UTF-8; a byte that is not reads as LATIN-1, never
      # as an error (a log problem is never an error, #513).
      line = if String.valid?(line), do: line, else: :unicode.characters_to_binary(line, :latin1)

      case Regex.run(@bad_re, line) do
        [_, row, colno, type, reason] ->
          row = String.to_integer(row)
          colno = String.to_integer(colno)

          [%{row: row, line: line_of(line_map, row),
             column: if(colno > 0 and colno <= ncols, do: elem(names, colno - 1), else: colno),
             column_type: if(colno > 0 and colno <= ncols, do: elem(types, colno - 1)),
             type: String.trim(type), reason: String.trim(reason)}]

        nil ->
          []
      end
    end)
  end

  # The bad rows for a WARNING or an error message: row, CSV line, column
  # and the driver's own column type, then the fixed text "refused by the
  # server". No part of the server reason: even the text before the quoted
  # field can hold a value ('Bad numeric value Smith in column 3'; SERVER
  # REASON CLASS v2, julia review). The full reason stays in bad_rows and
  # in the DEBUG line.
  @doc false
  def describe_bad(bad) do
    shown =
      bad
      |> Enum.take(10)
      |> Enum.map_join("; ", fn b ->
        type = Map.get(b, :column_type)
        "row #{b.row}#{if b.line, do: " line #{b.line}", else: ""} (column #{b.column}#{if type, do: ", " <> type, else: ""}): refused by the server"
      end)

    if length(bad) > 10, do: shown <> "; and #{length(bad) - 10} more", else: shown
  end

  # Where the rows of a failed load are. In a transaction of the caller the
  # INSERT ran in it (review of PR #1110, N4): the text says so and names
  # ROLLBACK, never "nothing is loaded".
  defp kept(true), do: "; the load is rolled back"
  defp kept(false), do: "; the INSERT ran in your open transaction: send ROLLBACK"

  @doc false
  # The private work directory of a load: a new directory with mode 0700
  # (Unix), inside the real local_data_dir when it is set, so that the
  # containment checks of the driver pass unchanged. 128 random bits: no
  # other process can guess the name first. The path has no Windows verbatim
  # prefix (it goes into SQL).
  def make_work_dir(local_data_dir, label) do
    base =
      if local_data_dir in [nil, ""] do
        System.tmp_dir() || raise(LoadError, kind: :operational, message: "#{label}: cannot create the temporary directory: no writable temporary directory")
      else
        local_data_dir
      end

    root =
      case SmartWire.real_dir(base) do
        {:ok, r} -> r
        {:error, why} -> raise LoadError, kind: :operational, message: "#{label}: cannot create the temporary directory: #{inspect(base)}: #{:file.format_error(why)}"
      end

    Enum.reduce_while(1..8, nil, fn _, _ ->
      dir = Path.join(root, "smartwire-load-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))

      case File.mkdir(dir) do
        :ok ->
          unix? = match?({:unix, _}, :os.type())
          if unix?, do: :ok = File.chmod(dir, 0o700)

          case {File.lstat(dir), File.ls(dir)} do
            {{:ok, %{type: :directory}}, {:ok, []}} -> {:halt, dir}
            _ -> raise LoadError, kind: :operational, message: "#{label}: the new directory #{inspect(dir)} is a link or is not empty"
          end

        {:error, :eexist} ->
          {:cont, nil}

        {:error, why} ->
          raise LoadError, kind: :operational, message: "#{label}: cannot create the temporary directory in #{inspect(root)}: #{:file.format_error(why)}"
      end
    end) || raise(LoadError, kind: :operational, message: "#{label}: no free temporary directory name after 8 tries")
  end

  # The data file: a NEW file (O_EXCL: never an existing file or a link),
  # mode 0600 on Unix before any byte is written.
  @write_hash {__MODULE__, :write_hash}

  # One record into the data file, counted into the size and SHA-256 of what
  # the load wrote. A failed write is an error, never a short file.
  defp put_record(io, iodata) do
    bin = IO.iodata_to_binary(iodata)

    case IO.binwrite(io, bin) do
      :ok -> :ok
      {:error, why} -> raise LoadError, kind: :operational, message: "load: cannot write the data file: #{:file.format_error(why)}"
    end

    {n, ctx} = Process.get(@write_hash)
    Process.put(@write_hash, {n + byte_size(bin), :crypto.hash_update(ctx, bin)})
  end

  defp open_data_file(path, label) do
    case File.open(path, [:write, :exclusive, :binary, {:delayed_write, 65_536, 2_000}]) do
      {:ok, f} ->
        if match?({:unix, _}, :os.type()), do: :ok = File.chmod(path, 0o600)
        f

      {:error, why} ->
        raise LoadError, kind: :operational, message: "#{label}: cannot create the data file: #{:file.format_error(why)}"
    end
  end

  defp remove_work_dir(dir, label) do
    hook = Process.get({__MODULE__, :test_rm_rf}, &File.rm_rf/1)

    case hook.(dir) do
      {:ok, _} -> :ok
      {:error, why, file} -> Logger.warning("smartwire: #{label}: cannot remove the temporary directory #{inspect(dir)} (#{inspect(file)}: #{:file.format_error(why)})")
    end
  end

  # The common load. pass1.(cols) collects the statistics of every value
  # and returns {cols, rows seen}; pass2.(cols, writer, io) writes the
  # records and returns {sent, line map or nil}.
  defp load(conn, label, table, schema, create, max_errors, given, names, pass1, pass2, conflict_kind) do
    # The four load refusals of a name come before any I/O: a refused name
    # sends no statement, also on a new connection.
    check_load_name("table", table)
    if schema, do: check_load_name("schema", schema)
    for n <- (if given, do: Enum.map(given, &elem(&1, 0)), else: names || []), do: check_load_name("a column name", n)
    d = doc()
    version = Catalog.server_version(conn)
    # Owner rule (review of PR #1110): names follow the SQL identifier rules,
    # through the ONE fold of the catalog. Every name is resolved before any
    # statement of the load; a broken identifier_case is the catalog error.
    ident_case = Catalog.identifier_case(conn)
    cdoc = Catalog.doc()
    fold = fn n -> Catalog.fold_name(cdoc, ident_case, n) end
    table = resolve_name("table", table, fold)
    schema = if schema, do: resolve_name("schema", schema, fold)

    {given, names, given_by} =
      cond do
        given ->
          {g, by} = resolve_columns(label, Enum.map(given, &elem(&1, 0)), fold)
          {Enum.zip(g, Enum.map(given, &elem(&1, 1))), nil, by}

        names ->
          {n, by} = resolve_columns(label, names, fold)
          {nil, n, by}

        true ->
          {nil, nil, %{}}
      end

    {schema, existing} = target(conn, d, version, table, schema)

    if existing == nil and create == :never,
      do: raise(LoadError, kind: :not_found, message: "#{label}: the table #{schema}.#{table} does not exist and create is :never")

    cols = plan(label, names, given, existing, schema, table) |> Enum.map(&%{&1 | key: Map.get(given_by, &1.name, &1.name)})
    qualified = ident(schema) <> "." <> ident(table)

    {cols, create_sql} =
      if existing == nil do
        cols =
          if Enum.any?(cols, &(&1.sql_type == nil)) do
            # Every value of the file or of the rows, never a sample.
            {cols, seen} = pass1.(cols)

            for c <- cols, c.sql_type == nil, seen == 0 do
              # Review of PR #1110 (N5): with no row no rule can choose the type.
              prog("#{label}: the load has no row, so column #{c.name} has no value to take its type from; give its type in columns, " <>
                     "for example {#{inspect(c.name)}, \"INTEGER\"}")
            end

            for c <- cols do
              if c.sql_type, do: c, else: %{c | sql_type: type_for(d, version, c, merge_kind(d, version, c, conflict_kind, label), label)}
            end
          else
            cols
          end

        {cols, statement(d, "create_table", version, %{"table" => qualified, "columns" => Enum.map_join(cols, ", ", &(ident(&1.name) <> " " <> &1.sql_type))})}
      else
        {cols, nil}
      end

    cols = Enum.map(cols, &bind_rules(&1, d, version))
    w = writer(d["escape_rules"])
    work = make_work_dir(conn.local_data_dir, label)

    try do
      data = Path.join(work, "rows.txt")
      io = open_data_file(data, label)

      # WINDOWS INODE 0: the size and SHA-256 of the bytes written; the
      # driver checks the bytes that it sends to the server against them.
      Process.put(@write_hash, {0, :crypto.hash_init(:sha256)})

      {sent, line_map} =
        try do
          pass2.(cols, w, io)
        after
          File.close(io)
        end

      {size, ctx} = Process.delete(@write_hash)
      expect = {size, :crypto.hash_final(ctx)}
      execute(conn, d, version, label, qualified, cols, create_sql, {data, expect}, work, sent, max_errors, line_map)
    after
      remove_work_dir(work, label)
    end
  end

  # Resolve the given names; two names that resolve to one name are an error
  # (the load never drops or picks one of them).
  defp resolve_columns(label, names, fold) do
    Enum.map_reduce(names, %{}, fn n, by ->
      r = resolve_name("a column name", n, fold)

      case Map.fetch(by, r) do
        {:ok, other} when other != n -> prog("#{label}: the column names #{inspect(other)} and #{inspect(n)} are the same name #{ident(r)}")
        _ -> {r, Map.put(by, r, n)}
      end
    end)
  end

  @tag_re ~r/\AINSERT [0-9]+ ([0-9]+)\z/

  defp execute(conn, d, version, label, qualified, cols, create_sql, {data, _} = data_expect, work, sent, max_errors, line_map) do
    options =
      d["using_options"]
      |> active(version)
      |> Enum.uniq_by(& &1["option"])
      |> Enum.map_join(" ", fn r ->
        # NPS fails the statement when the bad rows REACH MAXERRORS, and
        # MAXERRORS 0 means no limit: send max_errors + 1.
        r["option"] <> " " <> fill(r["value"], %{"maxerrors" => Integer.to_string(max_errors + 1), "logdir" => literal(work)}, "using_options")
      end)

    insert_sql =
      statement(d, "insert", version, %{
        "table" => qualified,
        "target_columns" => Enum.map_join(cols, ", ", &ident(&1.name)),
        "file" => literal(data),
        "external_columns" => Enum.map_join(cols, ", ", &(ident(&1.name) <> " " <> &1.sql_type)),
        "options" => options
      })

    # Under autocommit the load owns one transaction for CREATE TABLE and the
    # INSERT, so a failure leaves neither a table nor rows. In a transaction
    # of the caller it never commits.
    own_tx = SmartWire.transaction_status(conn) == :idle
    created = :atomics.new(1, [])

    body = fn c ->
      if create_sql do
        case SmartWire.query_struct(c, create_sql) do
          {:ok, _} -> :atomics.put(created, 1, 1)
          {:error, e} -> raise LoadError, kind: :server, sqlstate: e.sqlstate, message: "#{label}: CREATE TABLE #{qualified} failed: #{e.message}"
        end
      end

      if sent == 0, do: {0, []}, else: run_insert(c, label, qualified, cols, insert_sql, data_expect, work, sent, max_errors, line_map, own_tx)
    end

    {inserted, bad} =
      try do
        if own_tx do
          # N5: never a MatchError; transaction/2 raises or gives {:ok, r}.
          case SmartWire.transaction(conn, body) do
            {:ok, r} -> r
            _ -> raise LoadError, kind: :operational, sent: sent, message: "#{label}: the transaction of the load did not commit"
          end
        else
          body.(conn)
        end
      rescue
        e ->
          if :atomics.get(created, 1) == 1 and not own_tx,
            do: drop_created(conn, statement(d, "drop_table", version, %{"table" => qualified}), qualified, label)

          reraise e, __STACKTRACE__
      end

    result = %LoadResult{table: qualified, sent: sent, inserted: inserted, rejected: sent - inserted,
                         created: :atomics.get(created, 1) == 1, bad_rows: bad}

    Logger.info("smartwire: #{label}: #{qualified}: #{sent} rows sent, #{inserted} inserted, #{result.rejected} rejected")

    if result.rejected > 0 do
      # LOG PRIVACY: row, line, column and the driver's column type only; the
      # full reason (it can hold the field) goes to DEBUG and to bad_rows.
      Logger.warning("smartwire: #{label}: #{qualified}: #{result.rejected} rows rejected (max_errors #{max_errors}): " <>
                       if(bad == [], do: "no bad row is logged", else: describe_bad(bad)))

      Logger.debug(fn -> "smartwire: #{label}: bad rows: #{inspect(bad)}" end)
    end

    result
  end

  defp run_insert(c, label, qualified, cols, insert_sql, {data, expect}, work, sent, max_errors, line_map, own_tx) do
    SmartWire.load_guard_start(data, work, expect)

    outcome =
      try do
        SmartWire.query_struct(c, insert_sql)
      catch
        kind, why ->
          SmartWire.load_guard_end()
          :erlang.raise(kind, why, __STACKTRACE__)
      end

    guard = SmartWire.load_guard_end()

    bad = bad_rows(guard.log, cols, line_map)

    case outcome do
      {:error, e} ->
        # ERROR CODE (review of rust #1118): "max_errors reached" only when
        # the server logged more bad rows than max_errors. Any other server
        # error keeps its own SQLSTATE, with the bad rows attached.
        if length(bad) > max_errors do
          raise LoadError, kind: :bad_rows, sqlstate: "22000", bad_rows: bad, sent: sent,
            message: "#{label}: the server refused #{length(bad)} of #{sent} rows, and max_errors is #{max_errors}, " <>
                       "so nothing is loaded: #{describe_bad(bad)}#{kept(own_tx)}"
        else
          raise LoadError, kind: :server, sqlstate: e.sqlstate, bad_rows: bad, sent: sent,
            message: "#{label}: #{qualified}: the INSERT failed: #{e.message}#{kept(own_tx)}"
        end

      {:ok, results} ->
        # A count from a file that the driver did not send is no proof of a load.
        if not guard.served,
          do: raise(LoadError, kind: :operational, bad_rows: bad, sent: sent,
                 message: "#{label}: the server did not read the client file of the load#{kept(own_tx)}")

        tag = (List.last(results) || %{command_tag: nil}).command_tag || ""

        inserted =
          case Regex.run(@tag_re, tag) do
            [_, n] -> String.to_integer(n)
            nil -> raise LoadError, kind: :operational, sent: sent, message: "#{label}: the INSERT gave the command tag #{inspect(tag)}, not 'INSERT 0 <rows>'#{kept(own_tx)}"
          end

        if inserted > sent,
          do: raise(LoadError, kind: :operational, sent: sent, message: "#{label}: the server inserted #{inserted} rows, but #{sent} were sent#{kept(own_tx)}")

        # MAXERRORS should have failed the statement; a load never drops a
        # row in silence.
        if sent - inserted > max_errors do
          raise LoadError, kind: :bad_rows, sqlstate: "22000", bad_rows: bad, sent: sent,
            message: "#{label}: the server inserted #{inserted} of #{sent} rows, and max_errors is #{max_errors}: " <>
                       if(bad == [], do: "no bad row is logged", else: describe_bad(bad)) <> kept(own_tx)
        end

        {inserted, bad}
    end
  end

  # A table that the load created in the caller's transaction must not stay
  # after a failed load.
  defp drop_created(conn, sql, qualified, label) do
    cond do
      not SmartWire.open?(conn) ->
        # the server rolls back the transaction of a closed session
        :ok

      SmartWire.transaction_status(conn) == :failed ->
        Logger.warning("smartwire: #{label}: the load failed and the transaction is aborted; ROLLBACK removes the table " <>
                         "#{qualified} that the load created (it cannot commit)")

      SmartWire.transaction_status(conn) == :idle ->
        :ok

      true ->
        case SmartWire.query_struct(conn, sql) do
          {:ok, _} -> :ok
          {:error, e} -> Logger.warning("smartwire: #{label}: DROP TABLE #{qualified} after the failed load failed: #{e.message}; ROLLBACK removes it")
        end
    end
  end

  defp row_error(label, where, col, why), do: data("#{label}: #{where}, column #{col}: #{why}")

  # ---------------------------------------------------------------- load_rows

  @doc false
  def load_rows(conn, table, rows, opts) do
    label = "load_rows"
    {schema, create, max_errors} = check_common(table, opts, label)
    given = parse_columns(Keyword.get(opts, :columns))

    rows =
      cond do
        is_list(rows) -> rows
        # A plain map is one row, not a list of rows; a struct such as a
        # Stream is an enumerable of rows.
        (is_map(rows) and not is_struct(rows)) or is_binary(rows) or rows == nil -> prog("load_rows: rows must be a list of rows")
        Enumerable.impl_for(rows) != nil -> Enum.to_list(rows)
        true -> prog("load_rows: rows must be a list of rows")
      end

    mapping = match?([m | _] when is_map(m) and not is_struct(m), rows)

    names =
      if mapping and given == nil do
        keys = rows |> hd() |> Map.keys()
        for k <- keys, not (is_binary(k) or is_atom(k)), do: prog("load_rows: the key #{inspect(k)} of row 1 is not a name")
        Enum.map(keys, &to_string/1)
      end

    values_of = fn k, row, cols ->
      if mapping do
        if not (is_map(row) and not is_struct(row)), do: prog("load_rows: row #{k} is not a map like row 1")
        by = Map.new(row, fn {key, v} -> {to_string(key), v} end)

        if map_size(by) != map_size(row) or MapSet.new(Map.keys(by)) != MapSet.new(Enum.map(cols, & &1.key)) do
          # An extra key would be a value that the load drops.
          prog("load_rows: row #{k} has the keys #{inspect(Enum.sort(Map.keys(row)))}, and the loaded columns are #{inspect(Enum.map(cols, & &1.key))}")
        end

        Enum.map(cols, &Map.fetch!(by, &1.key))
      else
        vals =
          cond do
            is_list(row) -> row
            is_tuple(row) -> Tuple.to_list(row)
            true -> prog("load_rows: row #{k} is not a list or a tuple")
          end

        if length(vals) != length(cols), do: prog("load_rows: row #{k} has #{length(vals)} values, and #{length(cols)} columns are loaded")
        vals
      end
    end

    kind_of = fn k, col, v ->
      try do
        value_kind(v)
      rescue
        e in LoadError -> row_error(label, "row #{k}", col.name, e.message)
      end
    end

    pass1 = fn cols ->
      {cols, n} =
        Enum.reduce(rows, {cols, 0}, fn row, {cols, k} ->
          k = k + 1

          cols =
            Enum.zip_with(cols, values_of.(k, row, cols), fn col, v ->
              case kind_of.(k, col, v) do
                nil -> col
                kind -> observe(col, kind, v, nil)
              end
            end)

          {cols, k}
        end)

      {cols, n}
    end

    pass2 = fn cols, w, io ->
      n =
        Enum.reduce(rows, 0, fn row, k ->
          k = k + 1

          fields =
            Enum.zip_with(cols, values_of.(k, row, cols), fn col, v ->
              kind = kind_of.(k, col, v)

              text =
                cond do
                  kind == nil -> nil
                  # Elixir has no separate bytes type: any binary loads as
                  # its bytes into a binary column.
                  col.encoding == "binary" and is_binary(v) -> {:bytes, v}
                  true -> value_text(v, kind, col.float_form)
                end

              case text do
                {:error, why} -> row_error(label, "row #{k}", col.name, why)
                t ->
                  case field(w, col, t) do
                    {:ok, nil} -> w.null
                    {:ok, b} -> b
                    {:error, why} -> row_error(label, "row #{k}", col.name, why)
                  end
              end
            end)

          put_record(io, [Enum.intersperse(fields, w.delim), w.end])
          k
        end)

      {n, nil}
    end

    load(conn, label, table, schema, create, max_errors, given, names, pass1, pass2, nil)
  end

  # ---------------------------------------------------------------- load_csv

  @doc false
  def load_csv(conn, table, path, opts) do
    label = "load_csv"
    {schema, create, max_errors} = check_common(table, opts, label)
    given = parse_columns(Keyword.get(opts, :columns))
    header = Keyword.get(opts, :header, true)
    delimiter = Keyword.get(opts, :delimiter, ",")
    quote = Keyword.get(opts, :quote, "\"")
    if not is_boolean(header), do: prog("load_csv: header must be true or false")
    if not (is_binary(path) and path != ""), do: prog("load_csv: path must be a file name")

    for {what, ch, may_be_nil} <- [{"delimiter", delimiter, false}, {"quote", quote, true}], not (ch == nil and may_be_nil) do
      if not (is_binary(ch) and String.length(ch) == 1 and ch not in ["\r", "\n"]),
        do: prog("load_csv: #{what} must be one character, not CR or LF (got #{inspect(ch)})")
    end

    if quote == delimiter, do: prog("load_csv: the quote and the delimiter must differ")
    d = doc()
    rules = d["csv_rules"]

    names =
      if header do
        case csv_first(path, delimiter, quote, rules) do
          nil ->
            prog("load_csv: #{inspect(path)} has no header line")

          {line, fields} ->
            if given == nil do
              for f <- fields, f in [nil, ""], do: prog("load_csv: the header on line #{line} has an empty name")
              fields
            end
        end
      end

    checked = fn line, fields, cols ->
      if length(fields) != length(cols),
        do: prog("load_csv: line #{line} has #{length(fields)} fields, and #{length(cols)} columns are loaded")

      fields
    end

    pass1 = fn cols ->
      tr = text_rules(d, Catalog.server_version(conn))

      csv_fold(path, delimiter, quote, rules, header, {cols, 0}, fn {line, fields}, {cols, n} ->
        cols =
          Enum.zip_with(cols, checked.(line, fields, cols), fn
            col, nil -> col
            col, text -> observe(col, text_kind(tr, text), text, text)
          end)

        {cols, n + 1}
      end)
    end

    pass2 = fn cols, w, io ->
      {n, map} =
        csv_fold(path, delimiter, quote, rules, header, {0, line_map_new()}, fn {line, fields}, {n, map} ->
          row =
            Enum.zip_with(cols, checked.(line, fields, cols), fn col, text ->
              case field(w, col, text && {:text, text}) do
                {:ok, nil} -> w.null
                {:ok, b} -> b
                {:error, why} -> row_error(label, "row #{n + 1} (line #{line})", col.name, why)
              end
            end)

          put_record(io, [Enum.intersperse(row, w.delim), w.end])
          {n + 1, line_map_add(map, line)}
        end)

      {n, map}
    end

    load(conn, label, table, schema, create, max_errors, given, names, pass1, pass2, rules["conflict_kind"])
  end

  # SPARSE CSV LINE MAP (review of jdbc #1117): the file line of each record
  # of the load file, for the bad rows. It keeps an entry only for a record
  # whose line is not the line of the record before plus the record distance
  # (after a skipped empty line or a quoted line break), so a file of plain
  # one-line records keeps one entry, not 8 bytes per row.
  @doc false
  def line_map_new, do: %{count: 0, breaks: []}

  @doc false
  def line_map_add(%{count: c, breaks: br}, line) do
    c = c + 1

    case br do
      [{r, l} | _] when l + (c - r) == line -> %{count: c, breaks: br}
      _ -> %{count: c, breaks: [{c, line} | br]}
    end
  end

  @doc false
  def line_of(nil, _record), do: nil
  def line_of(%{count: c}, record) when record < 1 or record > c, do: nil

  def line_of(%{breaks: br}, record) do
    case Enum.find(br, fn {r, _} -> r <= record end) do
      {r, l} -> l + (record - r)
      nil -> nil
    end
  end

  # ---------------------------------------------------------------- CSV reader

  # The first record of a CSV file, or nil.
  defp csv_first(path, delimiter, quote, rules) do
    csv_fold(path, delimiter, quote, rules, false, nil, fn rec, _ -> throw({:csv_first, rec}) end)
  catch
    {:csv_first, rec} -> rec
  end

  # Fold fun over the records {line, [field]} of a CSV file (csv_rules). A
  # field is nil for an unquoted empty field and "" for a quoted empty field.
  # skip_header drops the first record.
  @doc false
  def csv_fold(path, delimiter, quote, rules, skip_header, acc, fun) do
    io =
      case File.open(path, [:read, :binary, {:read_ahead, 65_536}]) do
        {:ok, io} -> io
        {:error, why} -> raise LoadError, kind: :operational, message: "load_csv: cannot open #{inspect(path)}: #{:file.format_error(why)}"
      end

    try do
      st = %{fields: [], buf: [], state: :start, rec_line: 0, line_no: 0, was_quoted: false, skip: skip_header}
      csv_lines(io, "", false, st, acc, fun, delimiter, quote, rules)
    after
      File.close(io)
    end
  end

  # Read physical lines (ends: CR LF, LF, CR, as Python's newline="") and
  # feed them to csv_line/7.
  defp csv_lines(io, buf, eof, st, acc, fun, dl, q, rules) do
    case :binary.match(buf, ["\r", "\n"]) do
      {i, 1} when eof or i + 1 < byte_size(buf) ->
        len =
          case buf do
            <<_::binary-size(i), "\r\n", _::binary>> -> i + 2
            _ -> i + 1
          end

        <<line::binary-size(len), rest::binary>> = buf
        {st, acc} = csv_line(line, st, acc, fun, dl, q, rules)
        csv_lines(io, rest, eof, st, acc, fun, dl, q, rules)

      _ when eof ->
        {st, acc} = if buf == "", do: {st, acc}, else: csv_line(buf, st, acc, fun, dl, q, rules)
        csv_end(st, acc, fun)

      _ ->
        case IO.binread(io, 65_536) do
          :eof -> csv_lines(io, buf, true, st, acc, fun, dl, q, rules)
          {:error, why} -> raise LoadError, kind: :operational, message: "load_csv: cannot read the file: #{:file.format_error(why)}"
          more -> csv_lines(io, buf <> more, false, st, acc, fun, dl, q, rules)
        end
    end
  end

  defp emit(st, rec, acc, fun) do
    if st.skip, do: {%{st | skip: false}, acc}, else: {st, fun.(rec, acc)}
  end

  defp csv_line(line, st, acc, fun, dl, q, rules) do
    st = %{st | line_no: st.line_no + 1}

    if not String.valid?(line),
      do: raise(LoadError, kind: :data, message: "load_csv: line #{st.line_no} is not #{rules["encoding"]}")

    line = if st.line_no == 1 and rules["strip_bom"], do: strip_one_bom(line), else: line

    if st.state == :start and st.fields == [] do
      st = %{st | rec_line: st.line_no}

      cond do
        rules["skip_empty_lines"] and line in ["\n", "\r", "\r\n", ""] ->
          {st, acc}

        q == nil or not String.contains?(line, q) ->
          # The fast path: a record on one line with no quote.
          fields = line |> String.trim_trailing("\n") |> String.trim_trailing("\r") |> String.split(dl) |> Enum.map(&if(&1 == "", do: nil, else: &1))
          emit(st, {st.rec_line, fields}, acc, fun)

        true ->
          csv_chars(String.codepoints(line), st, acc, fun, dl, q)
      end
    else
      csv_chars(String.codepoints(line), st, acc, fun, dl, q)
    end
  end

  # Only one BOM (the UTF-8 bytes EF BB BF) goes.
  defp strip_one_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_one_bom(line), do: line

  defp csv_chars([], st, acc, _fun, _dl, _q), do: {st, acc}

  defp csv_chars([ch | rest], st, acc, fun, dl, q) do
    cond do
      st.state == :quoted ->
        if ch == q,
          do: csv_chars(rest, %{st | state: :after_quote}, acc, fun, dl, q),
          else: csv_chars(rest, %{st | buf: [ch | st.buf]}, acc, fun, dl, q)

      st.state == :after_quote and ch == q ->
        # "" inside a quoted field
        csv_chars(rest, %{st | buf: [ch | st.buf], state: :quoted}, acc, fun, dl, q)

      ch == dl or ch in ["\r", "\n"] ->
        value = st.buf |> Enum.reverse() |> IO.iodata_to_binary()
        fields = [if(value != "" or st.was_quoted, do: value, else: nil) | st.fields]
        st = %{st | buf: [], was_quoted: false, state: :start, fields: fields}

        if ch == dl do
          csv_chars(rest, st, acc, fun, dl, q)
        else
          {st, acc} = emit(%{st | fields: []}, {st.rec_line, Enum.reverse(fields)}, acc, fun)
          rest = if ch == "\r" and match?(["\n" | _], rest), do: tl(rest), else: rest
          csv_chars(rest, %{st | rec_line: st.line_no + 1}, acc, fun, dl, q)
        end

      st.state == :after_quote ->
        prog("load_csv: line #{st.line_no}: a character follows a closing quote")

      st.state == :start and ch == q ->
        csv_chars(rest, %{st | state: :quoted, was_quoted: true}, acc, fun, dl, q)

      true ->
        csv_chars(rest, %{st | state: :unquoted, buf: [ch | st.buf]}, acc, fun, dl, q)
    end
  end

  defp csv_end(st, acc, fun) do
    if st.state == :quoted, do: prog("load_csv: the quoted field that starts on line #{st.rec_line} has no closing quote")

    if st.buf != [] or st.fields != [] or st.was_quoted do
      value = st.buf |> Enum.reverse() |> IO.iodata_to_binary()
      fields = Enum.reverse([if(value != "" or st.was_quoted, do: value, else: nil) | st.fields])
      elem(emit(st, {st.rec_line, fields}, acc, fun), 1)
    else
      acc
    end
  end
end
