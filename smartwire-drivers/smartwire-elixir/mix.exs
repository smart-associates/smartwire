defmodule SmartWire.MixProject do
  use Mix.Project

  def project do
    [
      app: :smart_wire,
      version: "0.2.10",
      elixir: "~> 1.14",
      description:
        "Smart Associates pure-Elixir driver for IBM Netezza (NPS) — " <>
          "no ODBC, no NIFs, no hex dependencies. Implements the NPS wire " <>
          "protocol over :gen_tcp / :ssl.",
      package: [licenses: ["MIT"], organization: "Smart Associates Limited"],
      # Zero dependencies by design: :crypto/:ssl ship with OTP, so the
      # driver builds fully offline.
      deps: []
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :ssl]]
end
