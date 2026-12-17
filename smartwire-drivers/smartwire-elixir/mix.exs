defmodule SmartWire.MixProject do
  use Mix.Project

  def project do
    [
      app: :smart_wire,
      version: "0.2.15",
      elixir: "~> 1.14",
      description:
        "Smart Associates pure-Elixir driver for IBM Netezza (NPS) — " <>
          "no ODBC, no NIFs, no hex dependencies. Implements the NPS wire " <>
          "protocol over :gen_tcp / :ssl.",
      # priv holds the two data files that the driver reads (session settings
      # and catalog queries); c_src holds the Kerberos helper (#1072), which
      # `mix smart_wire.gss_helper` builds.
      package: [licenses: ["MIT"],
                links: %{"GitHub" => "https://github.com/smart-associates/smartwire"},
                files: ["lib", "priv/*.json", "c_src", "mix.exs", "README.md",
                        "LICENSE", "NOTICE"]],
      # The core driver has no dependencies: :crypto/:ssl ship with OTP, so
      # it builds fully offline. (#987) The DBConnection layer
      # (SmartWire.Protocol, SmartWire.DB) compiles only when the application
      # adds db_connection, and its typed NUMERIC values need decimal. Both
      # are optional: an application that does not use the layer gets
      # neither.
      deps: [
        {:db_connection, "~> 2.7", optional: true},
        {:decimal, ">= 3.2.1 and < 4.0.0", optional: true}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :ssl]]
end
