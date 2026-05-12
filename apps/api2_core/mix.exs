defmodule Api2Core.MixProject do
  use Mix.Project

  def project do
    [
      app: :api2_core,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Api2Core.Application, []}]
  end

  defp deps do
    [
      {:ecto_sql, "~> 3.9"},
      {:postgrex, ">= 0.0.0"},
      {:jason, "~> 1.4"}
    ]
  end
end
