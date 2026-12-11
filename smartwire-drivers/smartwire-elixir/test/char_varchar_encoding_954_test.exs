# Test for #954 (part 3): the connect option :char_varchar_encoding selects
# the decode of CHAR, VARCHAR and VARFIXEDCHAR bytes of a table row (DBOS):
# latin9 (default), latin1 or utf8. NCHAR, NVARCHAR and JSON stay UTF-8.
#   - each spelling (atom or string, case ignored) selects its encoding;
#   - an unknown value returns {:error, _} before any network I/O;
#   - under utf8, bytes that are not UTF-8 give an error that names the
#     column and has SQLSTATE 22021. The driver reads the whole answer first
#     and sends no cancel, so the same connection runs the next statement.
#
# Offline: a loopback fake appliance (test/support/scripted_nps.exs).
# Run: elixir test/char_varchar_encoding_954_test.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule CharVarcharEncoding954Test do
  import ScriptedNps

  # '€uro Š ž œ Ÿ' in LATIN9: 12 bytes, one for each character.
  @l9 <<0xA4, "uro ", 0xA6, " ", 0xB8, " ", 0xBD, " ", 0xBE>>
  @euro "€uro Š ž œ Ÿ"
  @as_latin1 "¤uro ¦ ¸ ½ ¾"
  # (#954) 'caf' and a LATIN1 é (0xE9): not valid UTF-8.
  @bad <<"caf", 0xE9>>

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #954 #{name}")
    else
      IO.puts("FAIL #954 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  # One field of a DBOS 'X' descriptor: 9 int32 values.
  def field(type, size, offset, phys, fixed),
    do: <<type::signed-32, size::signed-32, size::signed-32, offset::signed-32, phys::signed-32,
          phys::signed-32, 0::32, fixed::signed-32, 0::32>>

  # Columns: C CHAR(12) (fixed, at offset 2), V VARCHAR(20) (varying index 0),
  # N NVARCHAR(20) (varying index 1). No null bitmap (nulls_allowed 0).
  @ffs 14
  def xdesc do
    fs = [field(15, 12, 2, 0, 1), field(16, 20, 0, 1, 0), field(26, 20, 1, 2, 0)]
    msg("X", <<1::32, 0::32, 0::32, 0::32, 1::32, 2::32, @ffs::32, 64::32, 3::32>> <> Enum.join(fs))
  end

  def tdesc do
    cols = [{"C", 1042}, {"V", 1043}, {"N", 2530}]
    msg("T", <<length(cols)::16>> <>
               Enum.map_join(cols, fn {n, o} -> n <> <<0, o::signed-32, 4::16, -1::signed-32, 0>> end))
  end

  def var(b) do
    v = <<byte_size(b) + 2::little-16, b::binary>>
    if rem(byte_size(v), 2) == 1, do: v <> <<0>>, else: v
  end

  def yrow(c, v, n) do
    12 = byte_size(c)
    rec = <<0, 0>> <> c <> var(v) <> var(n)
    msg("Y", <<byte_size(rec)::32>> <> rec)
  end

  def rows(list),
    do: msg("P", "") <> tdesc() <> xdesc() <> Enum.map_join(list, fn {c, v, n} -> yrow(c, v, n) end) <>
          ctag("SELECT #{length(list)}")

  def script("l9"), do: {:send, rows([{@l9, @l9, @euro}])}
  def script("u8"), do: {:send, rows([{"café ż €", "café ż €", @euro}])}
  # A good row, the bad row, and one more good row: the driver must read all.
  def script("bad"),
    do: {:send, rows([{"abcdefghijkl", "ok", @euro}, {"abcdefghijkl", @bad, @euro}, {"abcdefghijkl", "z", "z"}])}

  # A text of three statements: the server runs all three.
  def script("INSERT INTO t VALUES (1); bad; INSERT INTO t VALUES (2)"),
    do: {:send, ctag("INSERT 0 1") <> elem(script("bad"), 1) <> ctag("INSERT 0 1")}

  # The bad row, then a server error in the same answer (#954 rule: the
  # server error wins and fails the transaction).
  def script("badE"),
    do: {:send, msg("P", "") <> tdesc() <> xdesc() <> yrow("abcdefghijkl", @bad, @euro) <>
                  err("Field cannot contain null values")}

  def script("BEGIN"), do: {:send, ctag("BEGIN")}
  def script("ROLLBACK"), do: {:send, ctag("ROLLBACK")}
  def script("SELECT 1"), do: {:send, select1("1")}
  def script(_), do: {:send, ctag("SELECT")}

  # Dbos.decode_tuple of one field, as values_457_test.exs does.
  def one(type, size, payload, fixed, enc) do
    d = struct!(SmartWire.Dbos, nulls_allowed: 0, fixed_fields_size: 0, num_fields: 1,
          fields: [%{type: type, size: size, offset: 0, phys: 0, fixed: fixed}])
    [v] = SmartWire.Dbos.decode_tuple(d, <<byte_size(payload)::signed-32, payload::binary>>, 1, enc)
    v
  end

  def unit do
    vb = <<byte_size(@l9) + 2::little-16, @l9::binary>>
    check("CHAR latin9", one(15, 12, @l9, true, :latin9) == @euro)
    check("CHAR latin1", one(15, 12, @l9, true, :latin1) == @as_latin1)
    check("VARCHAR latin9", one(16, 20, vb, false, :latin9) == @euro)
    check("VARCHAR latin1", one(16, 20, vb, false, :latin1) == @as_latin1)
    check("VARFIXEDCHAR latin1 pads to the size", one(21, 14, vb, false, :latin1) == @as_latin1 <> "  ")
    u = "café ż €"
    ub = <<byte_size(u) + 2::little-16, u::binary>>
    check("VARCHAR utf8", one(16, 20, ub, false, :utf8) == u)
    check("CHAR utf8", one(15, byte_size(u), u, true, :utf8) == u)
    # NVARCHAR stays UTF-8 under every encoding.
    for enc <- [:latin9, :latin1, :utf8],
        do: check("NVARCHAR stays UTF-8 under #{enc}", one(26, 20, ub, false, enc) == u)

    raised =
      try do
        one(16, 20, <<6::little-16, @bad::binary>>, false, :utf8)
      rescue
        e in SmartWire.Dbos.CharsetError -> e
      end

    check("invalid UTF-8 raises CharsetError", match?(%SmartWire.Dbos.CharsetError{index: 0}, raised),
          inspect(raised))
  end

  # The connection does not reach the server: nothing waits in the listen queue.
  def no_io(value) do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    res = ScriptedNps.connect(port, char_varchar_encoding: value)
    acc = :gen_tcp.accept(l, 300)
    :gen_tcp.close(l)

    check("unknown value #{inspect(value)} is an error",
          match?({:error, m} when is_binary(m), res) and String.contains?(elem(res, 1), "char_varchar_encoding"),
          inspect(res))
    check("unknown value #{inspect(value)} opens no connection", acc == {:error, :timeout}, inspect(acc))
  end

  def run do
    Logger.configure(level: :error)
    unit()

    {port, st} = start(&script/1)

    {:ok, c} = connect(port)
    check("the default is latin9", c.char_varchar_encoding == :latin9, inspect(c.char_varchar_encoding))
    {:ok, r} = SmartWire.query(c, "l9")
    check("default decode is latin9", r.rows == [[@euro, @euro, @euro]], inspect(r.rows))

    for {v, enc} <- [{"latin9", :latin9}, {"LATIN-9", :latin9}, {"iso-8859-15", :latin9}, {:latin9, :latin9},
                     {"latin1", :latin1}, {"Latin", :latin1}, {"ISO-8859-1", :latin1}, {:latin1, :latin1},
                     {"utf8", :utf8}, {"UTF-8", :utf8}, {:utf8, :utf8}, {:"utf-8", :utf8}] do
      {:ok, c} = connect(port, char_varchar_encoding: v)
      check("#{inspect(v)} selects #{enc}", c.char_varchar_encoding == enc, inspect(c.char_varchar_encoding))

      {sql, want} =
        case enc do
          :latin9 -> {"l9", [[@euro, @euro, @euro]]}
          :latin1 -> {"l9", [[@as_latin1, @as_latin1, @euro]]}
          :utf8 -> {"u8", [["café ż €", "café ż €", @euro]]}
        end

      {:ok, r} = SmartWire.query(c, sql)
      check("#{inspect(v)} decodes CHAR and VARCHAR, NVARCHAR stays UTF-8", r.rows == want, inspect(r.rows))
      SmartWire.close(c)
    end

    for v <- ["latin2", "", "utf16", :ebcdic, 8859, nil], do: no_io(v)

    # Invalid UTF-8 under utf8.
    {:ok, c} = connect(port, char_varchar_encoding: "utf8")
    clear(st)
    res = SmartWire.query(c, "bad")
    check("invalid UTF-8 is an error", match?({:error, _}, res), inspect(res))
    {_, m} = res
    m = if is_binary(m), do: m, else: inspect(m)
    check("the error names the column", String.contains?(m, "column 2 (V)"), m)
    check("the error has SQLSTATE 22021", String.contains?(m, "22021"), m)
    check("the connection stays open", not String.contains?(m, "closed"), m)
    r = SmartWire.query(c, "SELECT 1")
    check("the same connection runs SELECT 1", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    check("no cancel request was sent", "CANCEL" not in seen(st), inspect(seen(st)))

    # The note of #716 ("statement 2 failed; statement 1 ran") would hide
    # that the server also ran statement 3.
    mres = SmartWire.query(c, "INSERT INTO t VALUES (1); bad; INSERT INTO t VALUES (2)")
    mm = case mres do {:error, x} when is_binary(x) -> x; x -> inspect(x) end
    check("a text: the error says that the server ran the whole text",
          String.contains?(mm, "22021") and String.contains?(mm, "the server ran the whole SQL text") and
            not String.contains?(mm, "statement 2 failed"), mm)

    e = try do SmartWire.query!(c, "bad") rescue e in SmartWire.Error -> e end
    check("query! raises SmartWire.Error with sqlstate 22021",
          match?(%SmartWire.Error{sqlstate: "22021"}, e), inspect(e))

    st_res = try do {:rows, Enum.to_list(SmartWire.stream(c, "bad"))} rescue e in SmartWire.Error -> e end
    check("a stream of invalid UTF-8 raises 22021", match?(%SmartWire.Error{sqlstate: "22021"}, st_res),
          inspect(st_res))
    r = SmartWire.query(c, "SELECT 1")
    check("after the stream, the connection runs SELECT 1", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    check("no cancel request after the stream", "CANCEL" not in seen(st), inspect(seen(st)))
    # (#954 rule) A caller that stops before the bad row gets no error.
    took = try do {:ok, Enum.take(SmartWire.stream(c, "bad"), 1)} rescue e -> e end
    check("a stream that stops before the bad row gets no error",
          match?({:ok, [["abcdefghijkl", "ok", @euro]]}, took), inspect(took))
    r = SmartWire.query(c, "SELECT 1")
    check("after the early stop, the connection runs SELECT 1", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    got = Agent.start_link(fn -> [] end) |> elem(1)
    st_res2 = try do
      SmartWire.stream(c, "bad") |> Enum.each(fn row -> Agent.update(got, &[row | &1]) end)
      :no_error
    rescue
      e in SmartWire.Error -> e
    end
    check("a stream gives the rows before the bad row, then 22021",
          Agent.get(got, & &1) == [["abcdefghijkl", "ok", @euro]] and
            match?(%SmartWire.Error{sqlstate: "22021"}, st_res2), inspect({Agent.get(got, & &1), st_res2}))

    # (#954 rule) A decode error does not fail an open transaction.
    {:ok, _} = SmartWire.query(c, "BEGIN")
    tb = SmartWire.query(c, "bad")
    check("in a transaction: the decode error is 22021", match?({:error, _}, tb), inspect(tb))
    r = SmartWire.query(c, "SELECT 1")
    check("the transaction is not failed by a decode error", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))

    # (#954 rule) A server error after the bad row: the server text and its
    # SQLSTATE win, and the transaction is failed.
    se = try do SmartWire.query!(c, "badE") rescue e in SmartWire.Error -> e end
    check("a server error in the rest keeps the server SQLSTATE 23502",
          match?(%SmartWire.Error{sqlstate: "23502"}, se) and String.contains?(se.message, "Field cannot contain null"),
          inspect(se))
    r = SmartWire.query(c, "SELECT 1")
    check("then the transaction is failed (25P02)",
          match?({:error, m} when is_binary(m), r) and String.contains?(elem(r, 1), "25P02"), inspect(r))
    {:ok, _} = SmartWire.query(c, "ROLLBACK")
    sse = try do Enum.to_list(SmartWire.stream(c, "badE")) rescue e in SmartWire.Error -> e end
    check("a stream with a server error in the rest raises the server SQLSTATE",
          match?(%SmartWire.Error{sqlstate: "23502"}, sse), inspect(sse))
    r = SmartWire.query(c, "SELECT 1")
    check("SELECT 1 after the server error", match?({:ok, %{rows: [["1"]]}}, r), inspect(r))
    check("no cancel request in the transaction checks", "CANCEL" not in seen(st), inspect(seen(st)))
    SmartWire.close(c)

    # The same bytes under latin9 are no error (0xE9 is é).
    {:ok, c} = connect(port)
    {:ok, r} = SmartWire.query(c, "bad")
    check("latin9 reads the same bytes", Enum.at(Enum.at(r.rows, 1), 1) == "café", inspect(r.rows))
    SmartWire.close(c)
  end
end

CharVarcharEncoding954Test.run()
