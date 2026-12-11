defmodule SmartWire.Json do
  @moduledoc """
  A small strict JSON reader (RFC 8259) for the data files of the driver:
  the session settings catalog (#1073) and the catalog queries (#1039).

  WHY its own reader: OTP 26 has no JSON module (`:json` came with OTP 27),
  and the core driver has no dependencies. The reader refuses everything that
  is not JSON (a trailing comma, a comment, a single quote, text after the
  value), so a damaged data file is an error and never half a catalog.

  Objects become maps with string keys, arrays lists, `null` is `nil`. A
  key that an object holds twice is an error.
  """

  @max_depth 64

  @doc "Parse a JSON text. `{:ok, term}` or `{:error, reason}` with the byte offset."
  def decode(text) when is_binary(text) do
    {v, rest} = value(skip(text), text, 0)

    case skip(rest) do
      "" -> {:ok, v}
      more -> fail(more, text, "text after the JSON value")
    end
  catch
    {:json_error, why} -> {:error, why}
  end

  def decode(_), do: {:error, "the JSON text must be a binary"}

  defp fail(rest, all, why),
    do: throw({:json_error, "#{why} at byte #{byte_size(all) - byte_size(rest)}"})

  defp skip(<<c, r::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip(r)
  defp skip(r), do: r

  defp value(r, all, depth) when depth > @max_depth, do: fail(r, all, "nesting deeper than #{@max_depth}")
  defp value(<<"null", r::binary>>, _all, _d), do: {nil, r}
  defp value(<<"true", r::binary>>, _all, _d), do: {true, r}
  defp value(<<"false", r::binary>>, _all, _d), do: {false, r}
  defp value(<<?", r::binary>>, all, _d), do: string(r, all, [])

  defp value(<<?[, r::binary>>, all, d) do
    case skip(r) do
      <<?], r::binary>> -> {[], r}
      r -> array(r, all, d + 1, [])
    end
  end

  defp value(<<?{, r::binary>>, all, d) do
    case skip(r) do
      <<?}, r::binary>> -> {%{}, r}
      r -> object(r, all, d + 1, %{})
    end
  end

  defp value(<<c, _::binary>> = r, all, _d) when c == ?- or c in ?0..?9, do: number(r, all)
  defp value(r, all, _d), do: fail(r, all, "a JSON value is expected")

  defp array(r, all, d, acc) do
    {v, r} = value(r, all, d)

    case skip(r) do
      <<?,, r::binary>> -> array(skip(r), all, d, [v | acc])
      <<?], r::binary>> -> {Enum.reverse([v | acc]), r}
      r -> fail(r, all, "',' or ']' is expected")
    end
  end

  defp object(<<?", r::binary>> = at, all, d, acc) do
    {k, r} = string(r, all, [])

    r =
      case skip(r) do
        <<?:, r::binary>> -> skip(r)
        r -> fail(r, all, "':' is expected")
      end

    if Map.has_key?(acc, k), do: fail(at, all, "the key #{inspect(k)} is given twice")
    {v, r} = value(r, all, d)
    acc = Map.put(acc, k, v)

    case skip(r) do
      <<?,, r::binary>> -> object(skip(r), all, d, acc)
      <<?}, r::binary>> -> {acc, r}
      r -> fail(r, all, "',' or '}' is expected")
    end
  end

  defp object(r, all, _d, _acc), do: fail(r, all, "a string key is expected")

  defp string(<<?", r::binary>>, all, acc) do
    s = acc |> Enum.reverse() |> IO.iodata_to_binary()
    if String.valid?(s), do: {s, r}, else: fail(r, all, "a string is not valid UTF-8")
  end

  defp string(<<?\\, c, r::binary>>, all, acc) do
    case c do
      ?" -> string(r, all, [?" | acc])
      ?\\ -> string(r, all, [?\\ | acc])
      ?/ -> string(r, all, [?/ | acc])
      ?b -> string(r, all, [?\b | acc])
      ?f -> string(r, all, [?\f | acc])
      ?n -> string(r, all, [?\n | acc])
      ?r -> string(r, all, [?\r | acc])
      ?t -> string(r, all, [?\t | acc])
      ?u -> unicode(r, all, acc)
      _ -> fail(r, all, "an unknown escape")
    end
  end

  defp string(<<c, _::binary>> = r, all, _acc) when c < 0x20, do: fail(r, all, "a control character in a string")
  defp string(<<c, r::binary>>, all, acc), do: string(r, all, [c | acc])
  defp string(<<>>, all, _acc), do: fail(<<>>, all, "a string does not end")

  defp unicode(<<h::binary-size(4), r::binary>>, all, acc) do
    cp = hex(h, r, all)

    cond do
      cp in 0xD800..0xDBFF ->
        case r do
          <<?\\, ?u, l::binary-size(4), r2::binary>> ->
            lo = hex(l, r2, all)
            if lo not in 0xDC00..0xDFFF, do: fail(r, all, "a high surrogate without a low surrogate")
            string(r2, all, [<<0x10000 + Bitwise.bsl(cp - 0xD800, 10) + (lo - 0xDC00)::utf8>> | acc])

          _ ->
            fail(r, all, "a high surrogate without a low surrogate")
        end

      cp in 0xDC00..0xDFFF ->
        fail(r, all, "a low surrogate alone")

      true ->
        string(r, all, [<<cp::utf8>> | acc])
    end
  end

  defp unicode(r, all, _acc), do: fail(r, all, "a \\u escape needs 4 hex digits")

  defp hex(h, r, all) do
    case Integer.parse(h, 16) do
      {v, ""} when byte_size(h) == 4 -> if(String.match?(h, ~r/\A[0-9a-fA-F]{4}\z/), do: v, else: fail(r, all, "a \\u escape needs 4 hex digits"))
      _ -> fail(r, all, "a \\u escape needs 4 hex digits")
    end
  end

  defp number(r, all) do
    case Regex.run(~r/\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/, r) do
      [text | groups] ->
        rest = binary_part(r, byte_size(text), byte_size(r) - byte_size(text))
        frac_or_exp = Enum.any?(Enum.drop(groups, 1), &(&1 != ""))

        if frac_or_exp do
          # Float.parse/1 needs a digit on each side of the point; an exponent
          # with no fraction ("1e5") needs the ".0".
          norm = if String.contains?(text, "."), do: text, else: String.replace(text, ~r/[eE]/, ".0e", global: false)

          case Float.parse(norm) do
            {f, ""} -> {f, rest}
            _ -> fail(r, all, "a number is out of range")
          end
        else
          {String.to_integer(text), rest}
        end

      nil ->
        fail(r, all, "a number is expected")
    end
  rescue
    ArgumentError -> fail(r, all, "a number is out of range")
  end
end
