defmodule Mcp.Parqet.RentSyncWorker do
  @moduledoc """
  Materialize any due recurring rent locally (idempotent catch-up), then push the
  affected portfolios up to Parqet when connected. Oban cron, replacing
  the earlier server's 12h rent tick. Local materialization always runs; the Parqet push
  is gated on a live connection so a disconnected integration stays a clean no-op.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 3600, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias Mcp.Parqet
  alias Mcp.Parqet.{Oauth, Sync}

  @impl Oban.Worker
  def perform(_job), do: perform_run(System.monotonic_time(:millisecond))

  defp perform_run(started_ms) do
    result = materialize_rent()

    if Oauth.configured?() and Oauth.connected?() do
      push_affected_portfolios(result["affected_portfolios"] || [])
    end

    :ok
  rescue
    exception ->
      record_worker_crash(started_ms, inspect(exception.__struct__))
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      record_worker_crash(started_ms, "catch:#{kind}")
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp record_worker_crash(started_ms, code) do
    persist_failure(%{
      mcp: "parqet",
      source_id: "parqet",
      resource: "rent_push",
      outcome: "failed",
      summary: "Parqet rent synchronization crashed",
      errors: [
        %{
          phase: "worker",
          kind: "unexpected_exception",
          code: code,
          message: "Parqet rent synchronization crashed",
          retryable: true
        }
      ],
      row_count: nil,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: System.system_time(:millisecond)
    })
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp materialize_rent do
    case Application.get_env(:mcp, :parqet_rent_materializer) do
      materializer when is_function(materializer, 0) -> materializer.()
      _ -> Parqet.materialize_all_rent()
    end
  end

  defp push_affected_portfolios([]), do: :ok

  defp push_affected_portfolios(portfolio_ids) do
    started_ms = System.monotonic_time(:millisecond)
    occurred_at = System.system_time(:millisecond)

    result =
      Enum.reduce(portfolio_ids, %{row_count: 0, errors: []}, fn portfolio_id, acc ->
        case sync_portfolio(portfolio_id) do
          {:ok, result} ->
            errors = result_value(result, :errors, []) |> List.wrap()
            pushed = pushed_rows(result)

            if errors == [] do
              %{acc | row_count: acc.row_count + 1}
            else
              error = %{
                phase: "portfolio_push",
                kind: "component_errors",
                message: "A portfolio push completed with #{length(errors)} component error(s)",
                retryable: true
              }

              row_count = acc.row_count + if(pushed > 0, do: 1, else: 0)
              %{row_count: row_count, errors: [error | acc.errors]}
            end

          {:error, reason} ->
            %{acc | errors: [portfolio_push_error(reason) | acc.errors]}

          _other ->
            error = %{
              phase: "portfolio_push",
              kind: "unexpected_result",
              message: "A portfolio push returned an unexpected result",
              retryable: true
            }

            %{acc | errors: [error | acc.errors]}
        end
      end)

    record_push_failures(result, length(portfolio_ids), occurred_at, started_ms)
  end

  defp sync_portfolio(portfolio_id) do
    case Application.get_env(:mcp, :parqet_rent_syncer) do
      syncer when is_function(syncer, 1) -> syncer.(portfolio_id)
      _ -> Sync.sync_portfolio(portfolio_id)
    end
  end

  defp pushed_rows(result) do
    result_value(result, :activities_pushed, 0) + result_value(result, :quotes_pushed, 0)
  end

  defp portfolio_push_error(reason) do
    text = reason_text(reason)
    status = http_status(text)
    not_connected? = String.contains?(String.downcase(text), "not connected")

    %{
      phase: "portfolio_push",
      kind:
        cond do
          not_connected? -> "not_connected"
          status -> "http_error"
          true -> "push_failed"
        end,
      message:
        cond do
          not_connected? -> "Parqet connection was unavailable during a portfolio push"
          status -> "Parqet portfolio push returned HTTP #{status}"
          true -> "A portfolio could not be pushed to Parqet"
        end,
      http_status: status,
      retryable: is_nil(status) or status == 429 or status >= 500
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp record_push_failures(%{errors: []}, _portfolios, _occurred_at, _started_ms), do: :ok

  defp record_push_failures(result, portfolios, occurred_at, started_ms) do
    errors = Enum.reverse(result.errors)

    persist_failure(%{
      mcp: "parqet",
      source_id: "parqet",
      resource: "rent_push",
      outcome: if(result.row_count > 0, do: "partial", else: "failed"),
      summary: "Parqet rent push had errors for #{length(errors)} of #{portfolios} portfolio(s)",
      errors: errors,
      row_count: result.row_count,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: occurred_at
    })
  rescue
    _ -> :ok
  end

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp http_status(text) do
    case Regex.run(~r/(?:HTTP\s*|->\s*)(\d{3})/, text) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(%{message: message}) when is_binary(message), do: message
  defp reason_text(_reason), do: "unknown portfolio push error"

  defp result_value(result, key, default) when is_map(result) do
    Map.get(result, key, Map.get(result, Atom.to_string(key), default))
  end
end
