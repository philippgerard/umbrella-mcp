defmodule Mix.Tasks.Mcp.Health.Replay.Production do
  use Mix.Task

  @shortdoc "Replay live Health data inside the isolated production job"
  # Loading app.config would execute the normal production runtime config and
  # therefore demand the live service's credentials. The isolated job loads the
  # compiled :mcp application metadata itself without starting the application.
  @requirements []

  @switches [as_of: :string, timezone: :string, help: :boolean]
  @aliases [t: :timezone, h: :help]

  @impl Mix.Task
  def run(arguments) do
    case parse(arguments) do
      {:ok, %{as_of: as_of, timezone: timezone}} ->
        case Mcp.Health.Replay.Production.run(as_of, timezone) do
          {:ok, report} ->
            Mix.shell().info(Jason.encode!(report))

          {:error, %{"report" => report, "code" => code}} ->
            Mix.shell().error(Jason.encode!(report))
            Mix.raise("production health replay failed: #{code}")

          {:error, %{"code" => code}} ->
            Mix.raise("production health replay failed: #{code}")

          {:error, _reason} ->
            Mix.raise("production health replay failed: production_replay_failed")
        end

      :help ->
        Mix.shell().info(usage())

      {:error, reason} ->
        Mix.raise(reason <> "\n\n" <> usage())
    end
  end

  @doc false
  def parse(arguments), do: parse(arguments, Mix.env())

  @doc false
  def parse(arguments, environment) when is_list(arguments) and is_atom(environment) do
    {options, positional, invalid} =
      OptionParser.parse(arguments, strict: @switches, aliases: @aliases)

    cond do
      options[:help] == true ->
        :help

      invalid != [] or positional != [] ->
        {:error, "invalid production replay arguments"}

      environment != :prod ->
        {:error, "production health replay must run with MIX_ENV=prod"}

      not present?(options[:as_of]) ->
        {:error, "--as-of is required"}

      not present?(options[:timezone]) ->
        {:error, "--timezone is required"}

      true ->
        with {:ok, as_of} <- parse_datetime(options[:as_of]),
             {:ok, _shifted} <-
               DateTime.shift_zone(as_of, options[:timezone], Tz.TimeZoneDatabase) do
          {:ok, %{as_of: as_of, timezone: options[:timezone]}}
        else
          _ -> {:error, "--as-of or --timezone is invalid"}
        end
    end
  end

  def parse(_arguments, _environment), do: {:error, "invalid production replay arguments"}

  defp parse_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc false
  def usage do
    """
    Usage:
      MIX_ENV=prod mix mcp.health.replay.production \\
        --as-of 2026-08-01T12:00:00Z \\
        --timezone Europe/Berlin

    This task is only valid in the dedicated, network-isolated health-replay
    container. It reads the fixed /source mount, works only in /work tmpfs, and
    refuses to run without the production-job marker and isolation guards.
    """
  end
end
