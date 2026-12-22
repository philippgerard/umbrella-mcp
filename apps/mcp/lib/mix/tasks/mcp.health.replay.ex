defmodule Mix.Tasks.Mcp.Health.Replay do
  use Mix.Task

  @shortdoc "Replay a scrubbed production Health snapshot offline"
  @requirements ["app.config"]

  @switches [input: :string, as_of: :string, timezone: :string, help: :boolean]
  @aliases [i: :input, t: :timezone, h: :help]

  @impl Mix.Task
  def run(arguments) do
    case parse(arguments) do
      {:ok, %{input: input, as_of: as_of, timezone: timezone}} ->
        case Mcp.Health.Replay.Runtime.run(input, as_of, tz: timezone) do
          {:ok, report} ->
            Mix.shell().info(Jason.encode!(report))

          {:error, %{"report" => report, "code" => code}} ->
            Mix.shell().error(Jason.encode!(report))
            Mix.raise("health replay failed: #{code}")

          {:error, %{"code" => code}} ->
            Mix.raise("health replay failed: #{code}")

          {:error, _reason} ->
            Mix.raise("health replay failed: replay_failed")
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
        {:error, "invalid replay arguments"}

      environment != :dev ->
        {:error, "health replay must run with MIX_ENV=dev"}

      not present?(options[:input]) ->
        {:error, "--input is required"}

      not present?(options[:as_of]) ->
        {:error, "--as-of is required"}

      not present?(options[:timezone]) ->
        {:error, "--timezone is required"}

      true ->
        with {:ok, as_of} <- parse_datetime(options[:as_of]),
             {:ok, _shifted} <- DateTime.shift_zone(as_of, options[:timezone]) do
          {:ok,
           %{
             input: options[:input],
             as_of: as_of,
             timezone: options[:timezone]
           }}
        else
          _ -> {:error, "--as-of or --timezone is invalid"}
        end
    end
  end

  def parse(_, _), do: {:error, "invalid replay arguments"}

  defp parse_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp usage do
    """
    Usage:
      MIX_ENV=dev mix mcp.health.replay \\
        --input /path/to/scrubbed-snapshot \\
        --as-of 2026-08-01T12:00:00Z \\
        --timezone Europe/Berlin

    The input directory must contain health.db, foodlog.db, mood.db, music.db,
    environment.db, and triggers.db as self-contained SQLite snapshots without
    WAL/SHM/journal sidecars or retained provider credentials. The command never
    starts the MCP application, Finch, Oban, provider workers, or external effects.
    """
  end
end
