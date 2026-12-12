defmodule SmartWire.Kerberos do
  @moduledoc """
  The Kerberos side of the login (#1072), through a helper program.

  Erlang and Elixir have no maintained GSSAPI initiator that reads an MIT
  ticket cache. So the driver starts `smartwire-gss-helper` (the C source is
  in `c_src/` of the package) as a Port. The helper makes the AP-REQ with the
  system GSSAPI library and the ticket cache of the user (`KRB5CCNAME`), and
  it checks the AP-REP of the server. The driver sends and receives the
  tokens on its own socket. No password is used at any step.

  The driver finds the helper in this order, and takes the first that exists:

  1. the application setting `config :smart_wire, gss_helper: "/abs/path"`;
  2. the environment variable `SMARTWIRE_GSS_HELPER` (an absolute path);
  3. `priv/smartwire-gss-helper` of the `:smart_wire` application
     (`mix smart_wire.gss_helper` builds it there);
  4. `/usr/local/libexec/smartwire/smartwire-gss-helper`, then
     `/usr/libexec/smartwire/smartwire-gss-helper`.

  WHY no connect option and no search in `PATH`: a connect option often
  comes from a connection text of another party, and it must never choose a
  program that the driver runs.

  Build: `cc -O2 -o smartwire-gss-helper c_src/smartwire_gss_helper.c -ldl`.
  Linux and macOS only: the helper has no SSPI part for Windows.
  """

  @name "smartwire-gss-helper"
  @wait_ms 30_000
  @max_token 1024 * 1024

  @doc "The path of the helper, or `{:error, message}` that says where the driver looked."
  def helper_path do
    priv =
      case :code.priv_dir(:smart_wire) do
        dir when is_list(dir) -> Path.join(List.to_string(dir), @name)
        _ -> nil
      end

    configured = [
      {"the application setting :gss_helper", Application.get_env(:smart_wire, :gss_helper)},
      {"SMARTWIRE_GSS_HELPER", System.get_env("SMARTWIRE_GSS_HELPER")}
    ]

    # A configured path that is wrong is an error: the driver does not go on
    # to another helper in silence.
    case Enum.find(configured, fn {_, p} -> p not in [nil, ""] end) do
      {what, p} ->
        cond do
          not is_binary(p) or Path.type(p) != :absolute -> {:error, "Kerberos: #{what} must be an absolute path, got #{inspect(p)}"}
          not File.regular?(p) -> {:error, "Kerberos: the helper program #{p} (#{what}) does not exist"}
          true -> {:ok, p}
        end

      nil ->
        candidates =
          Enum.reject([priv, "/usr/local/libexec/smartwire/" <> @name, "/usr/libexec/smartwire/" <> @name], &is_nil/1)

        case Enum.find(candidates, &File.regular?/1) do
          nil ->
            {:error,
             "Kerberos: the helper program #{@name} is not installed. Build it from c_src/smartwire_gss_helper.c " <>
               "of the smart_wire package (mix smart_wire.gss_helper, or: cc -O2 -o #{@name} " <>
               "c_src/smartwire_gss_helper.c -ldl) and set config :smart_wire, gss_helper: \"/abs/path\" or " <>
               "SMARTWIRE_GSS_HELPER. The driver looked in: #{Enum.join(candidates, ", ")}. " <>
               "No password login was tried"}

          p ->
            {:ok, p}
        end
    end
  end

  @doc """
  Start the helper and get the bare AP-REQ for the service `netezza@host`.
  `{:ok, port, ap_req}` or `{:error, message}`. The caller must call
  `verify/2` or `close/1`.
  """
  def start(host) when is_binary(host) do
    cond do
      match?({:win32, _}, :os.type()) ->
        {:error, "Kerberos: the helper program has no Windows (SSPI) part; this driver has Kerberos login on Linux and macOS only"}

      host == "" or byte_size(host) > 255 or String.contains?(host, <<0>>) or not String.printable?(host) ->
        {:error, "Kerberos: the host name #{inspect(host)} cannot be a service name"}

      true ->
        with {:ok, path} <- helper_path() do
          port =
            try do
              Port.open({:spawn_executable, String.to_charlist(path)}, [:binary, {:packet, 4}, :exit_status, :use_stdio, args: []])
            rescue
              e -> {:error, "Kerberos: cannot start the helper program #{path}: #{Exception.message(e)}"}
            end

          case port do
            {:error, _} = e ->
              e

            port ->
              case call(port, "I" <> host) do
                {:ok, <<"T", 0x6E, rest::binary>>} when byte_size(rest) < @max_token ->
                  {:ok, port, <<0x6E, rest::binary>>}

                {:ok, <<"E", text::binary>>} ->
                  close(port)
                  {:error, "Kerberos: " <> printable(text)}

                {:ok, _other} ->
                  close(port)
                  {:error, "Kerberos: the helper program gave an answer that is not an AP-REQ"}

                {:error, why} ->
                  close(port)
                  {:error, "Kerberos: the helper program #{path} #{why}"}
              end
          end
        end
    end
  end

  @doc """
  Check the AP-REP of the server: `:ok` only when the helper says that the
  mutual authentication is complete. Every other answer, a helper that
  stops, and a helper that does not answer are an error. The helper is
  closed in every case.
  """
  def verify(port, ap_rep) when is_binary(ap_rep) do
    res =
      case call(port, "R" <> ap_rep) do
        {:ok, "O"} -> :ok
        {:ok, <<"E", text::binary>>} -> {:error, "Kerberos: " <> printable(text)}
        {:ok, _} -> {:error, "Kerberos: the helper program gave an unknown answer to the AP-REP; the server did not prove its identity"}
        {:error, why} -> {:error, "Kerberos: the helper program #{why}; the server did not prove its identity"}
      end

    close(port)
    res
  end

  @doc "Stop the helper. Safe to call twice."
  def close(port) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    # Drop a late message of the port, so that it does not stay in the
    # mailbox of the caller.
    receive do
      {^port, _} -> :ok
    after
      0 -> :ok
    end

    :ok
  end

  defp call(port, body) do
    try do
      Port.command(port, body)

      receive do
        {^port, {:data, data}} -> {:ok, data}
        {^port, {:exit_status, code}} -> {:error, "stopped with exit status #{code}"}
      after
        @wait_ms -> {:error, "gave no answer in #{div(@wait_ms, 1000)} s"}
      end
    rescue
      ArgumentError -> {:error, "is not running"}
    end
  end

  defp printable(text) do
    t = if String.valid?(text), do: text, else: inspect(text)
    t |> String.replace(~r/[\x00-\x1f]+/, " ") |> String.slice(0, 900)
  end
end
