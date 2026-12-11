# A loopback fake NPS appliance whose answers a test scripts per SQL text
# (#254, #282, #273). Plain-script convention (no ExUnit dependency).
#
# The script is a function of the SQL text. It returns one action:
#   {:send, bytes}             send the answer (the script adds the 'Z')
#   {:send_close, bytes}       send the bytes, then close the socket
#   {:delay, ms, bytes}        wait, then send the answer (for a timeout)
#   {:exchange, bytes, fun}    send the bytes (no 'Z'), then call fun.(socket); the
#                              fun reads the client and sends what it wants (#292)
# Session "set ..." statements get "SET VARIABLE" and 'Z' without the script.
# log/1 lists every statement in order, the "set ..." statements too (#1024).
# The option :fail_set (a text prefix) answers a "set ..." statement that
# starts with it with an error.
# The option :auth replaces the answer to the login; the server then waits
# :hold ms (default 200) and closes. The option :auth_fun runs a function on
# the socket before the answer to the login (a Kerberos exchange, #1072). The option :refuse_op (an HSV2 opcode,
# such as 2 for the database) answers that step with :refuse_bytes and
# closes.
defmodule ScriptedNps do
  def msg(t, body \\ ""), do: t <> <<0xFF, 0xFF, 0xFF, 0xFF, byte_size(body)::32>> <> body
  def ctag(t), do: msg("C", t <> <<0>>)
  def notice(t), do: msg("N", "NOTICE:  " <> t <> "\n" <> <<0>>)
  def err(t), do: msg("E", "ERROR:  " <> t <> "\n" <> <<0>>)
  def z, do: msg("Z")

  def select1(value) do
    msg("P", "") <>
      msg("T", <<1::16>> <> "A" <> <<0, 23::signed-32, 4::16, -1::signed-32, 0>>) <>
      msg("D", <<0x80, byte_size(value) + 4::signed-32>> <> value) <> ctag("SELECT")
  end

  def start(script, opts \\ []) do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    {:ok, st} = Agent.start(fn -> %{seen: [], log: [], script: script, opts: opts} end)
    spawn(fn -> accept(l, st) end)
    {port, st}
  end

  def seen(st), do: Agent.get(st, &Enum.reverse(&1.seen))
  def log(st), do: Agent.get(st, &Enum.reverse(&1.log))
  def clear(st), do: Agent.update(st, &%{&1 | seen: []})
  def script(st, fun), do: Agent.update(st, &%{&1 | script: fun})

  def connect(port, opts \\ []) do
    SmartWire.connect(
      [host: "127.0.0.1", port: port, database: "TESTDB", user: "u", password: "p"] ++ opts
    )
  end

  defp accept(l, st) do
    case :gen_tcp.accept(l, 60_000) do
      {:ok, s} ->
        pid = spawn(fn -> main(s, st) end)
        :gen_tcp.controlling_process(s, pid)
        accept(l, st)

      _ ->
        :ok
    end
  end

  defp main(s, st) do
    {:ok, head} = :gen_tcp.recv(s, 8, 30_000)

    case head do
      <<16::signed-32, 80_877_102::signed-32>> ->
        {:ok, _} = :gen_tcp.recv(s, 8, 5_000)
        Agent.update(st, &%{&1 | seen: ["CANCEL" | &1.seen]})
        :gen_tcp.close(s)

      _ ->
        opts = Agent.get(st, & &1.opts)

        if login(s, head, opts) == :refused do
          Process.sleep(200)
          :gen_tcp.close(s)
        else
          answer_login(s, st, opts)
        end
    end
  end

  defp answer_login(s, st, opts) do
    # The option :auth_fun (#1072) runs an authentication exchange of its own
    # on the socket first. :ok goes on with the normal answer; any other
    # result closes the socket.
    pre =
      case Keyword.get(opts, :auth_fun) do
        nil -> :ok
        fun -> fun.(s)
      end

    case if(pre == :ok, do: Keyword.get(opts, :auth), else: :closed) do
      :closed ->
        :gen_tcp.close(s)

      nil ->
        # The option :no_key leaves out the 'K' (BackendKeyData) message.
        key = if Keyword.get(opts, :no_key), do: "", else: msg("K", <<1::signed-32, 2::signed-32>>)
        # A client that refused the login has closed the socket already.
        if :gen_tcp.send(s, "R" <> <<0::32>> <> key <> z()) == :ok, do: loop(s, st, "")

      bytes ->
        :gen_tcp.send(s, "R" <> <<0::32>> <> bytes)
        Process.sleep(Keyword.get(opts, :hold, 200))
        :gen_tcp.close(s)
    end
  end

  defp login(s, buf, opts) do
    buf =
      if byte_size(buf) < 4,
        do: buf <> elem(:gen_tcp.recv(s, 4 - byte_size(buf), 30_000), 1),
        else: buf

    <<n::32, rest::binary>> = buf

    {:ok, more} =
      if n - 4 - byte_size(rest) > 0,
        do: :gen_tcp.recv(s, n - 4 - byte_size(rest), 30_000),
        else: {:ok, ""}

    <<op::16, _::binary>> = rest <> more

    cond do
      op == 1000 ->
        :ok

      op == Keyword.get(opts, :refuse_op) ->
        :gen_tcp.send(s, Keyword.fetch!(opts, :refuse_bytes))
        :refused

      true ->
        :gen_tcp.send(s, "N")
        login(s, "", opts)
    end
  end

  defp loop(s, st, buf) do
    case :binary.match(buf, <<0>>) do
      {i, 1} when byte_size(buf) > 5 ->
        <<"P", _::binary-size(4), sql::binary-size(i - 5), 0, rest::binary>> = buf

        Agent.update(st, &%{&1 | log: [sql | &1.log]})
        fail = Keyword.get(Agent.get(st, & &1.opts), :fail_set)

        if String.starts_with?(sql, "set ") do
          if fail && String.starts_with?(sql, fail),
            do: :gen_tcp.send(s, err("not a valid option name") <> z()),
            else: :gen_tcp.send(s, ctag("SET VARIABLE") <> z())

          loop(s, st, rest)
        else
          Agent.update(st, &%{&1 | seen: [sql | &1.seen]})

          case Agent.get(st, & &1.script).(sql) do
            {:send, bytes} ->
              :gen_tcp.send(s, bytes <> z())
              loop(s, st, rest)

            {:delay, ms, bytes} ->
              Process.sleep(ms)
              :gen_tcp.send(s, bytes <> z())
              loop(s, st, rest)

            {:exchange, bytes, fun} ->
              :gen_tcp.send(s, bytes)
              fun.(s)
              loop(s, st, rest)

            {:send_close, bytes} ->
              :gen_tcp.send(s, bytes)
              :gen_tcp.close(s)
          end
        end

      _ ->
        case :gen_tcp.recv(s, 0, 60_000) do
          {:ok, more} -> loop(s, st, buf <> more)
          _ -> :ok
        end
    end
  end
end
