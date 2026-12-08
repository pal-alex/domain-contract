defmodule DomainContract.MixProject do
  use Mix.Project

  def project do
    [
      app: :domain_contract,
      version: "4.0.0",
      elixir: "~> 1.18",
      compilers: [:boundary] ++ Mix.compilers() ++ [:domain_contract],
      aliases: [verify: ["format --check-formatted", "compile --warnings-as-errors", "test"]],
      deps: [
        {:boundary, "~> 0.11", runtime: false},
        {:ex_cldr, "~> 2.47.5", only: :test},
        {:phoenix_live_view, "~> 1.1.0", only: :test},
        {:lazy_html, "~> 0.1.0", only: :test}
      ]
    ]
  end

  def cli, do: [preferred_envs: [verify: :test]]
end
