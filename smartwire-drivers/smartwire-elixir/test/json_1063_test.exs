# Test for #1063 (contract docs/session-settings.md 9.11): JSON, JSONB and
# JSONPATH values have no fixed encoding on the wire. NPS 11.2 in a LATIN9
# database sends LATIN9 bytes when every character of the value exists in
# LATIN9, else the UTF-8 bytes of the whole value. The driver decodes as
# UTF-8 and, when the bytes are not valid UTF-8, as LATIN9: never SQLSTATE
# 22021. The connect option json_encoding (auto, utf8, latin9) forces one
# decode. NCHAR and NVARCHAR stay strict UTF-8.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/json_1063_test.exs
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

defmodule Json1063Test do
  import ScriptedNps

  # {"a":"é €"} in LATIN9 (e9, a4) and {"a":"é ż"} in UTF-8.
  @l9 <<"{\"a\":\"", 0xE9, " ", 0xA4, "\"}">>
  @l9_text ~s({"a":"é €"})
  @u8 ~s({"a":"é ż"})
  # The limit of the server: LATIN9 bytes c3 a9 ("Ã©") are valid UTF-8 ("é").
  @both <<0xC3, 0xA9>>

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1063 #{name}")
    else
      IO.puts("FAIL #1063 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  def field(type, offset, phys),
    do: <<type::signed-32, 64::signed-32, 64::signed-32, offset::signed-32, phys::signed-32,
          phys::signed-32, 0::32, 0::signed-32, 0::32>>

  # DBOS: J JSON, B JSONB, P JSONPATH, N NVARCHAR (4 varying fields).
  def xdesc do
    fs = [field(30, 0, 0), field(31, 1, 1), field(32, 2, 2), field(26, 3, 3)]
    msg("X", <<1::32, 0::32, 0::32, 0::32, 0::32, 4::32, 2::32, 64::32, 4::32>> <> Enum.join(fs))
  end

  def tdesc(cols),
    do: msg("T", <<length(cols)::16>> <>
                   Enum.map_join(cols, fn {n, o} -> n <> <<0, o::signed-32, 4::16, -1::signed-32, 0>> end))

  def var(b) do
    v = <<byte_size(b) + 2::little-16, b::binary>>
    if rem(byte_size(v), 2) == 1, do: v <> <<0>>, else: v
  end

  def yrow(vals) do
    rec = <<0, 0>> <> Enum.map_join(vals, &var/1)
    msg("Y", <<byte_size(rec)::32>> <> rec)
  end

  @cols [{"J", 2652}, {"B", 2653}, {"P", 2654}, {"N", 2530}]

  def table(rows),
    do: msg("P", "") <> tdesc(@cols) <> xdesc() <> Enum.map_join(rows, &yrow/1) <> ctag("SELECT #{length(rows)}")

  def drow(vals) do
    bits = Enum.reduce(0..(length(vals) - 1), 0, fn i, a -> Bitwise.bor(a, Bitwise.bsr(0x80, i)) end)
    msg("D", <<bits>> <> Enum.map_join(vals, fn v -> <<byte_size(v) + 4::signed-32>> <> v end))
  end

  def text(rows), do: msg("P", "") <> tdesc(@cols) <> Enum.map_join(rows, &drow/1) <> ctag("SELECT")

  def script("table"), do: {:send, table([[@l9, @l9, @l9, "n"], [@u8, @u8, @u8, "n"]])}
  def script("text"), do: {:send, text([[@l9, @l9, @l9, "n"], [@u8, @u8, @u8, "n"]])}
  def script("both"), do: {:send, table([[@both, @both, @both, "n"]])}
  def script("badn"), do: {:send, table([["{}", "{}", "{}", <<"caf", 0xE9>>]])}
  def script("SELECT 1"), do: {:send, select1("1")}
  def script("BEGIN"), do: {:send, ctag("BEGIN")}
  def script("ROLLBACK"), do: {:send, ctag("ROLLBACK")}
  def script(_), do: {:send, ctag("SELECT")}

  def err_text({:error, m}) when is_binary(m), do: m
  def err_text(x), do: inspect(x)

  def run do
    Logger.configure(level: :error)
    {port, st} = start(&script/1)

    # 1. The default (auto): UTF-8, else LATIN9, in a table row and a text row.
    {:ok, c} = connect(port)
    check("the default json_encoding is auto", c.json_encoding == :auto, inspect(c.json_encoding))

    for sql <- ["table", "text"] do
      r = SmartWire.query(c, sql)
      check("auto, #{sql} row: LATIN9 bytes read as LATIN9 and UTF-8 bytes as UTF-8, for JSON, JSONB and JSONPATH",
            match?({:ok, %{rows: [[@l9_text, @l9_text, @l9_text, "n"], [@u8, @u8, @u8, "n"]]}}, r), inspect(r))
    end

    r = SmartWire.query(c, "both")
    check("auto: LATIN9 bytes that are also valid UTF-8 read as UTF-8 (the documented limit)",
          match?({:ok, %{rows: [["é", "é", "é", "n"]]}}, r), inspect(r))
    r = SmartWire.query(c, "badn")
    check("NVARCHAR stays strict: invalid UTF-8 is 22021", String.contains?(err_text(r), "22021") and
            String.contains?(err_text(r), "an NVARCHAR value"), inspect(r))
    got = try do {:ok, Enum.to_list(SmartWire.stream(c, "table"))} rescue e -> e end
    check("auto: a stream gives the same values", got == {:ok, [[@l9_text, @l9_text, @l9_text, "n"], [@u8, @u8, @u8, "n"]]},
          inspect(got))
    SmartWire.close(c)

    # 2. latin9: every value decodes as LATIN9, the UTF-8 one too.
    {:ok, c} = connect(port, json_encoding: "LATIN9")
    r = SmartWire.query(c, "table")
    # In LATIN9 the byte 0xBC is U+0152, not the LATIN1 U+00BC.
    u8_as_l9 = for <<b <- @u8>>, into: "", do: <<(if b == 0xBC, do: 0x152, else: b)::utf8>>
    check("latin9: the option forces the LATIN9 decode",
          match?({:ok, %{rows: [[@l9_text, _, _, "n"], [^u8_as_l9, _, _, "n"]]}}, r), inspect(r))
    SmartWire.close(c)

    # 3. utf8: invalid bytes are 22021 under the decode-error rule: the
    # answer is read to its end, no cancel, the connection stays open, and
    # an open transaction is not failed.
    {:ok, c} = connect(port, json_encoding: :utf8)

    for sql <- ["table", "text"] do
      clear(st)
      {:ok, _} = SmartWire.query(c, "BEGIN")
      r = SmartWire.query(c, sql)
      m = err_text(r)
      check("utf8, #{sql} row: LATIN9 bytes are an error with SQLSTATE 22021", match?({:error, _}, r) and
              String.contains?(m, "22021") and String.contains?(m, "column 1 (J)"), m)
      check("utf8, #{sql} row: no cancel request, and the transaction is not failed",
            "CANCEL" not in seen(st) and SmartWire.transaction_status(c) == :active,
            inspect({seen(st), SmartWire.transaction_status(c)}))
      {:ok, _} = SmartWire.query(c, "ROLLBACK")
      r = SmartWire.query(c, "SELECT 1")
      check("utf8, #{sql} row: the connection stays in step", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    end

    SmartWire.close(c)

    # 4. An unknown value is an error before any network I/O.
    n = length(log(st))
    r = connect(port, json_encoding: "utf16")
    check("an unknown json_encoding is refused before any network I/O",
          match?({:error, "invalid json_encoding" <> _}, r) and length(log(st)) == n, inspect(r))

    IO.puts("pass #1063")
  end
end

Json1063Test.run()
