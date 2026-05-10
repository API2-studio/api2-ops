defmodule Api2Promotion.MixProject do
  use Mix.Project

  def project do
    [
      app: :api2_promotion,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Api2Promotion.Application, []}]
  end

  defp deps do
    [
      {:api2_core, in_umbrella: true},
      {:plug_cowboy, "~> 2.7"},
      {:jason, "~> 1.4"}
    ]
  end
end
