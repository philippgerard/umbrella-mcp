defmodule Mcp.Health.Replay.ProductionCLI do
  @moduledoc false

  alias Mcp.Health.Replay.Production
  alias Mix.Tasks.Mcp.Health.Replay.Production, as: ProductionTask

  @max_output_bytes 1_048_576

  @doc false
  @spec main([String.t()]) :: 0 | 1
  def main(arguments) when is_list(arguments) do
    case dispatch(arguments) do
      {:ok, payload} ->
        IO.puts(payload)
        0

      {:error, payload} ->
        IO.puts(:stderr, payload)
        1
    end
  rescue
    _ ->
      IO.puts(:stderr, encode_failure("production_replay_failed"))
      1
  catch
    _, _ ->
      IO.puts(:stderr, encode_failure("production_replay_failed"))
      1
  end

  def main(_arguments) do
    IO.puts(:stderr, encode_failure("invalid_production_replay_arguments"))
    1
  end

  @doc false
  def dispatch(arguments, runner \\ &Production.run/2)

  def dispatch(arguments, runner) when is_list(arguments) and is_function(runner, 2) do
    case ProductionTask.parse(arguments, :prod) do
      :help ->
        {:ok, ProductionTask.usage()}

      {:ok, %{as_of: as_of, timezone: timezone}} ->
        encode_result(runner.(as_of, timezone))

      {:error, _reason} ->
        {:error, encode_failure("invalid_production_replay_arguments")}
    end
  rescue
    _ -> {:error, encode_failure("production_replay_failed")}
  catch
    _, _ -> {:error, encode_failure("production_replay_failed")}
  end

  def dispatch(_arguments, _runner),
    do: {:error, encode_failure("invalid_production_replay_arguments")}

  defp encode_result({:ok, report}) when is_map(report) do
    case bounded_encode(report) do
      {:ok, payload} -> {:ok, payload}
      :error -> {:error, encode_failure("production_replay_report_too_large")}
    end
  end

  defp encode_result({:error, %{"code" => code, "report" => report}})
       when is_binary(code) and is_map(report) do
    case bounded_encode(Map.put_new(report, "code", code)) do
      {:ok, payload} -> {:error, payload}
      :error -> {:error, encode_failure("production_replay_report_too_large")}
    end
  end

  defp encode_result({:error, %{"code" => code}}) when is_binary(code),
    do: {:error, encode_failure(code)}

  defp encode_result(_result), do: {:error, encode_failure("production_replay_failed")}

  defp encode_failure(code) do
    Jason.encode!(%{"schema_version" => 1, "status" => "failed", "code" => code})
  end

  defp bounded_encode(value) do
    payload = Jason.encode!(value)
    if byte_size(payload) <= @max_output_bytes, do: {:ok, payload}, else: :error
  end
end
