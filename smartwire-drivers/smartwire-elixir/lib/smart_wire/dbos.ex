defmodule SmartWire.Dbos.CharsetError do
  @moduledoc false
  # (#954) CHAR or VARCHAR bytes that are not valid UTF-8 under
  # char_varchar_encoding utf8. `index` is the 0-based column, `offset` the
  # byte offset of the first bad byte in the value. SmartWire turns it into
  # SmartWire.Error (SQLSTATE 22021) after it has read the whole answer.
  # (#1003) `what` names the value ("an NVARCHAR value"). `hint` is true when
  # char_varchar_encoding decides the decode, so the error can name it.
  defexception [:index, :byte, :offset, :message, what: "a CHAR or VARCHAR value", hint: true]
end

defmodule SmartWire.Dbos do
  @moduledoc """
  dbos tuple decoding.

  DBOS is the appliance's storage/execution engine. Real table scans do NOT
  use the PG-style 'D' row format (only frontend-computed rows do) — they
  stream DBOS engine tuples: one 'X' descriptor per statement, one 'Y' per
  row. Records are LITTLE-endian (unlike the big-endian message envelope):
  fixed-size fields sit at byte offsets from record start; variable-size
  fields are appended after `fixed_fields_size`, each prefixed with a
  little-endian u16 that INCLUDES its own two bytes, padded to even length.
  The null bitmap starts at record offset 2, bit k = PHYSICAL field k,
  LSB-first within each byte. CHAR/VARCHAR carry the STORED bytes,
  regardless of the session nz_encoding; N-types and JSON are UTF-8. The
  connect option `:char_varchar_encoding` (#954) selects the decode of
  CHAR, VARCHAR and VARFIXEDCHAR: `:latin9` (default), `:latin1` or `:utf8`.

  Verified live against NPS 7.2 and 11.2 (full type matrix E2E).
  """

  import Bitwise

  # dbos field type codes (the DBOS engine enum, not PG OIDs)
  @sw_double 2
  @sw_int 3
  @sw_float 4
  @sw_date 6
  @sw_numeric 7
  @sw_time 8
  @sw_timestamp 9
  @sw_interval 10
  @sw_timetz 11
  @sw_bool 12
  @sw_int1 13
  @sw_binary 14
  @sw_char 15
  @sw_varchar 16
  @sw_int2 19
  @sw_int8 20
  @sw_varfixedchar 21
  @sw_geometry 22
  @sw_unknown 18
  @sw_varbinary 23
  @sw_nchar 25
  @sw_nvarchar 26
  @sw_json 30
  @sw_jsonb 31
  @sw_jsonpath 32

  # (#1003) The name of each strict UTF-8 type in a decode error.
  @utf8_names %{25 => "an NCHAR value", 26 => "an NVARCHAR value", 30 => "a JSON value",
                31 => "a JSONB value", 32 => "a JSONPATH value"}

  defstruct nulls_allowed: 0, fixed_fields_size: 0, num_fields: 0, fields: []

  @doc "Parse the 'X' descriptor body."
  def parse(body) do
    <<_version::signed-32, nulls::signed-32, _sw::32, _sws::32, _nff::32, _nvf::32,
      ffs::signed-32, _max::32, num::signed-32, rest::binary>> = body

    {fields, _} =
      Enum.reduce(1..num//1, {[], rest}, fn _, {acc, bin} ->
        <<type::signed-32, size::signed-32, _true_size::32, offset::signed-32,
          phys::signed-32, _log::32, _null_ok::32, fixed::signed-32, _spring::32,
          bin::binary>> = bin
        # A Netezza row holds at most 64 KiB; the size drives CHAR padding (#56).
        if size < 0 or size > 65536,
          do: raise(ArgumentError, "malformed row descriptor: field size #{size} out of range")
        {[%{type: type, size: size, offset: offset, phys: phys, fixed: fixed != 0} | acc], bin}
      end)

    # trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped; we
    # render dates ourselves.
    %__MODULE__{nulls_allowed: nulls, fixed_fields_size: ffs, num_fields: num,
                fields: Enum.reverse(fields)}
  end

  @doc """
  Decode one 'Y' message body into a row (nil = SQL NULL). `enc` is the
  decode of CHAR, VARCHAR and VARFIXEDCHAR: `:latin9`, `:latin1` or `:utf8`
  (#954). Under `:utf8`, bytes that are not UTF-8 raise
  `SmartWire.Dbos.CharsetError`.
  """
  def decode_tuple(%__MODULE__{} = d, body, cols, enc \\ :latin9, json \\ :auto)
      when enc in [:latin9, :latin1, :utf8] and json in [:auto, :utf8, :latin9] do
    <<rec_len::signed-32, rec::binary-size(rec_len), _::binary>> = body

    d.fields
    |> Enum.take(min(cols, d.num_fields))
    |> Enum.with_index()
    |> Enum.map(fn {f, i} ->
      null? =
        d.nulls_allowed != 0 and
          band(bsr(:binary.at(rec, 2 + div(f.phys, 8)), rem(f.phys, 8)), 1) == 1
      if null?, do: nil, else: decode_field(d, rec, f, enc, i, json)
    end)
  end

  # Byte offset of a field: fixed fields directly by offset; varying fields
  # by walking the even-padded length-prefixed chain (offset = varying INDEX).
  defp field_pos(_d, _rec, %{fixed: true, offset: o}), do: o
  defp field_pos(d, rec, %{offset: idx}) do
    # #72: the varying index comes from the server. Bound it by the field
    # count, and make every step stay inside the record and move forward,
    # as Perl _dbos_field_pos does (#59).
    if idx < 0 or idx > d.num_fields,
      do: raise(ArgumentError, "malformed row: varying index #{idx} out of range")

    walk_varying(rec, d.fixed_fields_size, idx)
  end

  defp walk_varying(_rec, p, 0), do: p
  defp walk_varying(rec, p, n) when n > 0 do
    if p < 0 or p + 2 > byte_size(rec),
      do: raise(ArgumentError, "malformed row: varying field at #{p} past record end #{byte_size(rec)}")

    <<_::binary-size(p), len::little-16, _::binary>> = rec
    if len < 2, do: raise(ArgumentError, "malformed row: varying field length #{len} at #{p}")
    len = if rem(len, 2) == 0, do: len, else: len + 1 # records pad to even
    walk_varying(rec, p + len, n - 1)
  end

  defp decode_field(d, rec, f, enc, i, json) do
    pos = field_pos(d, rec, f)
    flen = f.size

    case f.type do
      @sw_int1 ->
        <<_::binary-size(pos), v::signed-8, _::binary>> = rec
        to_string(v)
      @sw_int2 ->
        <<_::binary-size(pos), v::little-signed-16, _::binary>> = rec
        to_string(v)
      @sw_int ->
        <<_::binary-size(pos), v::little-signed-32, _::binary>> = rec
        to_string(v)
      @sw_int8 ->
        <<_::binary-size(pos), v::little-signed-64, _::binary>> = rec
        to_string(v)
      @sw_double ->
        <<_::binary-size(pos), bits::little-unsigned-64, _::binary>> = rec
        double_text(bits)
      @sw_float ->
        <<_::binary-size(pos), bits::little-unsigned-32, _::binary>> = rec
        single_text(bits)
      @sw_bool ->
        if :binary.at(rec, pos) == 0, do: "false", else: "true"
      @sw_char ->
        char_text(:binary.part(rec, pos, flen), enc, i) # fixed width
      # (#1003) Type 18 is an untyped literal. Python reads it as VARCHAR, so
      # it decodes with char_varchar_encoding too. Before, its raw bytes
      # reached the caller with no decode and no check.
      t when t in [@sw_varchar, @sw_varfixedchar, @sw_unknown] ->
        s = char_text(varying(rec, pos), enc, i)
        if t == @sw_varfixedchar, do: String.pad_trailing(s, flen), else: s
      t when t in [@sw_json, @sw_jsonb, @sw_jsonpath] ->
        json_text(varying(rec, pos), json, i, Map.fetch!(@utf8_names, t))

      t when t in [@sw_nchar, @sw_nvarchar] ->
        # (#1003) UTF-8 on the wire. Before, the bytes went to the caller with
        # no check, so a bad byte became a binary that is not a String and
        # failed far from the cause. Now a bad byte is SQLSTATE 22021.
        s = strict_utf8(varying(rec, pos), i, Map.fetch!(@utf8_names, t))
        # (#457) Measured live on NPS 7.2 and 11.2: the size of NCHAR(n) is n
        # characters, not 4 * n bytes. div(flen, 4) padded NCHAR(6) to 1.
        if t == @sw_nchar, do: String.pad_trailing(s, flen), else: s
      t when t in [@sw_binary, @sw_varbinary, @sw_geometry] ->
        varying(rec, pos) # raw bytes, unmodified
      @sw_date ->
        <<_::binary-size(pos), days::little-signed-32, _::binary>> = rec
        {y, m, dd} = j2date(days + date2j(2000, 1, 1))
        fmt_date(y, m, dd, nil)
      @sw_time ->
        <<_::binary-size(pos), us::little-signed-64, _::binary>> = rec
        fmt_time(us)
      @sw_timestamp ->
        <<_::binary-size(pos), us::little-signed-64, _::binary>> = rec
        days = Integer.floor_div(us, 86_400_000_000)
        rem_us = us - days * 86_400_000_000
        {y, m, dd} = j2date(days + date2j(2000, 1, 1))
        fmt_date(y, m, dd, fmt_time(rem_us))
      @sw_interval ->
        <<_::binary-size(pos), us::little-signed-64, months::little-signed-32, _::binary>> = rec
        fmt_interval(us, months)
      @sw_timetz ->
        <<_::binary-size(pos), us::little-signed-64, zone::little-signed-32, _::binary>> = rec
        zh = div(abs(zone), 3600)
        zm = div(rem(abs(zone), 3600), 60)
        sign = if zone <= 0, do: "+", else: "-" # west-positive convention
        fmt_time(us) <> sign <> pad2(zh) <> if zm != 0, do: ":" <> pad2(zm), else: ""
      @sw_numeric ->
        # size packs precision/scale; value is 1/2/4 little-endian 32-bit
        # words, MOST significant word first, two's complement. Elixir
        # integers are arbitrary precision, so assemble directly.
        prec = band(bsr(f.size, 8), 0x7F)
        scale = band(f.size, 0xFF)
        words = cond do
          prec <= 9 -> 1
          prec <= 18 -> 2
          true -> 4
        end
        acc =
          Enum.reduce(0..(words - 1), 0, fn w, acc ->
            <<_::binary-size(pos + w * 4), word::little-unsigned-32, _::binary>> = rec
            bor(bsl(acc, 32), word)
          end)
        acc = if acc >= bsl(1, 32 * words - 1), do: acc - bsl(1, 32 * words), else: acc
        fmt_decimal(acc, scale)
      _ ->
        # unrecognised dbos type code (formerly NZ_UNKNOWN) and anything unhandled: varying text
        varying(rec, pos)
    end
  end

  # A varying field: little-endian u16 length that INCLUDES its own 2 bytes.
  defp varying(rec, pos) do
    <<_::binary-size(pos), len::little-16, _::binary>> = rec
    :binary.part(rec, pos + 2, len - 2)
  end

  # (#954) The decode of CHAR and VARCHAR bytes. A database can store LATIN1
  # or raw UTF-8 bytes in these types; the LATIN9 decode then gave wrong
  # characters with no sign. Under utf8, bytes that are not UTF-8 raise: an
  # Elixir binary would keep them as is, and a later consumer would fail or
  # put U+FFFD in their place, far from the cause.
  defp char_text(bytes, :latin9, _i), do: latin9(bytes)
  defp char_text(bytes, :latin1, _i), do: :unicode.characters_to_binary(bytes, :latin1, :utf8)

  defp char_text(bytes, :utf8, i), do: utf8_check(bytes, i, "a CHAR or VARCHAR value", true)

  @doc false
  # (#1063, contract 9.11) A JSON, JSONB or JSONPATH value. NPS 11.2 has no
  # fixed wire encoding for these types (measured in a LATIN9 database): when
  # every character of the value exists in LATIN9, the server sends LATIN9
  # bytes; else it sends the UTF-8 bytes of the whole value. The wire has no
  # marker. So `:auto` decodes as UTF-8 and, when the bytes are not valid
  # UTF-8, as LATIN9: never an error. `:utf8` and `:latin9` force one decode;
  # under `:utf8` a bad byte is SQLSTATE 22021, as for NVARCHAR.
  # Limit of the server: LATIN9 bytes that are also valid UTF-8 (such as c3
  # a9) read as the UTF-8 character under `:auto`.
  def json_text(bytes, :utf8, i, what), do: utf8_check(bytes, i, what, false)
  def json_text(bytes, :latin9, _i, _what), do: latin9(bytes)

  def json_text(bytes, :auto, _i, _what) do
    if String.valid?(bytes), do: bytes, else: latin9(bytes)
  end

  @doc false
  # (#1003) NCHAR, NVARCHAR and the text row values: UTF-8 always. The
  # SmartWire module calls it for text rows too.
  def strict_utf8(bytes, i, what), do: utf8_check(bytes, i, what, false)

  # The bytes when they are valid UTF-8; else CharsetError with the column,
  # the first bad byte and its offset. Never U+FFFD, never the raw bytes.
  defp utf8_check(bytes, i, what, hint) do
    case :unicode.characters_to_binary(bytes, :utf8, :utf8) do
      ok when is_binary(ok) ->
        ok

      {_, good, rest} ->
        at = byte_size(good)
        b = :binary.at(IO.iodata_to_binary(rest), 0)

        raise SmartWire.Dbos.CharsetError,
          index: i, byte: b, offset: at, what: what, hint: hint,
          message: "invalid UTF-8 byte 0x#{Integer.to_string(b, 16) |> String.pad_leading(2, "0")} " <>
                     "at byte offset #{at}"
    end
  end

  # LATIN9 (ISO 8859-15) → String. LATIN9 == LATIN1 except EIGHT positions.
  @latin9_map %{0xA4 => "€", 0xA6 => "Š", 0xA8 => "š", 0xB4 => "Ž",
                0xB8 => "ž", 0xBC => "Œ", 0xBD => "œ", 0xBE => "Ÿ"}
  defp latin9(bytes) do
    for <<b <- bytes>>, into: "" do
      Map.get(@latin9_map, b) || <<b::utf8>> # LATIN1 == first 256 code points
    end
  end

  # (#793) Erlang cannot match an IEEE Infinity or NaN as a float: the match
  # raised and the whole result failed with "malformed server message". Read
  # the bits, and give the server's text for the three special values.
  defp double_text(bits) do
    case <<bits::unsigned-64>> do
      <<_::1, 0x7FF::11, 0::52>> when bits >= 0x8000000000000000 -> "-Infinity"
      <<_::1, 0x7FF::11, 0::52>> -> "Infinity"
      <<_::1, 0x7FF::11, _::52>> -> "NaN"
      <<v::float-64>> -> trim_float(v)
    end
  end

  defp single_text(bits) do
    case <<bits::unsigned-32>> do
      <<_::1, 0xFF::8, 0::23>> when bits >= 0x80000000 -> "-Infinity"
      <<_::1, 0xFF::8, 0::23>> -> "Infinity"
      <<_::1, 0xFF::8, _::23>> -> "NaN"
      <<v::float-32>> -> trim_single(v)
    end
  end

  defp trim_float(v) do
    s = to_string(v)
    if String.ends_with?(s, ".0"), do: binary_part(s, 0, byte_size(s) - 2), else: s
  end

  # (#457) The shortest text that reads back as the same single-precision
  # float. The 4 bytes widen to a double, and to_string() of that gave
  # 0.10000000149011612 for 0.1.
  defp trim_single(v) do
    Enum.find_value(1..9, fn d ->
      {cand, ""} = v |> :erlang.float_to_binary([{:scientific, d - 1}]) |> Float.parse()
      # (#793) A short candidate can round above the float32 maximum
      # (3.403e38 for 3.4028e38). It then encodes as Infinity, which cannot
      # be matched back as a float, so skip it.
      back =
        case <<cand::float-32>> do
          <<b::float-32>> -> b
          _ -> nil
        end

      if back == v, do: trim_float(cand)
    end) || trim_float(v)
  end

  # (#457) A date as the server prints it: a year before 1 is "0044-03-15 BC"
  # (j2date gives an astronomical year, 0 is 1 BC). The time of day goes before
  # BC. pad4(-43) gave "0-43-03-15", which no caller can parse.
  defp fmt_date(y, m, d, time) do
    bc = y <= 0
    base = pad4(if bc, do: 1 - y, else: y) <> "-" <> pad2(m) <> "-" <> pad2(d)
    base <> if(time, do: " " <> time, else: "") <> if(bc, do: " BC", else: "")
  end

  # (#457) An interval as NPS prints it: "-1 day -02:00:00", "1 year 2 mons".
  # Each part keeps its own sign. The time part went through abs() before, so
  # the caller read -1 day +2 h.
  defp fmt_interval(us, months) do
    y = div(months, 12)
    mo = rem(months, 12)
    days = div(us, 86_400_000_000)
    rem_us = rem(us, 86_400_000_000)

    parts =
      [{y, "year"}, {mo, "mon"}, {days, "day"}]
      |> Enum.reject(fn {n, _} -> n == 0 end)
      |> Enum.map(fn {n, unit} -> "#{n} #{unit}#{if abs(n) == 1, do: "", else: "s"}" end)

    parts =
      if rem_us != 0 or parts == [],
        do: parts ++ [(if rem_us < 0, do: "-", else: "") <> fmt_time(abs(rem_us))],
        else: parts

    Enum.join(parts, " ")
  end

  defp fmt_decimal(v, 0), do: to_string(v)
  defp fmt_decimal(v, scale) do
    neg = v < 0
    abs = v |> abs() |> to_string() |> String.pad_leading(scale + 1, "0")
    split = byte_size(abs) - scale
    (if neg, do: "-", else: "") <>
      binary_part(abs, 0, split) <> "." <> binary_part(abs, split, scale)
  end

  defp fmt_time(micros) do
    s = div(micros, 1_000_000)
    frac = rem(micros, 1_000_000)
    t = pad2(div(s, 3600)) <> ":" <> pad2(div(rem(s, 3600), 60)) <> ":" <> pad2(rem(s, 60))
    if frac == 0 do
      t
    else
      t <> "." <> (frac |> Integer.to_string() |> String.pad_leading(6, "0")
                        |> String.trim_trailing("0"))
    end
  end

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
  defp pad4(n), do: n |> Integer.to_string() |> String.pad_leading(4, "0")

  # Julian day conversions (PostgreSQL's date2j/j2date). The algorithm needs
  # C-style truncation toward zero — Elixir's `div/2` truncates, matching.
  defp date2j(y, m, d) do
    m12 = div(m - 14, 12)
    div(1461 * (y + 4800 + m12), 4) + div(367 * (m - 2 - 12 * m12), 12) -
      div(3 * div(y + 4900 + m12, 100), 4) + d - 32075
  end

  defp j2date(jd) do
    l = jd + 68569
    n = div(4 * l, 146_097)
    l = l - div(146_097 * n + 3, 4)
    i = div(4000 * (l + 1), 1_461_001)
    l = l + 31 - div(1461 * i, 4)
    j = div(80 * l, 2447)
    day = l - div(2447 * j, 80)
    l = div(j, 11)
    {100 * (n - 49) + i + l, j + 2 - 12 * l, day}
  end
end
