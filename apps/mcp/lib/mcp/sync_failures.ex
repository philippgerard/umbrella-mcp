defmodule Mcp.SyncFailures do
  @moduledoc """
  A small, owner-visible history of periodic data-source failures.

  Only failed and partial runs are stored. Each row represents one run and keeps
  a bounded, structured list of component errors. Input is centrally redacted
  before it reaches SQLite: URL queries/fragments, credentials, bearer values,
  and email addresses are removed, while raw request/response payload fields are
  discarded by an allowlist.

  A worker may supply its durable Oban job id so failed attempts update the same
  row for its source and resource. The row reflects the newest failed attempt and
  retains the newest component errors up to the ordinary per-run limit.

  Retention is enforced on every write and on reads: at most 20 runs per
  `{mcp, source_id, resource}` and no run older than 30 days is visible. Existing
  worker/Console reads remain fail-soft, while the `fetch_*` variants preserve a
  diagnostics-store outage as `{:error, :unavailable}` for external disclosure.
  """
  import Ecto.Query

  alias Mcp.Repos.SyncDiagnostics, as: Repo
  alias Mcp.SyncFailures.Failure

  @max_runs_per_resource 20
  @max_age_ms 30 * 86_400_000
  @max_errors 20
  @max_summary_chars 1_000
  @max_message_chars 1_000
  @max_label_chars 200
  @max_recent_limit 100

  @allowed_error_fields %{
    "phase" => :label,
    "resource" => :label,
    "component" => :label,
    "operation" => :label,
    "kind" => :label,
    "message" => :message,
    "reason" => :message,
    "error" => :message,
    "code" => :label,
    "provider_code" => :label,
    "status" => :scalar,
    "http_status" => :scalar,
    "entry_id" => :entry_id,
    "retryable" => :boolean,
    "attempt" => :scalar,
    "method" => :label,
    "url" => :url,
    "endpoint" => :url
  }

  @doc """
  Store one failed or partial sync run after normalization and redaction.

  An optional positive `oban_job_id` groups failures from retries of the same job.

  Returns `:ignored` for every other outcome. Invalid input or a diagnostics
  store outage returns an error tuple rather than raising into the sync worker.
  """
  def record(attrs) do
    result =
      case Application.get_env(:mcp, :sync_failures_record) do
        recorder when is_function(recorder, 1) -> recorder.(attrs)
        _ -> record_to_store(attrs)
      end

    notify_source(attrs, result)
    result
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp notify_source(attrs, result) when is_list(attrs),
    do: notify_source(Map.new(attrs), result)

  defp notify_source(attrs, result) when is_map(attrs) do
    if result == :ok or match?({:ok, _value}, result) do
      mcp = attr(attrs, :mcp)
      source_id = attr(attrs, :source_id)

      if (is_binary(mcp) or is_atom(mcp)) and
           (is_binary(source_id) or is_atom(source_id)) do
        Mcp.DataSources.Events.broadcast(to_string(mcp), to_string(source_id))
      end
    end

    :ok
  end

  defp notify_source(_attrs, _result), do: :ok

  defp record_to_store(attrs) do
    with {:ok, normalized} <- normalize_record(attrs) do
      persist(normalized)
    end
  end

  @doc "Return the newest retained failure rows for a source, across resources."
  def recent(mcp, source_id, opts \\ []) do
    case fetch_recent(mcp, source_id, opts) do
      {:ok, failures} -> failures
      {:error, :unavailable} -> []
    end
  end

  @doc "Strict retained-history read that distinguishes an unavailable store."
  def fetch_recent(mcp, source_id, opts \\ []) do
    read_store(:recent, fn ->
      cutoff = now_ms() - @max_age_ms
      limit = recent_limit(opts)

      failures =
        Failure
        |> where([f], f.mcp == ^identity(mcp) and f.source_id == ^identity(source_id))
        |> where([f], f.occurred_at >= ^cutoff)
        |> maybe_resource(opts[:resource])
        |> order_by([f], desc: f.occurred_at, desc: f.id)
        |> limit(^limit)
        |> Repo.all()
        |> Enum.map(&hydrate/1)

      {:ok, failures}
    end)
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc "Return one retained failure row by id, or nil when absent or expired."
  def get(id) when is_integer(id) and id > 0 do
    case fetch(id) do
      {:ok, failure} -> failure
      {:error, :unavailable} -> nil
    end
  end

  def get(_id), do: nil

  @doc "Strict retained-row read that distinguishes absent data from an unavailable store."
  def fetch(id) when is_integer(id) and id > 0 do
    read_store(:get, fn ->
      cutoff = now_ms() - @max_age_ms

      failure =
        Failure
        |> where([f], f.id == ^id and f.occurred_at >= ^cutoff)
        |> Repo.one()
        |> hydrate_if_present()

      {:ok, failure}
    end)
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  def fetch(_id), do: {:ok, nil}

  @doc "The fixed, privacy-safe visibility and retention bounds for this ledger."
  def retention do
    %{
      failed_or_partial_only: true,
      max_age_days: div(@max_age_ms, 86_400_000),
      max_runs_per_source_resource: @max_runs_per_resource,
      max_component_errors_per_run: @max_errors
    }
  end

  @doc "Return the retained failure count and newest row for a source."
  def summary(mcp, source_id) do
    case fetch_summary(mcp, source_id) do
      {:ok, summary} -> summary
      {:error, :unavailable} -> %{count: 0, latest: nil}
    end
  end

  @doc "Strict source summary read that distinguishes an unavailable store."
  def fetch_summary(mcp, source_id) do
    read_store(:summary, fn ->
      cutoff = now_ms() - @max_age_ms
      mcp = identity(mcp)
      source_id = identity(source_id)

      query =
        Failure
        |> where([f], f.mcp == ^mcp and f.source_id == ^source_id)
        |> where([f], f.occurred_at >= ^cutoff)

      latest =
        query
        |> order_by([f], desc: f.occurred_at, desc: f.id)
        |> limit(1)
        |> Repo.one()
        |> hydrate_if_present()

      {:ok, %{count: Repo.aggregate(query, :count, :id), latest: latest}}
    end)
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc "Re-allowlist and redact a retained row immediately before external disclosure."
  def for_disclosure(%Failure{} = failure) do
    errors =
      failure.errors
      |> normalize_error_input()
      |> Enum.take(@max_errors)
      |> Enum.map(&normalize_error/1)

    %{
      failure
      | resource: disclosure_label(failure.resource),
        oban_job_id: nil,
        summary: disclosure_summary(failure.summary, failure.outcome),
        errors_json: Jason.encode!(errors),
        errors: errors
    }
  end

  @doc "Redact and cap provider-controlled text at an external disclosure boundary."
  def disclosure_text(value, max_chars \\ @max_message_chars)

  def disclosure_text(value, max_chars)
      when is_binary(value) and is_integer(max_chars) and max_chars > 0 do
    max_chars = min(max_chars, @max_message_chars)

    if String.valid?(value) do
      value
      |> String.slice(0, max_chars * 4)
      |> redact()
      |> cap(max_chars)
    else
      "[invalid text]"
    end
  end

  def disclosure_text(value, max_chars) when is_atom(value),
    do: value |> Atom.to_string() |> disclosure_text(max_chars)

  def disclosure_text(_value, _max_chars), do: nil

  @doc "Physically remove diagnostic rows outside the 30-day visibility window."
  def prune_expired do
    {count, _} = Repo.delete_all(expired_query())
    {:ok, count}
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp persist(normalized) do
    case Repo.transaction(
           fn ->
             with {:ok, failure} <- store_failure(normalized) do
               Repo.delete_all(expired_query())
               prune_resource(normalized.mcp, normalized.source_id, normalized.resource)
               hydrate(failure)
             else
               {:error, _changeset} -> Repo.rollback(:invalid)
             end
           end,
           mode: :immediate
         ) do
      {:ok, failure} -> {:ok, failure}
      {:error, :invalid} -> {:error, :invalid}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp store_failure(normalized) do
    failure = grouped_failure(normalized) || %Failure{}
    {errors, attrs} = failure |> merge_attempt(normalized) |> Map.pop(:errors)
    attrs = Map.put(attrs, :errors_json, Jason.encode!(errors))

    failure |> Failure.changeset(attrs) |> Repo.insert_or_update()
  end

  defp grouped_failure(%{oban_job_id: nil}), do: nil

  defp grouped_failure(%{mcp: mcp, source_id: source_id, resource: resource, oban_job_id: job_id}) do
    Repo.one(
      from f in Failure,
        where:
          f.mcp == ^mcp and f.source_id == ^source_id and f.resource == ^resource and
            f.oban_job_id == ^job_id
    )
  end

  defp merge_attempt(%Failure{id: nil}, attrs), do: attrs

  defp merge_attempt(previous, attrs) do
    previous = hydrate(previous)

    {latest, errors} =
      if attrs.occurred_at >= previous.occurred_at do
        {attrs, attrs.errors ++ previous.errors}
      else
        metadata =
          Map.take(previous, [:outcome, :summary, :row_count, :duration_ms, :occurred_at])

        {Map.merge(attrs, metadata), previous.errors ++ attrs.errors}
      end

    %{
      latest
      | errors: Enum.take(errors, @max_errors),
        error_count: attrs.error_count + previous.error_count
    }
  end

  defp expired_query do
    cutoff = now_ms() - @max_age_ms
    from(f in Failure, where: f.occurred_at < ^cutoff)
  end

  defp prune_resource(mcp, source_id, resource) do
    stale_ids =
      Failure
      |> where([f], f.mcp == ^mcp and f.source_id == ^source_id and f.resource == ^resource)
      |> order_by([f], desc: f.occurred_at, desc: f.id)
      # SQLite requires LIMIT when OFFSET is present; -1 means no upper bound.
      |> limit(-1)
      |> offset(^@max_runs_per_resource)
      |> select([f], f.id)
      |> Repo.all()

    if stale_ids != [] do
      Repo.delete_all(from(f in Failure, where: f.id in ^stale_ids))
    end
  end

  defp normalize_record(attrs) when is_list(attrs), do: attrs |> Map.new() |> normalize_record()

  defp normalize_record(attrs) when is_map(attrs) do
    outcome = attrs |> attr(:outcome) |> outcome()

    if outcome in ["failed", "partial"] do
      summary =
        attrs
        |> attr(:summary)
        |> present_text(default_summary(outcome))
        |> redact()
        |> cap(@max_summary_chars)

      input_errors = normalize_error_input(attr(attrs, :errors))
      errors = bounded_errors(input_errors, summary)

      normalized = %{
        mcp: attrs |> attr(:mcp) |> identity() |> cap(100),
        source_id: attrs |> attr(:source_id) |> identity() |> cap(100),
        resource: attrs |> attr(:resource) |> identity() |> cap(@max_label_chars),
        outcome: outcome,
        summary: summary,
        errors: errors,
        error_count: max(length(input_errors), 1),
        row_count: optional_non_negative_integer(attr(attrs, :row_count)),
        duration_ms: optional_non_negative_integer(attr(attrs, :duration_ms)),
        oban_job_id: optional_job_id(attr(attrs, :oban_job_id)),
        occurred_at: occurred_at(attr(attrs, :occurred_at))
      }

      if Enum.any?([normalized.mcp, normalized.source_id, normalized.resource], &(&1 == "")) do
        {:error, :invalid}
      else
        {:ok, normalized}
      end
    else
      :ignored
    end
  end

  defp normalize_record(_), do: {:error, :invalid}

  defp normalize_error_input(nil), do: []
  defp normalize_error_input(errors) when is_list(errors), do: errors
  defp normalize_error_input(error), do: [error]

  defp bounded_errors([], summary), do: [%{"message" => summary}]

  defp bounded_errors(errors, _summary) do
    errors
    |> Enum.take(@max_errors)
    |> Enum.map(&normalize_error/1)
  end

  defp normalize_error(error) when is_binary(error),
    do: %{"message" => error |> redact() |> cap(@max_message_chars)}

  defp normalize_error(error) when is_map(error) do
    normalized =
      Enum.reduce(error, %{}, fn {key, value}, acc ->
        with key when is_binary(key) <- known_key(key),
             mode when not is_nil(mode) <- Map.get(@allowed_error_fields, key),
             {:ok, value} <- normalize_error_value(mode, value) do
          target_key = if key in ["reason", "error"], do: "message", else: key
          Map.put_new(acc, target_key, value)
        else
          _ -> acc
        end
      end)

    if map_size(normalized) == 0,
      do: %{"message" => "sync component failed"},
      else: normalized
  end

  defp normalize_error(_), do: %{"message" => "sync component failed"}

  defp normalize_error_value(_mode, nil), do: :error

  defp normalize_error_value(:message, value) when is_binary(value) or is_atom(value),
    do: {:ok, value |> to_string() |> redact() |> cap(@max_message_chars)}

  defp normalize_error_value(:label, value)
       when is_binary(value) or is_atom(value) or is_number(value),
       do: {:ok, value |> to_string() |> redact() |> cap(@max_label_chars)}

  defp normalize_error_value(:url, value) when is_binary(value),
    do: {:ok, value |> strip_url_query() |> redact() |> cap(@max_message_chars)}

  defp normalize_error_value(:scalar, value) when is_binary(value),
    do: {:ok, value |> redact() |> cap(@max_label_chars)}

  defp normalize_error_value(:scalar, value) when is_atom(value),
    do: {:ok, Atom.to_string(value)}

  defp normalize_error_value(:scalar, value) when is_number(value), do: {:ok, value}

  defp normalize_error_value(:boolean, value) when is_boolean(value), do: {:ok, value}

  defp normalize_error_value(:entry_id, value)
       when is_integer(value) and value > 0 and value <= 9_223_372_036_854_775_807,
       do: {:ok, value}

  defp normalize_error_value(_, _), do: :error

  defp known_key(key) when is_atom(key), do: Atom.to_string(key)
  defp known_key(key) when is_binary(key), do: key
  defp known_key(_), do: nil

  defp hydrate(nil), do: nil

  defp hydrate(%Failure{} = failure) do
    errors =
      case Jason.decode(failure.errors_json || "") do
        {:ok, errors} when is_list(errors) -> errors
        _ -> []
      end

    %{failure | errors: errors}
  end

  defp hydrate_if_present(nil), do: nil
  defp hydrate_if_present(failure), do: hydrate(failure)

  defp read_store(operation, fallback) do
    case Application.get_env(:mcp, :sync_failures_read) do
      reader when is_function(reader, 2) -> reader.(operation, fallback)
      _ -> fallback.()
    end
  end

  defp maybe_resource(query, nil), do: query
  defp maybe_resource(query, ""), do: query
  defp maybe_resource(query, resource), do: where(query, [f], f.resource == ^identity(resource))

  defp recent_limit(opts) do
    case Keyword.get(opts, :limit, @max_runs_per_resource) do
      limit when is_integer(limit) and limit > 0 -> min(limit, @max_recent_limit)
      _ -> @max_runs_per_resource
    end
  end

  defp attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  defp outcome(value) when value in [:failed, "failed"], do: "failed"
  defp outcome(value) when value in [:partial, "partial"], do: "partial"
  defp outcome(_), do: nil

  defp default_summary("partial"), do: "Sync partially completed"
  defp default_summary(_), do: "Sync failed"

  defp disclosure_summary(value, outcome) do
    value
    |> present_text(default_summary(outcome))
    |> redact()
    |> cap(@max_summary_chars)
  end

  defp disclosure_label(value) do
    value
    |> identity()
    |> strip_label_query()
    |> redact()
    |> cap(@max_label_chars)
  end

  defp present_text(value, default) when is_binary(value) do
    case String.trim(value) do
      "" -> default
      text -> text
    end
  end

  defp present_text(nil, default), do: default
  defp present_text(value, _default) when is_atom(value), do: Atom.to_string(value)
  defp present_text(_value, default), do: default

  defp identity(value) when is_binary(value), do: String.trim(value)
  defp identity(nil), do: ""
  defp identity(value) when is_atom(value), do: Atom.to_string(value)
  defp identity(_), do: ""

  defp optional_non_negative_integer(nil), do: nil
  defp optional_non_negative_integer(value) when is_integer(value) and value >= 0, do: value
  defp optional_non_negative_integer(_), do: nil

  defp optional_job_id(value) when is_integer(value) and value > 0, do: value
  defp optional_job_id(_), do: nil

  defp occurred_at(nil), do: now_ms()
  defp occurred_at(%DateTime{} = value), do: DateTime.to_unix(value, :millisecond)
  defp occurred_at(value) when is_integer(value) and value > 0, do: value
  defp occurred_at(_), do: now_ms()

  defp redact(value) when is_binary(value) do
    if String.valid?(value) do
      value = redact_url_queries(value)

      value =
        Regex.replace(
          ~r/(\bauthorization\b["']?\s*[:=]\s*)(?:bearer\s+)?(?:\"[^\"]*\"|'[^']*'|[^\s,;&}]+)/i,
          value,
          "\\1[REDACTED]"
        )

      value =
        Regex.replace(
          ~r/\bbearer\s+[A-Za-z0-9._~+\/=:-]+/i,
          value,
          "Bearer [REDACTED]"
        )

      value =
        Regex.replace(
          ~r/(\b(?:access[_-]?token|refresh[_-]?token|id[_-]?token|token|api[_-]?key|client[_-]?secret|password|passwd)\b["']?\s*[:=]\s*)(?:\"[^\"]*\"|'[^']*'|[^\s,;&}]+)/i,
          value,
          "\\1[REDACTED]"
        )

      value =
        Regex.replace(
          ~r/\b[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}\b/i,
          value,
          "[REDACTED_EMAIL]"
        )

      String.trim(value)
    else
      "[invalid text]"
    end
  end

  defp redact_url_queries(value) do
    Regex.replace(~r{\bhttps?://[^\s<>'\"]+}iu, value, &strip_url_query/1)
  end

  defp strip_url_query(value) do
    uri = URI.parse(value)
    URI.to_string(%{uri | query: nil, fragment: nil, userinfo: nil})
  rescue
    _ -> value
  end

  defp strip_label_query(value) when is_binary(value) do
    value
    |> String.split(["?", "#"], parts: 2)
    |> hd()
  end

  defp cap(value, max_chars) when is_binary(value) do
    if String.length(value) <= max_chars,
      do: value,
      else: String.slice(value, 0, max_chars - 1) <> "…"
  end

  defp now_ms, do: System.system_time(:millisecond)
end
