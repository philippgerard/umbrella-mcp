defmodule Mcp.MixProject do
  use Mix.Project

  def project do
    [
      app: :mcp,
      version: "1.0.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      test_coverage: [tool: ExCoveralls],
      aliases: aliases(),
      deps: deps()
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Mcp.Application, []},
      # :xmerl (OTP) — CalDAV multistatus XML parsing in Mcp.Caldav.
      extra_applications: [:logger, :runtime_tools, :xmerl]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:dns_cluster, "~> 0.3.1"},
      {:phoenix_pubsub, "~> 2.1"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, ">= 0.0.0"},
      # Inspector opens independent OS-enforced read-only SQLite handles.
      {:exqlite, "~> 0.37"},
      {:jason, "~> 1.2"},
      # Anubis conditionally compiles its HTTP Plug transport. Keep Plug direct here so
      # compiling the core app first cannot leave the shared umbrella build incomplete.
      # 1.21 fixes CVE-2026-155471 and separates multipart file and field limits.
      {:plug, "~> 1.21"},
      {:anubis_mcp, "~> 2.2"},
      {:oban, "~> 2.18"},
      # Private provider traffic mirrors Finch 0.25's HTTP/1 checkout ownership
      # seam so credentials never enter Finch request telemetry. Re-audit before
      # moving to a different Finch compatibility line.
      {:finch, "~> 0.25.0"},
      # Already a Finch runtime dependency; declared directly because the private
      # transport performs the telemetry-safe pool checkout itself.
      {:nimble_pool, "~> 1.1"},
      # Inspector's archived-photo GET bypasses Finch telemetry while retaining
      # ExAws signing, using one bounded, absolute-deadline Mint connection.
      {:mint, "~> 1.9"},
      {:plug_crypto, "~> 2.1"},
      {:tz, "~> 0.28"},
      {:wax_, "~> 0.6"},
      {:image, "~> 1.3"},
      # SMTP send (Email context, §10.3) — pure Erlang client + :mimemail MIME
      # builder; no NIF, builds on arm64. Used only by Mcp.Email.Smtp.
      {:gen_smtp, "~> 1.2"},
      # Encrypted secrets store (Settings) — AES-256-GCM at-rest for app
      # credentials, with key rotation. Pure Elixir, arm64-safe.
      {:cloak, "~> 1.1"},
      {:cloak_ecto, "~> 1.3"},
      # S3-compatible object storage for the food-photo archiver (offload old
      # photos off the volume). Finch-backed PUT/HEAD plus a private Mint GET;
      # no hackney.
      {:ex_aws, "~> 2.5"},
      {:ex_aws_s3, "~> 2.5"},
      {:sweet_xml, "~> 0.7"},
      # Test coverage measurement (CI) — per-module + total line coverage.
      {:excoveralls, "~> 0.18", only: :test}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run #{__DIR__}/priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
