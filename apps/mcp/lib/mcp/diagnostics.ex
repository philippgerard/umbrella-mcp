defmodule Mcp.Diagnostics do
  @moduledoc """
  Curated, read-only operational diagnostics for registered external providers.

  This context deliberately exposes only normalized source lifecycle fields and
  the centrally redacted `Mcp.SyncFailures` ledger. It never reads the MCP
  request log, runtime logger output, provider payloads, credentials, account
  labels, query strings, or storage paths.
  """

  alias Mcp.SyncFailures

  @max_source_text_chars 500
  @max_provider_scope_tokens 50
  @max_provider_scope_token_chars 100

  @source_fields [
    :mcp,
    :id,
    :name,
    :blurb,
    :source_type,
    :configured,
    :enabled,
    :connected,
    :sync_enabled,
    :sync_pending,
    :token_expired,
    :token_expires_at,
    :scope,
    :schedule,
    :direction,
    :status_tracked,
    :last_run_at,
    :last_success_at,
    :last_outcome,
    :reauthorize_supported,
    :status_label
  ]

  @doc "List every registered provider with a bounded, privacy-safe status summary."
  def list_sources do
    {:ok, Enum.map(providers(), &provider_snapshot/1)}
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc "Return one provider's current privacy-safe status and newest retained failure."
  def get_source_snapshot(mcp, source_id)
      when is_binary(mcp) and is_binary(source_id) do
    case Enum.find(providers(), &(&1.mcp() == mcp and &1.id() == source_id)) do
      nil ->
        {:error, :not_found}

      provider ->
        with {:ok, history} <- SyncFailures.fetch_summary(mcp, source_id) do
          {:ok,
           provider
           |> provider_snapshot({:ok, history})
           |> Map.put("latest_failure", failure_summary(history.latest))
           |> Map.put("retention", stringify_keys(SyncFailures.retention()))}
        end
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  def get_source_snapshot(_mcp, _source_id), do: {:error, :not_found}

  @doc "List newest retained failed or partial runs for one registered provider."
  def list_sync_failures(mcp, source_id, opts \\ [])

  def list_sync_failures(mcp, source_id, opts)
      when is_binary(mcp) and is_binary(source_id) and is_list(opts) do
    if Mcp.DataSources.registered_source?(mcp, source_id) do
      limit = normalize_limit(Keyword.get(opts, :limit, 20))
      resource = normalize_optional(Keyword.get(opts, :resource))

      with {:ok, failures} <-
             SyncFailures.fetch_recent(mcp, source_id,
               limit: limit,
               resource: resource
             ) do
        {:ok,
         %{
           "count" => length(failures),
           "failures" => Enum.map(failures, &failure_summary/1),
           "retention" => stringify_keys(SyncFailures.retention())
         }}
      end
    else
      {:error, :not_found}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  def list_sync_failures(_mcp, _source_id, _opts), do: {:error, :not_found}

  @doc "Return one retained failure with its bounded structured component errors."
  def get_sync_failure(id) when is_integer(id) and id > 0 do
    case SyncFailures.fetch(id) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, failure} ->
        if Mcp.DataSources.registered_source?(failure.mcp, failure.source_id) do
          {:ok, failure_detail(failure)}
        else
          {:error, :not_found}
        end

      {:error, :unavailable} = error ->
        error
    end
  end

  def get_sync_failure(_id), do: {:error, :not_found}

  defp providers do
    case Application.get_env(:mcp, :diagnostics_providers) do
      providers when is_list(providers) -> providers
      _ -> Mcp.DataSources.providers()
    end
  end

  defp provider_snapshot(provider) do
    provider_snapshot(provider, SyncFailures.fetch_summary(provider.mcp(), provider.id()))
  end

  defp provider_snapshot(provider, history) do
    group = provider.group()

    case safe_source(provider) do
      {:ok, source} ->
        source
        |> Map.take(@source_fields)
        |> Enum.reduce(%{}, fn
          {:scope, value}, acc ->
            put_present(acc, "provider_scope", normalize_provider_scope(value))

          {key, value}, acc ->
            put_present(acc, Atom.to_string(key), normalize_value(value))
        end)
        |> Map.put("group", group.id)
        |> Map.put("available", true)
        |> put_failure_history(history)

      :error ->
        %{
          "mcp" => provider.mcp(),
          "source_id" => provider.id(),
          "name" => provider.id(),
          "group" => group.id,
          "available" => false
        }
        |> put_failure_history(history)
    end
    |> rename_source_id()
  end

  defp safe_source(provider) do
    {:ok, provider.source()}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp put_failure_history(snapshot, {:ok, %{count: count, latest: latest}}) do
    snapshot
    |> Map.put("failure_history_available", true)
    |> Map.put("failure_count", count)
    |> Map.put("latest_failure_at_unix_ms", if(latest, do: latest.occurred_at))
  end

  defp put_failure_history(snapshot, {:error, :unavailable}) do
    Map.put(snapshot, "failure_history_available", false)
  end

  defp rename_source_id(%{"id" => id} = snapshot) do
    snapshot |> Map.delete("id") |> Map.put("source_id", id)
  end

  defp rename_source_id(snapshot), do: snapshot

  defp failure_summary(nil), do: nil

  defp failure_summary(failure) do
    failure |> SyncFailures.for_disclosure() |> disclosed_failure_summary()
  end

  defp disclosed_failure_summary(failure) do
    %{
      "id" => failure.id,
      "mcp" => failure.mcp,
      "source_id" => failure.source_id,
      "resource" => failure.resource,
      "outcome" => failure.outcome,
      "summary" => failure.summary,
      "error_count" => failure.error_count,
      "row_count" => failure.row_count,
      "duration_ms" => failure.duration_ms,
      "occurred_at_unix_ms" => failure.occurred_at
    }
  end

  defp failure_detail(failure) do
    disclosed = SyncFailures.for_disclosure(failure)

    disclosed
    |> disclosed_failure_summary()
    |> Map.put("errors", disclosed.errors)
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp normalize_value(value) when is_boolean(value), do: value
  defp normalize_value(value) when is_atom(value), do: Atom.to_string(value)

  defp normalize_value(value) when is_binary(value),
    do: SyncFailures.disclosure_text(value, @max_source_text_chars)

  defp normalize_value(value), do: value

  defp normalize_provider_scope(value) when is_list(value) do
    value
    |> Enum.filter(&(is_binary(&1) or is_atom(&1)))
    |> Enum.take(@max_provider_scope_tokens)
    |> Enum.map_join(" ", &to_string/1)
    |> normalize_provider_scope()
  end

  defp normalize_provider_scope(value) when is_atom(value),
    do: value |> Atom.to_string() |> normalize_provider_scope()

  defp normalize_provider_scope(value) when is_binary(value) do
    value
    |> SyncFailures.disclosure_text(@max_source_text_chars * 2)
    |> String.split(~r/\s+/u, trim: true)
    |> Enum.take(@max_provider_scope_tokens)
    |> Enum.map(&SyncFailures.disclosure_text(&1, @max_provider_scope_token_chars))
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
    |> SyncFailures.disclosure_text(@max_source_text_chars)
  end

  defp normalize_provider_scope(_value), do: nil

  defp normalize_limit(value) when is_integer(value), do: value |> max(1) |> min(20)
  defp normalize_limit(_value), do: 20

  defp normalize_optional(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp normalize_optional(_value), do: nil

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
