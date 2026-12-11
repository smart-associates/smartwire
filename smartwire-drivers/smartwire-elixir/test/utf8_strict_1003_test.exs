# Test for #1003: NCHAR and NVARCHAR values of a table row (DBOS) and every
# value of a text row (a query with no FROM, the 'D' message) must be valid
# UTF-8. (#1063, contract 9.11) JSON, JSONB and JSONPATH are the exception:
# bytes that are not valid UTF-8 decode as LATIN9, never as an error; the
# test json_1063_test.exs has the option json_encoding. A bad byte fails the call with SQLSTATE
# 22021 and the column name. The driver first reads the answer to its end and
# sends no cancel, so the connection stays usable, and an open transaction
# is not failed (coordinator rule of PR #967). Before the fix the bytes went
# to the caller with no error. The untyped literal (DBOS type 18) decodes as
# VARCHAR, with char_varchar_encoding.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/utf8_strict_1003_test.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Utf8Strict1003Test do
  import ScriptedNps

  @good "€uro Š ž œ Ÿ"
  # 'caf' and a LATIN1 é (0xE9): not valid UTF-8.
  @bad <<"caf", 0xE9>>
  # '€uro Š ž œ Ÿ' in LATIN9, one byte for each character.
  @l9 <<0xA4, "uro ", 0xA6, " ", 0xB8, " ", 0xBD, " ", 0xBE>>

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1003 #{name}")
    else
      IO.puts("FAIL #1003 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  # ---- DBOS frames: N NVARCHAR (varying 0), J JSON (varying 1) ----------------

  def field(type, size, offset, phys, fixed),
    do: <<type::signed-32, size::signed-32, size::signed-32, offset::signed-32, phys::signed-32,
          phys::signed-32, 0::32, fixed::signed-32, 0::32>>

  def xdesc do
    fs = [field(26, 20, 0, 0, 0), field(30, 64, 1, 1, 0)]
    msg("X", <<1::32, 0::32, 0::32, 0::32, 0::32, 2::32, 2::32, 64::32, 2::32>> <> Enum.join(fs))
  end

  def tdesc(cols) do
    msg("T", <<length(cols)::16>> <>
               Enum.map_join(cols, fn {n, o} -> n <> <<0, o::signed-32, 4::16, -1::signed-32, 0>> end))
  end

  def var(b) do
    v = <<byte_size(b) + 2::little-16, b::binary>>
    if rem(byte_size(v), 2) == 1, do: v <> <<0>>, else: v
  end

  def yrow(n, j) do
    rec = <<0, 0>> <> var(n) <> var(j)
    msg("Y", <<byte_size(rec)::32>> <> rec)
  end

  def table(list),
    do: msg("P", "") <> tdesc([{"N", 2530}, {"J", 2652}]) <> xdesc() <>
          Enum.map_join(list, fn {n, j} -> yrow(n, j) end) <> ctag("SELECT #{length(list)}")

  # ---- text rows ('D'): A NVARCHAR, B JSON --------------------------------------

  def drow(vals) do
    bits = Enum.reduce(0..(length(vals) - 1), 0, fn i, a -> Bitwise.bor(a, Bitwise.bsr(0x80, i)) end)
    msg("D", <<bits>> <> Enum.map_join(vals, fn v -> <<byte_size(v) + 4::signed-32>> <> v end))
  end

  def text(rows),
    do: msg("P", "") <> tdesc([{"A", 2530}, {"B", 2652}]) <> Enum.map_join(rows, &drow/1) <> ctag("SELECT")

  def script("tN"), do: {:send, table([{@good, "{}"}, {@bad, "{}"}, {"z", "{}"}])}
  def script("tJ"), do: {:send, table([{@good, "{}"}, {@good, ~s({"a":"#{@bad}"})}])}
  def script("tok"), do: {:send, table([{@good, ~s({"a":"é"})}])}
  def script("dA"), do: {:send, text([[@good, "{}"], [@bad, "{}"], ["z", "{}"]])}
  def script("dB"), do: {:send, text([[@good, <<"{\"a\":\"", 0xE9, "\"}">>]])}
  def script("dok"), do: {:send, text([[@good, ~s({"a":"é"})]])}
  def script("BEGIN"), do: {:send, ctag("BEGIN")}
  def script("ROLLBACK"), do: {:send, ctag("ROLLBACK")}
  def script("SELECT 1"), do: {:send, select1("1")}
  def script(_), do: {:send, ctag("SELECT")}

  # Dbos.decode_tuple of one varying field.
  def one(type, payload, enc) do
    d = struct!(SmartWire.Dbos, nulls_allowed: 0, fixed_fields_size: 0, num_fields: 1,
          fields: [%{type: type, size: 20, offset: 0, phys: 0, fixed: false}])
    vb = <<byte_size(payload) + 2::little-16, payload::binary>>
    [v] = SmartWire.Dbos.decode_tuple(d, <<byte_size(vb)::signed-32, vb::binary>>, 1, enc)
    v
  end

  def raised(fun) do
    try do
      {:value, fun.()}
    rescue
      e in SmartWire.Dbos.CharsetError -> e
    end
  end

  def unit do
    names = %{25 => "an NCHAR value", 26 => "an NVARCHAR value", 30 => "a JSON value",
              31 => "a JSONB value", 32 => "a JSONPATH value"}

    for {t, what} <- names, enc <- [:latin9, :latin1, :utf8] do
      r = raised(fn -> one(t, @bad, enc) end)

      if t in [30, 31, 32] do
        # (#1063) never 22021: the bytes are LATIN9
        check("type #{t} under #{enc}: bytes that are not UTF-8 decode as LATIN9", r == {:value, "café"}, inspect(r))
      else
        check("type #{t} under #{enc}: invalid UTF-8 raises CharsetError",
              match?(%SmartWire.Dbos.CharsetError{index: 0, offset: 3, byte: 0xE9, hint: false}, r) and
                r.what == what, inspect(r))
      end

      v = one(t, @good, enc)
      want = if t == 25, do: String.pad_trailing(@good, 20), else: @good
      check("type #{t} under #{enc}: valid UTF-8 is unchanged", v == want, inspect(v))
    end

    # Forms that look close to UTF-8 but are not: overlong, surrogate, cut.
    for {name, b} <- [{"overlong", <<0xC0, 0xAF>>}, {"surrogate", <<0xED, 0xA0, 0x80>>},
                      {"cut sequence", <<"a", 0xE2, 0x82>>}, {"lone continuation", <<0x80>>}] do
      r = raised(fn -> one(26, b, :latin9) end)
      check("NVARCHAR #{name} is an error", match?(%SmartWire.Dbos.CharsetError{}, r), inspect(r))
    end

    # Type 18, an untyped literal, decodes as VARCHAR.
    check("type 18 decodes LATIN9 bytes under latin9", one(18, @l9, :latin9) == @good, inspect(one(18, @l9, :latin9)))
    r = raised(fn -> one(18, @bad, :utf8) end)
    check("type 18 under utf8: invalid UTF-8 raises, with the encoding hint",
          match?(%SmartWire.Dbos.CharsetError{hint: true}, r), inspect(r))
  end

  def err_text({:error, m}) when is_binary(m), do: m
  def err_text(x), do: inspect(x)

  def call_checks(c, st, sql, col, what) do
    clear(st)
    res = SmartWire.query(c, sql)
    m = err_text(res)
    check("#{sql}: invalid UTF-8 is an error", match?({:error, _}, res), m)
    check("#{sql}: the error names the column #{col}", String.contains?(m, "column #{col}"), m)
    check("#{sql}: the error names #{what}", String.contains?(m, what), m)
    check("#{sql}: the error has SQLSTATE 22021", String.contains?(m, "22021"), m)
    check("#{sql}: no char_varchar_encoding hint for a UTF-8 type", not String.contains?(m, "char_varchar_encoding"), m)
    check("#{sql}: the connection stays open", not String.contains?(m, "closed"), m)
    r = SmartWire.query(c, "SELECT 1")
    check("#{sql}: the same connection runs SELECT 1", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    check("#{sql}: no cancel request was sent", "CANCEL" not in seen(st), inspect(seen(st)))

    e = try do SmartWire.query!(c, sql) rescue e in SmartWire.Error -> e end
    check("#{sql}: query! raises SmartWire.Error with sqlstate 22021",
          match?(%SmartWire.Error{sqlstate: "22021"}, e), inspect(e))
  end

  def run do
    Logger.configure(level: :error)
    unit()

    {port, st} = start(&script/1)
    {:ok, c} = connect(port)

    {:ok, r} = SmartWire.query(c, "tok")
    check("a table row with valid NVARCHAR and JSON reads unchanged", r.rows == [[@good, ~s({"a":"é"})]], inspect(r.rows))
    {:ok, r} = SmartWire.query(c, "dok")
    check("a text row with valid UTF-8 reads unchanged", r.rows == [[@good, ~s({"a":"é"})]], inspect(r.rows))

    call_checks(c, st, "tN", "1 (N)", "an NVARCHAR value")
    # (#1063) JSON bytes that are not UTF-8 are LATIN9, in a table row and in a text row.
    r = SmartWire.query(c, "tJ")
    check("tJ: a JSON value in LATIN9 reads as text, no error",
          match?({:ok, %{rows: [[@good, "{}"], [@good, ~s({"a":"café"})]]}}, r), inspect(r))
    call_checks(c, st, "dA", "1 (A)", "a text value")
    r = SmartWire.query(c, "dB")
    check("dB: a JSON value in LATIN9 in a text row reads as text, no error",
          match?({:ok, %{rows: [[@good, ~s({"a":"é"})]]}}, r), inspect(r))

    # Streams: the rows before the bad row come first, then 22021; a caller
    # that stops before the bad row gets no error.
    for sql <- ["tN", "dA"] do
      clear(st)
      got = Agent.start_link(fn -> [] end) |> elem(1)

      res =
        try do
          SmartWire.stream(c, sql) |> Enum.each(fn row -> Agent.update(got, &[row | &1]) end)
          :no_error
        rescue
          e in SmartWire.Error -> e
        end

      check("stream #{sql}: the row before the bad row, then 22021",
            Agent.get(got, & &1) == [[@good, "{}"]] and match?(%SmartWire.Error{sqlstate: "22021"}, res),
            inspect({Agent.get(got, & &1), res}))

      took = try do {:ok, Enum.take(SmartWire.stream(c, sql), 1)} rescue e -> e end
      check("stream #{sql}: a stop before the bad row gets no error", took == {:ok, [[@good, "{}"]]}, inspect(took))
      r = SmartWire.query(c, "SELECT 1")
      check("stream #{sql}: then the connection runs SELECT 1", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
      check("stream #{sql}: no cancel request", "CANCEL" not in seen(st), inspect(seen(st)))
    end

    # The decode error does not fail an open transaction.
    {:ok, _} = SmartWire.query(c, "BEGIN")

    for sql <- ["tN", "dA"] do
      tb = SmartWire.query(c, sql)
      check("in a transaction: #{sql} is 22021", String.contains?(err_text(tb), "22021"), inspect(tb))
      r = SmartWire.query(c, "SELECT 1")
      check("in a transaction: #{sql} does not fail the transaction", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    end

    check("the transaction is still active", SmartWire.transaction_status(c) == :active,
          inspect(SmartWire.transaction_status(c)))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    SmartWire.close(c)
  end
end

Utf8Strict1003Test.run()
