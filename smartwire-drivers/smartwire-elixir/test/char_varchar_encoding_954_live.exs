# Live #954 (part 3): the connect option :char_varchar_encoding. Creates the
# tables I954_ENC and I954_UTF8 and drops them at the end. Small queries only
# (NPS 7.2).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. elixir test/char_varchar_encoding_954_live.exs
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)

defmodule Live954 do
  @euro "€uro Š ž œ Ÿ"
  @as_latin1 "¤uro ¦ ¸ ½ ¾"
  # The UTF-8 bytes of 'café ż €', one chr() for each byte, in a VARCHAR.
  @utf8_sql "'caf' || chr(195) || chr(169) || ' ' || chr(197) || chr(188) || ' ' || " <>
              "chr(226) || chr(130) || chr(172)"

  def check(tag, name, ok?, detail) do
    IO.puts("#{if ok?, do: "ok  ", else: "FAIL"} #{tag} #{name}#{if ok?, do: "", else: ": " <> detail}")
    if ok?, do: 0, else: 1
  end

  def conn(h, db, user, pw, opts \\ []) do
    {:ok, c} = SmartWire.connect([host: h, database: db, user: user, password: pw] ++ opts)
    c
  end

  def run_host(tag, h, db, user, pw) do
    c = conn(h, db, user, pw)

    try do
      for t <- ["I954_ENC", "I954_UTF8"], do: SmartWire.execute(c, "DROP TABLE #{t} IF EXISTS")
      {:ok, _} = SmartWire.execute(c, "CREATE TABLE I954_ENC (v VARCHAR(20), c CHAR(12), n NVARCHAR(20)) DISTRIBUTE ON RANDOM")
      {:ok, _} = SmartWire.execute(c, "INSERT INTO I954_ENC VALUES ('#{@euro}', '#{@euro}', '#{@euro}')")
      {:ok, _} = SmartWire.execute(c, "CREATE TABLE I954_UTF8 (v VARCHAR(40)) DISTRIBUTE ON RANDOM")
      {:ok, _} = SmartWire.execute(c, "INSERT INTO I954_UTF8 VALUES (#{@utf8_sql})")
      sel = "SELECT v, c, n FROM I954_ENC"

      r9 = SmartWire.query(c, sel)
      f = check(tag, "latin9 (default) unchanged", match?({:ok, %{rows: [[@euro, @euro, @euro]]}}, r9), inspect(r9))

      c1 = conn(h, db, user, pw, char_varchar_encoding: "latin1")
      r1 = SmartWire.query(c1, sel)
      f = f + check(tag, "latin1: VARCHAR/CHAR #{@as_latin1}, NVARCHAR unchanged",
                    match?({:ok, %{rows: [[@as_latin1, @as_latin1, @euro]]}}, r1), inspect(r1))
      SmartWire.close(c1)

      cu = conn(h, db, user, pw, char_varchar_encoding: :"UTF-8")
      ru = SmartWire.query(cu, sel)
      f = f + check(tag, "utf8 on LATIN9 bytes is an error with 22021 that names the column",
                    match?({:error, m} when is_binary(m), ru) and String.contains?(elem(ru, 1), "22021") and
                      String.contains?(elem(ru, 1), "column 1") and not String.contains?(elem(ru, 1), "closed"),
                    inspect(ru))
      s1 = SmartWire.query(cu, "SELECT 1")
      f = f + check(tag, "SELECT 1 on the same connection", match?({:ok, %{rows: [["1"]]}}, s1), inspect(s1))
      sq = try do {:rows, Enum.to_list(SmartWire.stream(cu, sel))} rescue e in SmartWire.Error -> e end
      f = f + check(tag, "a stream raises SmartWire.Error 22021", match?(%SmartWire.Error{sqlstate: "22021"}, sq), inspect(sq))
      s2 = SmartWire.query(cu, "SELECT 1")
      f = f + check(tag, "SELECT 1 after the stream", match?({:ok, %{rows: [["1"]]}}, s2), inspect(s2))
      # (#954 rule) A decode error does not fail an open transaction.
      {:ok, _} = SmartWire.execute(cu, "BEGIN")
      tb = SmartWire.query(cu, sel)
      t1 = SmartWire.query(cu, "SELECT 1")
      {:ok, _} = SmartWire.execute(cu, "ROLLBACK")
      f = f + check(tag, "in a transaction: 22021, then SELECT 1 works (no 25P02)",
                    match?({:error, _}, tb) and match?({:ok, %{rows: [["1"]]}}, t1), inspect({tb, t1}))
      # (#954 rule) A stream that stops before the bad row gets no error.
      two = "SELECT v FROM (SELECT 1 AS k, 'abc'::VARCHAR(20) AS v FROM I954_UTF8 " <>
              "UNION ALL SELECT 2, v FROM I954_ENC) x ORDER BY k"
      tk = try do {:ok, Enum.take(SmartWire.stream(cu, two), 1)} rescue e -> e end
      f = f + check(tag, "a stream that stops before the bad row gets no error", match?({:ok, [["abc"]]}, tk), inspect(tk))
      tl = try do {:ok, Enum.to_list(SmartWire.stream(cu, two))} rescue e in SmartWire.Error -> e end
      f = f + check(tag, "the full stream raises 22021", match?(%SmartWire.Error{sqlstate: "22021"}, tl), inspect(tl))
      s3 = SmartWire.query(cu, "SELECT 1")
      f = f + check(tag, "SELECT 1 after the streams", match?({:ok, %{rows: [["1"]]}}, s3), inspect(s3))
      rn = SmartWire.query(cu, "SELECT n FROM I954_ENC")
      f = f + check(tag, "utf8: NVARCHAR stays UTF-8", match?({:ok, %{rows: [[@euro]]}}, rn), inspect(rn))
      r8 = SmartWire.query(cu, "SELECT v, length(v) FROM I954_UTF8")
      f = f + check(tag, "utf8 reads the UTF-8 bytes as 'café ż €'",
                    match?({:ok, %{rows: [["café ż €", "12"]]}}, r8), inspect(r8))
      SmartWire.close(cu)
      f
    after
      for t <- ["I954_ENC", "I954_UTF8"] do
        d = SmartWire.execute(c, "DROP TABLE #{t} IF EXISTS")
        IO.puts("#{tag} drop #{t}: #{inspect(d)}")
      end

      SmartWire.close(c)
    end
  end
end

hosts = (System.get_env("SMARTWIRE_TEST_HOSTS") || "") |> String.split(",", trim: true)
user = System.get_env("SMARTWIRE_TEST_USER")
pw = System.get_env("SMARTWIRE_TEST_PASSWORD")
db = System.get_env("SMARTWIRE_TEST_DB")

if hosts == [] or is_nil(user) or is_nil(pw) or is_nil(db) do
  IO.puts("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB")
  System.halt(2)
end

Logger.configure(level: :error)

fails =
  hosts
  |> Enum.with_index(1)
  |> Enum.map(fn {h, i} -> Live954.run_host("host#{i}", h, db, user, pw) end)
  |> Enum.sum()

System.halt(if fails == 0, do: 0, else: 1)
