defmodule Mcp.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "1.0.0",
      start_permanent: Mix.env() == :prod,
      test_coverage: [tool: ExCoveralls],
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      listeners: [Phoenix.CodeReloader],
      hex: [
        # Unfixed Cloak advisories that do not reach this app's configuration.
        # Mcp.Vault uses only Cloak.Ciphers.AES.GCM (no AES-CTR), and the only
        # Cloak Ecto field is Cloak.Ecto.Binary (no PBKDF2). Rationale and
        # removal conditions: docs/wiki/Security-Model.md and TESTING.md.
        ignore_advisories: ["CVE-2026-95105", "CVE-2026-94206"]
      ]
    ]
  end

  defp releases do
    [
      mcp: [
        applications: [mcp: :permanent, mcp_web: :permanent]
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        precommit: :test,
        coveralls: :test,
        "coveralls.html": :test,
        "coveralls.json": :test,
        "coveralls.github": :test
      ]
    ]
  end

  # Dependencies can be Hex packages:
  #
  #   {:mydep, "~> 0.3.0"}
  #
  # Or git/path repositories:
  #
  #   {:mydep, git: "https://github.com/elixir-lang/mydep.git", tag: "0.1.0"}
  #
  # Type "mix help deps" for more examples and options.
  #
  # Dependencies listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp deps do
    [
      # Required to run "mix format" on ~H/.heex files from the umbrella root
      {:phoenix_live_view, ">= 0.0.0"},
      # Aggregates per-app coverage when `mix coveralls` runs at the umbrella root
      {:excoveralls, "~> 0.18", only: :test},
      # Phoenix-focused static analysis (see TESTING.md). Hex itself provides the
      # advisory audit via `mix hex.audit`, so no separate audit dependency is needed.
      # Dev/test only — never compiled into the release.
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  #
  # Aliases listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp aliases do
    [
      # Resolve umbrella dependencies once, then run each app's remaining setup.
      setup: [
        "deps.get",
        "do --app mcp ecto.setup",
        "assets.setup",
        "do --app mcp_web assets.build"
      ],
      # asset build delegates to the web app (umbrella has no assets of its own)
      "assets.setup": ["do --app mcp_web assets.setup"],
      "assets.deploy": ["do --app mcp_web assets.deploy"],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end
end
