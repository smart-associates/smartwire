# Test for #336: on Windows the TCP keepalive tuning cannot be set, so the
# driver falls back to the OS timers. That fallback must print one warning. It
# must not stay silent. The warning comes once per VM, not per connection.
# Offline: no network. It calls keepalive_options/2 with a fake OS tuple.
Code.require_file("../lib/smart_wire/dbos.ex", __DIR__)
Code.require_file("../lib/smart_wire.ex", __DIR__)
# (#1073) No session file of this machine can reach the test.
System.put_env("SMARTWIRE_SESSION_MACHINE_FILE", "")
System.put_env("SMARTWIRE_SESSION_USER_FILE", "")

defmodule KeepaliveWinWarn336Test do
  def check(name, ok?, detail \\ "") do
    if ok? do
      IO.puts("ok #336 #{name}")
    else
      IO.puts("FAIL #336 #{name} #{detail}")
      System.halt(1)
    end
  end

  # A :logger handler that forwards each warning to the test process.
  defmodule Cap do
    def log(%{level: :warning, msg: msg}, _config) do
      text =
        case msg do
          {:string, s} -> IO.iodata_to_binary(s)
          {:report, r} -> inspect(r)
          {fmt, args} -> :io_lib.format(fmt, args) |> IO.iodata_to_binary()
        end

      send(:keepalive_336_test, {:warn, text})
    end

    def log(_event, _config), do: :ok
  end

  def warnings do
    receive do
      {:warn, t} -> [t | warnings()]
    after
      200 -> []
    end
  end

  def run do
    Process.register(self(), :keepalive_336_test)
    :ok = :logger.add_handler(:keepalive_336_cap, Cap, %{level: :warning})
    Logger.configure(level: :warning)

    # 1. Windows: the call still returns the options (SO_KEEPALIVE only).
    {:ok, opts1} = SmartWire.keepalive_options([], {:win32, :nt})
    check("windows keeps SO_KEEPALIVE", opts1 == [keepalive: true], inspect(opts1))
    w1 = warnings()
    check("windows prints one warning", length(w1) == 1, inspect(w1))
    check("warning names the OS and the fallback",
      Enum.any?(w1, &(&1 =~ "keepalive" and &1 =~ "Windows" and &1 =~ "OS default")), inspect(w1))

    # 2. A second Windows connection: no second warning.
    {:ok, _} = SmartWire.keepalive_options([], {:win32, :nt})
    check("second windows connection is silent", warnings() == [])

    # 3. Linux: no warning at all.
    {:ok, _} = SmartWire.keepalive_options([], {:unix, :linux})
    check("linux prints no warning", warnings() == [])

    # 4. Keepalive off on Windows: nothing was asked, so no warning.
    :persistent_term.erase({SmartWire, :win_keepalive_warned})
    {:ok, []} = SmartWire.keepalive_options([tcp_keepalive: false], {:win32, :nt})
    check("keepalive off prints no warning", warnings() == [])

    IO.puts("[OK] keepalive_windows_warn_336_test")
  end
end

KeepaliveWinWarn336Test.run()
