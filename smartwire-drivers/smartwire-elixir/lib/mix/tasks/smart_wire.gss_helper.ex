defmodule Mix.Tasks.SmartWire.GssHelper do
  @shortdoc "Builds the Kerberos helper program of smart_wire"
  @moduledoc """
  Builds `priv/smartwire-gss-helper` from `c_src/smartwire_gss_helper.c`
  (#1072). The Kerberos login (`kerberos: true`) needs it.

      mix smart_wire.gss_helper

  It needs a C compiler (`$CC`, default `cc`) and, at run time, the GSSAPI
  library of the system. Linux and macOS only.
  """
  use Mix.Task

  @impl true
  def run(_args) do
    root = Path.expand("../../..", __DIR__)
    src = Path.join(root, "c_src/smartwire_gss_helper.c")
    out = Path.join(root, "priv/smartwire-gss-helper")
    cc = System.get_env("CC") || "cc"

    if match?({:win32, _}, :os.type()),
      do: Mix.raise("the Kerberos helper has no Windows build: it needs the GSSAPI library of Linux or macOS")

    File.mkdir_p!(Path.dirname(out))

    case System.cmd(cc, ["-O2", "-Wall", "-o", out, src, "-ldl"], stderr_to_stdout: true) do
      {_, 0} -> Mix.shell().info("built #{out}")
      {text, code} -> Mix.raise("#{cc} failed with exit code #{code}:\n#{text}")
    end
  end
end
