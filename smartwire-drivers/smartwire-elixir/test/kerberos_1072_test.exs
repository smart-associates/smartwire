# Test for #1072: Kerberos login through the helper program, authentication
# code 2 (krb5 sendauth), with mutual authentication required and never a
# password fallback.
#
# Offline: a fake helper (test/support/fake_gss_helper.py, python3) and a
# loopback fake appliance (test/support/scripted_nps.exs). No Kerberos
# library and no ticket are used.
# Run: elixir test/kerberos_1072_test.exs
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")
Code.require_file("../lib/smart_wire.ex", __DIR__)
Code.require_file("support/scripted_nps.exs", __DIR__)

defmodule Kerberos1072Test do
  import ScriptedNps

  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #1072 #{name}")
    else
      IO.puts("FAIL #1072 #{name} #{detail}")
      if System.get_env("KEEP_GOING"), do: nil, else: System.halt(1)
    end
  end

  # One length-prefixed field of the sendauth exchange: the length counts
  # only the bytes after it.
  def read_lp(s) do
    {:ok, <<n::32>>} = :gen_tcp.recv(s, 4, 5_000)
    {:ok, data} = :gen_tcp.recv(s, n, 5_000)
    data
  end

  # The server side of authentication code 2. `opts`: :ack (default 0),
  # :status (default 0), :ap_rep (default the good one). It reports what it
  # read to the test process, and every byte that came after the exchange
  # ended in a refusal.
  def sendauth(test, opts \\ []) do
    fn s ->
      :gen_tcp.send(s, "R" <> <<2::32>>)

      result =
        with a when is_binary(a) <- safe(fn -> read_lp(s) end),
             b when is_binary(b) <- safe(fn -> read_lp(s) end) do
          :gen_tcp.send(s, <<Keyword.get(opts, :ack, 0)>>)

          if Keyword.get(opts, :ack, 0) == 0 do
            ap_req = safe(fn -> read_lp(s) end)
            rep = Keyword.get(opts, :ap_rep, <<0x6F, "good">>)
            :gen_tcp.send(s, <<Keyword.get(opts, :status, 0)::32>>)
            if Keyword.get(opts, :status, 0) == 0, do: :gen_tcp.send(s, <<byte_size(rep)::32>> <> rep)
            {a, b, ap_req}
          else
            {a, b, nil}
          end
        end

      send(test, {:sendauth, result})
      if Keyword.get(opts, :accept, true), do: :ok, else: tail(s, test)
    end
  end

  def safe(fun) do
    fun.()
  rescue
    _ -> :closed
  end

  # What the client sends after the server asked for something: nothing may come.
  def tail(s, test) do
    got =
      case :gen_tcp.recv(s, 0, 500) do
        {:ok, data} -> data
        _ -> ""
      end

    send(test, {:tail, got})
    :closed
  end

  def ask(code, test) do
    fn s ->
      :gen_tcp.send(s, "R" <> <<code::32>> <> if(code in [5, 6], do: "ab", else: ""))
      tail(s, test)
    end
  end

  def got(tag, ms \\ 3_000) do
    receive do
      {^tag, v} -> v
    after
      ms -> :nothing
    end
  end

  def kconnect(port, opts \\ []),
    do: SmartWire.connect([host: "127.0.0.1", port: port, database: "TESTDB", user: "adam", kerberos: true, timeout: 5_000] ++ opts)

  def emsg({:error, m}) when is_binary(m), do: m
  def emsg(other), do: "NO ERROR: " <> inspect(other)

  def run do
    Logger.configure(level: :error)
    me = self()
    helper = Path.expand("support/fake_gss_helper.py", __DIR__)
    File.chmod!(helper, 0o755)
    log = Path.join(System.tmp_dir!(), "sw1072_#{System.pid()}.log")
    File.rm(log)
    System.put_env("FAKE_GSS_LOG", log)
    System.put_env("FAKE_GSS_MODE", "ok")
    Application.put_env(:smart_wire, :gss_helper, helper)

    # 1. The good exchange.
    {port, st} = start(fn _ -> {:send, select1("1")} end, auth_fun: sendauth(me))
    r = kconnect(port)
    {a, b, ap_req} = got(:sendauth)
    check("kerberos: true logs in with the Kerberos exchange", match?({:ok, _}, r), inspect(r))
    check("the two sendauth texts go out with their NUL, each in a field of its own",
          a == "KRB5_SENDAUTH_V1.0" <> <<0>> and b == "netezza" <> <<0>>, inspect({a, b}))
    check("the AP-REQ of the helper goes to the server as it is", ap_req == <<0x6E, "127.0.0.1">>, inspect(ap_req))
    lines = File.read!(log) |> String.split("\n", trim: true)
    check("the helper got the host name, then the AP-REP of the server",
          lines == ["I " <> Base.encode16("127.0.0.1", case: :lower), "R " <> Base.encode16(<<0x6F, "good">>, case: :lower)], inspect(lines))
    {:ok, c} = r
    check("the session works after the login", match?({:ok, %{rows: [["1"]]}}, SmartWire.query(c, "SELECT 1")))
    check("the first statement is still SET CLIENT_VERSION", hd(log(st)) =~ "client_version", inspect(log(st)))
    SmartWire.close(c)

    # 2. Mutual authentication is required: a missing or bad AP-REP is a refusal.
    for {name, opts, want} <- [
          {"a bad AP-REP", [ap_rep: <<0x6F, "evil">>], "failed the mutual authentication check"},
          {"an AP-REP that is empty", [ap_rep: ""], "sent no AP-REP"},
          {"a refused AP-REQ (status 1)", [status: 1], "refused the AP-REQ (status 1)"},
          {"a refused handshake (answer byte 1)", [ack: 1], "refused the sendauth handshake"}
        ] do
      {port, st} = start(fn _ -> {:send, select1("1")} end, auth_fun: sendauth(me, opts))
      r = kconnect(port)
      got(:sendauth)
      check("#{name}: connect/1 is an error: #{want}", emsg(r) =~ want, inspect(r))
      Process.sleep(100)
      check("#{name}: no statement was sent", log(st) == [], inspect(log(st)))
    end

    for mode <- ["die", "maybe"] do
      System.put_env("FAKE_GSS_MODE", mode)
      {port, st} = start(fn _ -> {:send, select1("1")} end, auth_fun: sendauth(me))
      r = kconnect(port)
      got(:sendauth)
      check("a helper that fails at the AP-REP check (#{mode}) is a refusal: the server did not prove its identity",
            emsg(r) =~ "did not prove its identity" and log(st) == [], inspect({r, log(st)}))
    end

    # 3. A helper failure before the first byte: nothing of the exchange is sent.
    for {mode, want} <- [{"noticket", "no Kerberos ticket: run kinit"}, {"garbage", "not an AP-REQ"}] do
      System.put_env("FAKE_GSS_MODE", mode)
      {port, _st} = start(fn _ -> {:send, select1("1")} end, auth_fun: sendauth(me))
      r = kconnect(port)
      check("helper mode #{mode}: the error has the reason: #{want}", emsg(r) =~ want and emsg(r) =~ "sent no login data", inspect(r))
      check("helper mode #{mode}: no sendauth text reached the server", got(:sendauth) == :closed)
    end

    System.put_env("FAKE_GSS_MODE", "ok")

    # 4. Never a password fallback: the server asks for a password login, or
    # accepts with no exchange. The driver refuses and sends nothing.
    for {code, want} <- [{3, "asks for a password login (authentication code 3)"},
                         {5, "asks for a password login (authentication code 5)"},
                         {6, "asks for a password login (authentication code 6)"},
                         {7, "asks for the GSS-API login"}] do
      {port, _st} = start(fn _ -> {:send, select1("1")} end, auth_fun: ask(code, me))
      r = kconnect(port)
      check("kerberos: true and the server #{want}: refused", emsg(r) =~ want and emsg(r) =~ "sends no password", inspect(r))
      check("code #{code}: the client sent no byte after the request", got(:tail) == "")
    end

    {port, st} = start(fn _ -> {:send, select1("1")} end)
    r = kconnect(port)
    check("kerberos: true and a server that accepts with no Kerberos exchange: refused",
          emsg(r) =~ "accepted the login with no Kerberos exchange" and emsg(r) =~ "did not prove its identity", inspect(r))
    Process.sleep(100)
    check("no statement was sent to the server that did not prove its identity", log(st) == [], inspect(log(st)))

    n = length(log(st))
    r = kconnect(port, password: "secret")
    check("kerberos: true with a password is refused before any network I/O",
          emsg(r) =~ "kerberos: true and a password cannot both be given" and length(log(st)) == n, inspect(r))
    check("the password is not in the error text", not (emsg(r) =~ "secret"))
    r = kconnect(port, kerberos: "yes")
    check("kerberos must be a boolean", emsg(SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "u", password: "p", kerberos: "yes")) =~
            "kerberos must be true or false", inspect(r))

    # 5. The server asks for Kerberos and the caller did not: the text names the option.
    {port, _st} = start(fn _ -> {:send, select1("1")} end, auth_fun: ask(2, me))
    r = SmartWire.connect(host: "127.0.0.1", port: port, database: "D", user: "adam", password: "pw", timeout: 5_000)
    check("without kerberos: true, authentication code 2 is an error that names the option",
          emsg(r) =~ "kerberos: true" and emsg(r) =~ "authentication code 2", inspect(r))
    check("the driver sent no password and no Kerberos data", got(:tail) == "")

    # 6. The helper is not installed, or its path is wrong.
    Application.put_env(:smart_wire, :gss_helper, "/nonexistent/smartwire-gss-helper")
    {port, _st} = start(fn _ -> {:send, select1("1")} end, auth_fun: sendauth(me))
    r = kconnect(port)
    check("a configured helper that does not exist is a clear error", emsg(r) =~ "the helper program /nonexistent/smartwire-gss-helper" and
            emsg(r) =~ "does not exist", inspect(r))
    check("and nothing of the exchange is sent", got(:sendauth) == :closed)
    Application.put_env(:smart_wire, :gss_helper, "relative/helper")
    check("a relative helper path is refused", emsg(kconnect(port)) =~ "must be an absolute path")
    Application.delete_env(:smart_wire, :gss_helper)
    System.delete_env("SMARTWIRE_GSS_HELPER")

    case SmartWire.Kerberos.helper_path() do
      {:error, m} ->
        check("no helper installed: the error says how to build it and where the driver looked",
              m =~ "is not installed" and m =~ "c_src/smartwire_gss_helper.c" and m =~ "No password login was tried", m)

      {:ok, p} ->
        IO.puts("note #1072 a helper is installed on this machine (#{p}): the not-installed text was not checked")
    end

    check("the helper path is not a connect option", :gss_helper not in SmartWire.connect_keys() and :kerberos_helper not in SmartWire.connect_keys())
    File.rm(log)
    IO.puts("pass #1072")
  end
end

Kerberos1072Test.run()
