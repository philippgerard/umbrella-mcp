defmodule Mcp.Health.AppleHealth.Adapter do
  @moduledoc """
  Durable intake for versioned Apple Health companion batches.

  The caller supplies a companion-installation UUID separately from the
  payload. The adapter records its pseudonymous transport reference while all
  installations share one server-owned logical HealthKit connection. That
  keeps the same HealthKit UUID idempotent across a reinstall or second device
  without conflating the uploader with the original producer/device.

  Repeating the same `batch_id` and content is safe. A repeat also repairs a
  crash between the Health commit and Oban insertion by attempting to enqueue
  the accepted receipt again. Reusing a `batch_id` with different content fails
  closed in `Mcp.Health.Ingest`. A failed queue handoff returns a structured,
  retryable error containing the durable receipt instead of reporting success.
  """

  alias Mcp.Health.AppleHealth.{Normalizer, QuantitySeries, SourceIdentity}
  alias Mcp.Health.{CanonicalHash, Ingest, ProjectionWorker}

  @schema_versions [1, 2, 3]
  @batch_fields ~w(schema_version batch_id records)
  @batch_id ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]*\z/
  @max_batch_id_bytes 200

  def submit_batch(installation_id, batch, opts \\ [])

  def submit_batch(installation_id, batch, opts) when is_list(opts) do
    projection_mode = Keyword.get(opts, :projection_mode, "live")

    with :ok <- validate_projection_mode(projection_mode),
         {:ok, installation_ref} <- SourceIdentity.installation_ref(installation_id),
         :ok <- validate_batch(batch),
         {:ok, prepared_records, series_bindings} <-
           QuantitySeries.prepare_records(batch["records"], batch["schema_version"]),
         {:ok, objects} <-
           Normalizer.normalize_records(prepared_records, batch["schema_version"]),
         {:ok, receipt} <-
           accept_objects(
             installation_ref,
             batch["schema_version"],
             batch["batch_id"],
             objects
           ),
         :ok <- QuantitySeries.complete_bindings(series_bindings, receipt),
         :ok <- QuantitySeries.tombstone_records(batch["records"]),
         {:ok, receipt} <- ensure_projection(receipt, projection_mode) do
      {:ok, receipt}
    end
  rescue
    _exception -> {:error, "apple_health_intake_failed"}
  catch
    _kind, _reason -> {:error, "apple_health_intake_failed"}
  end

  def submit_batch(_installation_id, _batch, _opts), do: {:error, "invalid_options"}

  @doc false
  def put_quantity_series_chunk(installation_id, params),
    do: QuantitySeries.put_chunk(installation_id, params)

  defp accept_objects(installation_ref, wire_schema_version, batch_id, objects) do
    source = %{
      "connector" => "apple_health",
      "connection_id" => SourceIdentity.connection_id(),
      "transport_kind" => "device_push",
      "transport_ref" => installation_ref
    }

    command = %{
      "source" => source,
      "idempotency_key" =>
        "apple-health:v#{wire_schema_version}:" <>
          CanonicalHash.sha256([installation_ref, batch_id]),
      "schema_version" => 1,
      "objects" => objects
    }

    case Ingest.accept_mixed_batch(command) do
      {:ok, receipt} ->
        {:ok,
         Map.put(
           receipt,
           "object_revisions",
           Ingest.get_batch_object_revisions(receipt["id"])
         )}

      error ->
        error
    end
  end

  defp ensure_projection(%{"status" => "projected"} = receipt, "live") do
    {:ok, Map.put(receipt, "queue_state", "not_needed")}
  end

  defp ensure_projection(receipt, "live") do
    case enqueue(receipt["id"]) do
      queue_state when queue_state in ["queued", "already_queued"] ->
        {:ok, Map.put(receipt, "queue_state", queue_state)}

      "deferred" ->
        {:error,
         %{
           "code" => "projection_queue_unavailable",
           "receipt" => Map.put(receipt, "queue_state", "deferred")
         }}
    end
  end

  defp ensure_projection(_receipt, _mode), do: {:error, "invalid_projection_mode"}

  defp validate_projection_mode("live"), do: :ok
  defp validate_projection_mode(_mode), do: {:error, "invalid_projection_mode"}

  defp enqueue(batch_id) do
    enqueue = Application.get_env(:mcp, :apple_health_projection_enqueue, &default_enqueue/1)

    case enqueue.(batch_id) do
      {:ok, %Oban.Job{conflict?: true}} -> "already_queued"
      {:ok, %Oban.Job{}} -> "queued"
      :ok -> "queued"
      _other -> "deferred"
    end
  rescue
    _exception -> "deferred"
  catch
    _kind, _reason -> "deferred"
  end

  defp default_enqueue(batch_id) do
    %{"batch_id" => batch_id}
    |> ProjectionWorker.new()
    |> Oban.insert()
  end

  defp validate_batch(batch) when is_map(batch) do
    with :ok <- exact_fields(batch, @batch_fields),
         :ok <- exact_schema_version(batch["schema_version"]),
         :ok <- batch_id(batch["batch_id"]),
         true <- is_list(batch["records"]) do
      :ok
    else
      _ -> {:error, "invalid_apple_health_batch"}
    end
  end

  defp validate_batch(_batch), do: {:error, "invalid_apple_health_batch"}

  defp exact_fields(map, allowed) do
    if Enum.all?(Map.keys(map), &(&1 in allowed)),
      do: :ok,
      else: {:error, "unknown_batch_field"}
  end

  defp exact_schema_version(version) when version in @schema_versions, do: :ok
  defp exact_schema_version(_version), do: {:error, "unsupported_apple_health_schema"}

  defp batch_id(value)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= @max_batch_id_bytes do
    if Regex.match?(@batch_id, value), do: :ok, else: {:error, "invalid_batch_id"}
  end

  defp batch_id(_value), do: {:error, "invalid_batch_id"}
end
