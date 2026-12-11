defmodule SmartWire.Interval do
  @moduledoc """
  An NPS INTERVAL value (#987). NPS keeps an interval as a month count and a
  microsecond count; a day is 86 400 000 000 microseconds. The text
  "1 year 2 mons 3 days 04:05:06" is `months: 14` and
  `microseconds: 3 * 86_400_000_000 + 14_706_000_000`.
  """
  defstruct months: 0, microseconds: 0

  @type t :: %__MODULE__{months: integer, microseconds: integer}
end

defmodule SmartWire.Types do
  @moduledoc """
  Typed values for the `DBConnection` layer (#987). The core API
  (`SmartWire.query/2`) gives every value as the text that NPS prints, or
  the bytes of a binary type. `decode_row/2` turns such a row into Elixir
  terms, by the type OID of each column:

  | NPS type | Elixir term |
  |---|---|
  | BYTEINT, SMALLINT, INTEGER, BIGINT | integer |
  | REAL, DOUBLE PRECISION | float, or `:NaN`, `:inf`, `:"-inf"` |
  | NUMERIC | `Decimal` (the `decimal` package) |
  | BOOLEAN | `true` / `false` |
  | DATE | `Date` (a BC date has a year below 1: 1 BC is year 0) |
  | TIME | `Time` |
  | TIMESTAMP (OID 1114 or 1184) | `NaiveDateTime` |
  | TIME WITH TIME ZONE | `{Time, offset_seconds}` (east of UTC is positive) |
  | INTERVAL | `SmartWire.Interval` |
  | VARBINARY, ST_GEOMETRY | binary (the bytes) |
  | all text types and every other type | `String.t()` |

  NULL is `nil`. A text that does not have the form of its type raises
  `SmartWire.Error`: a wrong value must never look like data.
  """

  alias SmartWire.Error

  @int_oids [20, 21, 23, 2500]
  @float_oids [700, 701]

  @doc "Decode one row: `columns` is the `[{name, oid}]` list of the result."
  def decode_row(row, columns) do
    row
    |> Enum.zip(columns)
    |> Enum.map(fn {v, {_name, oid}} -> decode(v, oid) end)
  end

  @doc "Decode one value of type `oid`."
  def decode(nil, _oid), do: nil

  def decode(v, oid) when oid in @int_oids do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> bad(v, "an integer")
    end
  end

  def decode("NaN", oid) when oid in @float_oids, do: :NaN
  def decode("Infinity", oid) when oid in @float_oids, do: :inf
  def decode("-Infinity", oid) when oid in @float_oids, do: :"-inf"

  def decode(v, oid) when oid in @float_oids do
    case Float.parse(v) do
      {f, ""} -> f
      _ -> bad(v, "a float")
    end
  end

  def decode(v, 1700) do
    # WHY a runtime check: the core driver has no dependencies. The typed
    # layer needs Decimal, and a NUMERIC must never become a float in silence.
    unless Code.ensure_loaded?(Decimal),
      do: raise(Error, message: "a NUMERIC value needs the decimal package for typed values; add {:decimal, \">= 3.2.1 and < 4.0.0\"}")

    case apply(Decimal, :parse, [v]) do
      {d, ""} -> d
      _ -> bad(v, "a NUMERIC")
    end
  end

  def decode("true", 16), do: true
  def decode("false", 16), do: false
  def decode(v, 16), do: bad(v, "a BOOLEAN")

  def decode(v, 1082), do: date(v) |> elem(0)

  def decode(v, 1083) do
    case time(v) do
      {t, ""} -> t
      _ -> bad(v, "a TIME")
    end
  end

  def decode(v, 1114) do
    case :binary.split(v, " ") do
      [d, rest] ->
        {date, bc} = date(d <> bc_suffix(rest))
        _ = bc
        tpart = String.replace_suffix(rest, " BC", "")

        case time(tpart) do
          {t, ""} -> NaiveDateTime.new!(date, t)
          _ -> bad(v, "a TIMESTAMP")
        end

      _ ->
        bad(v, "a TIMESTAMP")
    end
  end

  # NPS sends TIMESTAMP as OID 1184 (measured, NPS 7.2 and 11.2); its text has no zone.
  def decode(v, 1184), do: decode(v, 1114)

  def decode(v, 1266) do
    case time(v) do
      {t, <<sign, zone::binary>>} when sign in [?+, ?-] ->
        secs =
          case String.split(zone, ":") do
            [h] -> to_i(h, v) * 3600
            [h, m] -> to_i(h, v) * 3600 + to_i(m, v) * 60
            [h, m, s] -> to_i(h, v) * 3600 + to_i(m, v) * 60 + to_i(s, v)
            _ -> bad(v, "a TIME WITH TIME ZONE")
          end

        {t, if(sign == ?+, do: secs, else: -secs)}

      _ ->
        bad(v, "a TIME WITH TIME ZONE")
    end
  end

  def decode(v, 1186), do: interval(v)

  def decode(v, _oid), do: v

  defp bc_suffix(rest), do: if(String.ends_with?(rest, " BC"), do: " BC", else: "")

  # "YYYY-MM-DD" or "YYYY-MM-DD BC" (NPS prints 1 BC as 0001 BC).
  defp date(v) do
    {body, bc} =
      if String.ends_with?(v, " BC"), do: {String.replace_suffix(v, " BC", ""), true}, else: {v, false}

    with [y, m, d] <- String.split(body, "-"),
         {y, ""} <- Integer.parse(y),
         {m, ""} <- Integer.parse(m),
         {d, ""} <- Integer.parse(d),
         {:ok, date} <- Date.new(if(bc, do: 1 - y, else: y), m, d) do
      {date, bc}
    else
      _ -> bad(v, "a DATE")
    end
  end

  # "HH:MM:SS" with an optional fraction of up to 6 digits. Returns the Time
  # and the rest of the text (a time zone).
  defp time(v) do
    case Regex.run(~r/\A(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,6}))?(.*)\z/s, v) do
      [_, h, m, s, frac, rest] ->
        us = if frac == "", do: 0, else: String.to_integer(String.pad_trailing(frac, 6, "0"))

        case Time.new(String.to_integer(h), String.to_integer(m), String.to_integer(s), {us, 6}) do
          {:ok, t} -> {t, rest}
          _ -> bad(v, "a TIME")
        end

      _ ->
        bad(v, "a TIME")
    end
  end

  @day_us 86_400_000_000

  # "1 year 2 mons 3 days 04:05:06.5", "-1 days -02:00:00", "00:00:00". Each
  # part has its own sign, as NPS prints it.
  defp interval(v) do
    parts = String.split(v, " ", trim: true)

    {months, us} =
      Enum.reduce(parts |> Enum.chunk_while([], &chunk/2, &after_chunk/1), {0, 0}, fn
        {:unit, n, unit}, {mo, us} ->
          case unit do
            u when u in ["year", "years"] -> {mo + n * 12, us}
            u when u in ["mon", "mons"] -> {mo + n, us}
            u when u in ["day", "days"] -> {mo, us + n * @day_us}
            _ -> bad(v, "an INTERVAL")
          end

        {:time, t}, {mo, us} ->
          {neg, t} = if String.starts_with?(t, "-"), do: {true, String.slice(t, 1..-1//1)}, else: {false, t}

          case time(t) do
            {tm, ""} ->
              {sec, frac} = Time.to_seconds_after_midnight(tm)
              x = sec * 1_000_000 + frac
              {mo, us + if(neg, do: -x, else: x)}

            _ ->
              bad(v, "an INTERVAL")
          end
      end)

    %SmartWire.Interval{months: months, microseconds: us}
  end

  defp chunk(word, []) do
    if String.contains?(word, ":"), do: {:cont, {:time, word}, []}, else: {:cont, [word]}
  end

  defp chunk(word, [n]) do
    case Integer.parse(n) do
      {i, ""} -> {:cont, {:unit, i, word}, []}
      _ -> raise Error, message: "the server sent an INTERVAL text that the driver cannot read: #{inspect(n)}"
    end
  end

  defp after_chunk([]), do: {:cont, []}
  defp after_chunk(_), do: raise(Error, message: "the server sent an INTERVAL text that the driver cannot read")

  defp to_i(s, v) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> bad(v, "a time zone")
    end
  end

  defp bad(v, what) do
    raise Error,
      message: "the server sent a value that is not #{what}: #{inspect(binary_part(v, 0, min(byte_size(v), 40)))}"
  end
end
