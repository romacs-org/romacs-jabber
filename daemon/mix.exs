defmodule RomacsJabber.MixProject do
  use Mix.Project

  def project do
    [
      app: :romacs_jabber,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :ssl, :crypto, :inets, :public_key],
      mod: {RomacsJabber.Application, []}
    ]
  end

  defp deps do
    [
      {:saxy, "~> 1.6"},
      {:exqlite, "~> 0.30"}
    ]
  end

  defp releases do
    [
      romacs_jabber: [
        include_executables_for: [:unix],
        steps: [:assemble]
      ]
    ]
  end
end
