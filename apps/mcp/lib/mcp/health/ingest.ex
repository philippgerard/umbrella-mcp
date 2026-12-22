defmodule Mcp.Health.Ingest do
  @moduledoc """
  Two-phase, provider-neutral ingestion for Health source evidence.

  `accept_batch/1` durably stores an idempotent receipt and immutable source
  object revisions. `project_batch/1` validates the controlled semantic
  envelope and atomically swaps the visible revision plus every affected daily
  projection. Accepted evidence is never visible to Health queries on its own.
  """

  alias Mcp.Health.{CanonicalHash, CompatibilityProjection, MetricCatalog, Projection}
  alias Mcp.Health.AppleHealth.SleepProjector
  alias Mcp.Repos.Health, as: Repo

  @schema_version 1
  @max_objects 500
  @max_envelope_bytes 1_000_000
  @max_batch_bytes 20_000_000
  @transport_kinds ~w(manual device_push cloud_pull cloud_webhook file_import legacy)
  @time_semantics ~w(instant interval calendar_day sleep_day session physiological_cycle)

  def ingest_batch(command) do
    with {:ok, receipt} <- accept_batch(command) do
      project_batch(receipt["id"])
    end
  end

  @doc false
  def ingest_provider_batch(command, opts \\ []) when is_list(opts) do
    projection_mode = Keyword.get(opts, :projection_mode, "live")
    provider_revision_policy = Keyword.get(opts, :provider_revision_policy, :unordered)

    with {:ok, receipt} <-
           accept_batch(command,
             revision_policy: :source_hash,
             projection_mode: projection_mode,
             provider_revision_policy: provider_revision_policy
           ) do
      project_batch(receipt["id"])
    end
  end

  def accept_batch(command) do
    accept_batch(command,
      revision_policy: :explicit,
      projection_mode: "live",
      provider_revision_policy: :unordered
    )
  end

  @doc false
  def accept_mixed_batch(command) do
    accept_batch(command,
      revision_policy: :mixed,
      projection_mode: "live",
      provider_revision_policy: :unordered
    )
  end

  defp accept_batch(command, opts) do
    revision_policy = Keyword.fetch!(opts, :revision_policy)
    projection_mode = Keyword.fetch!(opts, :projection_mode)
    provider_revision_policy = Keyword.fetch!(opts, :provider_revision_policy)

    with :ok <- validate_projection_mode(projection_mode),
         :ok <- validate_provider_revision_policy(provider_revision_policy),
         {:ok, normalized} <- normalize_command(command, revision_policy),
         {:ok, receipt} <-
           Repo.transaction(
             fn ->
               accept_in_transaction(
                 normalized,
                 revision_policy,
                 provider_revision_policy,
                 projection_mode
               )
             end,
             mode: :immediate
           ) do
      {:ok, receipt}
    else
      {:error, {:mixed_revision_conflict, code, hint}}
      when code in [:stale_base_revision, :source_object_tombstoned] and is_map(hint) ->
        {:error,
         %{
           "code" => Atom.to_string(code),
           "revision_hints" => [hint]
         }}

      {:error, reason} ->
        {:error, normalize_error(reason)}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def project_batch(batch_id) when is_integer(batch_id) and batch_id > 0 do
    case get_receipt(batch_id) do
      nil ->
        {:error, "batch_not_found"}

      %{"status" => "projected"} = receipt ->
        {:ok, Map.put(receipt, "operation", "duplicate")}

      _receipt ->
        objects = load_batch_objects(batch_id)

        case validate_objects(objects) do
          :ok -> project_valid_batch(batch_id, objects, get_receipt(batch_id))
          {:error, reason} -> fail_batch(batch_id, "validation", reason)
        end
    end
  end

  def project_batch(_), do: {:error, "invalid_batch_id"}

  @doc false
  def project_pending(connector, limit \\ 100)
      when is_binary(connector) and is_integer(limit) and limit > 0 do
    query_maps(
      """
      SELECT b.id
      FROM health_ingest_batches b
      JOIN health_source_instances s ON s.id = b.source_instance_id
      WHERE s.connector = ? AND b.status = 'accepted'
      ORDER BY b.accepted_at, b.id
      LIMIT ?
      """,
      [connector, min(limit, 500)]
    )
    |> Enum.map(&project_batch(&1["id"]))
  end

  def get_receipt(batch_id) when is_integer(batch_id) do
    query_maps(
      """
      SELECT b.id, b.source_instance_id, b.idempotency_key, b.schema_version,
             b.payload_hash, b.projection_mode, b.status,
             b.object_count, b.projected_count, b.unmapped_count, b.attempt_count,
             b.failure_phase, b.failure_code, b.accepted_at, b.projected_at, b.failed_at,
             s.connector, b.transport_kind, b.transport_ref
      FROM health_ingest_batches b
      JOIN health_source_instances s ON s.id = b.source_instance_id
      WHERE b.id = ?
      """,
      [batch_id]
    )
    |> List.first()
  end

  @doc false
  def get_batch_object_revisions(batch_id) when is_integer(batch_id) and batch_id > 0 do
    query_maps(
      """
      SELECT batch_object.ordinal, object.revision,
             CASE
               WHEN object.revision = (
                 SELECT MAX(head.revision)
                 FROM health_source_objects head
                 WHERE head.source_instance_id = object.source_instance_id
                   AND head.resource_kind = object.resource_kind
                   AND head.external_id = object.external_id
               ) THEN 'head'
               ELSE 'historical'
             END AS disposition
      FROM health_ingest_batch_objects batch_object
      JOIN health_source_objects object ON object.id = batch_object.source_object_id
      WHERE batch_object.batch_id = ?
      ORDER BY batch_object.ordinal
      """,
      [batch_id]
    )
  end

  def get_batch_object_revisions(_batch_id), do: []

  defp accept_in_transaction(
         command,
         :mixed,
         provider_revision_policy,
         projection_mode
       ) do
    now = System.system_time(:millisecond)
    source_instance_id = ensure_source_instance!(command["source"], now)
    payload_hash = batch_hash(command, :mixed)

    case find_batch(
           source_instance_id,
           command["source"]["transport_kind"],
           command["idempotency_key"]
         ) do
      %{"payload_hash" => ^payload_hash, "id" => batch_id} ->
        get_receipt(batch_id) |> Map.put("operation", "duplicate")

      %{} ->
        Repo.rollback(:idempotency_conflict)

      nil ->
        command =
          assign_revisions!(
            command,
            source_instance_id,
            :mixed,
            provider_revision_policy,
            command["source"]["transport_kind"]
          )

        persist_new_batch!(
          source_instance_id,
          command,
          payload_hash,
          projection_mode,
          now
        )
    end
  end

  defp accept_in_transaction(
         command,
         revision_policy,
         provider_revision_policy,
         projection_mode
       ) do
    now = System.system_time(:millisecond)
    source_instance_id = ensure_source_instance!(command["source"], now)

    command =
      assign_revisions!(
        command,
        source_instance_id,
        revision_policy,
        provider_revision_policy,
        command["source"]["transport_kind"]
      )

    payload_hash = batch_hash(command, revision_policy)

    persist_new_batch!(source_instance_id, command, payload_hash, projection_mode, now)
  end

  defp persist_new_batch!(source_instance_id, command, payload_hash, projection_mode, now) do
    case insert_batch_if_new!(
           source_instance_id,
           command,
           payload_hash,
           projection_mode,
           now
         ) do
      {:inserted, batch_id} ->
        persist_source_objects!(source_instance_id, batch_id, command["objects"], now)
        get_receipt(batch_id) |> Map.put("operation", "accepted")

      :existing ->
        case find_batch(
               source_instance_id,
               command["source"]["transport_kind"],
               command["idempotency_key"]
             ) do
          %{"payload_hash" => ^payload_hash, "id" => batch_id} ->
            get_receipt(batch_id) |> Map.put("operation", "duplicate")

          _existing ->
            Repo.rollback(:idempotency_conflict)
        end
    end
  end

  defp ensure_source_instance!(source, now) do
    source_ref = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    Repo.query!(
      """
      INSERT INTO health_source_instances (
        source_ref, connector, connection_id, status, created_at, updated_at
      ) VALUES (?, ?, ?, 'active', ?, ?)
      ON CONFLICT (connector, connection_id) DO NOTHING
      """,
      [source_ref, source["connector"], source["connection_id"], now, now]
    )

    [row] =
      query_maps(
        "SELECT id FROM health_source_instances WHERE connector = ? AND connection_id = ?",
        [source["connector"], source["connection_id"]]
      )

    row["id"]
  end

  defp find_batch(source_instance_id, transport_kind, idempotency_key) do
    query_maps(
      "SELECT id, payload_hash FROM health_ingest_batches WHERE source_instance_id = ? AND transport_kind = ? AND idempotency_key = ?",
      [source_instance_id, transport_kind, idempotency_key]
    )
    |> List.first()
  end

  defp insert_batch_if_new!(
         source_instance_id,
         command,
         payload_hash,
         projection_mode,
         now
       ) do
    result =
      Repo.query!(
        """
        INSERT INTO health_ingest_batches (
          source_instance_id, transport_kind, transport_ref, idempotency_key, schema_version,
          payload_hash, projection_mode, status, object_count, accepted_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, 'accepted', ?, ?)
        ON CONFLICT (source_instance_id, transport_kind, idempotency_key) DO NOTHING
        RETURNING id
        """,
        [
          source_instance_id,
          command["source"]["transport_kind"],
          command["source"]["transport_ref"],
          command["idempotency_key"],
          command["schema_version"],
          payload_hash,
          projection_mode,
          length(command["objects"]),
          now
        ]
      )

    case result.rows do
      [[batch_id]] -> {:inserted, batch_id}
      [] -> :existing
    end
  end

  defp persist_source_objects!(source_instance_id, batch_id, objects, now) do
    Enum.with_index(objects)
    |> Enum.each(fn {object, ordinal} ->
      payload_hash = CanonicalHash.sha256(object)
      source_hash = source_hash(object)
      envelope_json = Jason.encode!(object)

      existing_source_hash =
        query_maps(
          """
          SELECT source_hash
          FROM health_source_objects
          WHERE source_instance_id = ? AND resource_kind = ? AND external_id = ? AND revision = ?
          LIMIT 1
          """,
          [
            source_instance_id,
            object["resource_kind"],
            object["external_id"],
            object["revision"]
          ]
        )
        |> List.first()

      if existing_source_hash && existing_source_hash["source_hash"] != source_hash do
        Repo.rollback(:source_revision_conflict)
      end

      Repo.query!(
        """
        INSERT INTO health_source_objects (
          source_instance_id, accepted_batch_id, resource_kind, external_id, revision,
          provider_revision, mapping_version, operation, producer, device_id, device_model,
          lineage_key, started_at, ended_at, local_date, time_semantics, timezone,
          source_hash, payload_hash, envelope_json, unmapped_count, projection_state, is_current,
          received_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'accepted', 0, ?)
        ON CONFLICT (source_instance_id, resource_kind, external_id, revision, mapping_version) DO NOTHING
        """,
        [
          source_instance_id,
          batch_id,
          object["resource_kind"],
          object["external_id"],
          object["revision"],
          object["provider_revision"],
          object["mapping_version"],
          object["operation"],
          object["producer"],
          object["device_id"],
          object["device_model"],
          object["lineage_key"],
          object["started_at"],
          object["ended_at"],
          object["local_date"],
          object["time_semantics"],
          object["timezone"],
          source_hash,
          payload_hash,
          envelope_json,
          object["unmapped_count"],
          now
        ]
      )

      [stored] =
        query_maps(
          """
          SELECT id, payload_hash, operation, mapping_version
          FROM health_source_objects
          WHERE source_instance_id = ? AND resource_kind = ? AND external_id = ?
            AND revision = ? AND mapping_version = ?
          """,
          [
            source_instance_id,
            object["resource_kind"],
            object["external_id"],
            object["revision"],
            object["mapping_version"]
          ]
        )

      if stored["payload_hash"] != payload_hash or stored["operation"] != object["operation"] or
           stored["mapping_version"] != object["mapping_version"] do
        Repo.rollback(:mapping_nondeterminism)
      end

      Repo.query!(
        """
        INSERT INTO health_ingest_batch_objects (batch_id, source_object_id, ordinal)
        VALUES (?, ?, ?)
        """,
        [batch_id, stored["id"], ordinal]
      )
    end)
  end

  defp project_valid_batch(batch_id, objects, receipt) do
    compatibility = CompatibilityProjection.for_connector(receipt["connector"])

    result =
      Repo.transaction(
        fn ->
          current_receipt = get_receipt(batch_id)

          if current_receipt["status"] == "projected" do
            {Map.put(current_receipt, "operation", "duplicate"), :noop}
          else
            Repo.query!(
              """
              UPDATE health_ingest_batches
              SET attempt_count = attempt_count + 1, failure_phase = NULL, failure_code = NULL,
                  failed_at = NULL, updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
              WHERE id = ?
              """,
              [batch_id]
            )

            {projected_count, affected_keys, activated_objects} =
              activate_objects!(objects, current_receipt)

            Projection.rebuild!(affected_keys)
            SleepProjector.rebuild_for_objects!(objects)

            compatibility_result =
              CompatibilityProjection.project!(
                compatibility,
                objects,
                activated_objects,
                current_receipt
              )

            unmapped_count = Enum.reduce(objects, 0, &(&1["unmapped_count"] + &2))
            now = System.system_time(:millisecond)

            Repo.query!(
              """
              UPDATE health_ingest_batches
              SET status = 'projected', projected_count = ?, unmapped_count = ?, projected_at = ?,
                  updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
              WHERE id = ?
              """,
              [projected_count, unmapped_count, now, batch_id]
            )

            {get_receipt(batch_id) |> Map.put("operation", "projected"), compatibility_result}
          end
        end,
        mode: :immediate
      )

    case result do
      {:ok, {projected_receipt, compatibility_result}} ->
        CompatibilityProjection.after_commit(compatibility, compatibility_result)
        {:ok, projected_receipt}

      {:error, reason} ->
        fail_batch(batch_id, "projection", reason)
    end
  rescue
    _ -> fail_batch(batch_id, "projection", :storage_error)
  end

  defp activate_objects!(objects, receipt) do
    Enum.reduce(objects, {0, [], []}, fn object, {count, keys, activated} ->
      current = current_source_object(object)

      cond do
        current && current["id"] == object["id"] && current["is_current"] == 1 ->
          {count + 1, keys, activated}

        stale_object?(current, object) && skippable_apple_stale?(object, receipt) ->
          mark_superseded!(object)
          {count, keys, activated}

        current && current["revision"] > object["revision"] ->
          Repo.rollback(:stale_revision)

        current && current["revision"] == object["revision"] &&
            current["mapping_version"] >= object["mapping_version"] ->
          Repo.rollback(:stale_mapping_version)

        true ->
          old_keys = if current, do: Projection.affected_keys_for_object(current["id"]), else: []

          if current do
            Repo.query!(
              """
              UPDATE health_source_objects
              SET is_current = 0, projection_state = 'superseded'
              WHERE id = ?
              """,
              [current["id"]]
            )
          end

          envelope = object["envelope"]

          if object["operation"] == "upsert" do
            Projection.insert_children!(object["id"], envelope)
          end

          now = System.system_time(:millisecond)

          if object["operation"] == "delete" do
            Repo.query!(
              """
              UPDATE health_source_objects
              SET projection_state = 'tombstoned', is_current = 1, projected_at = ?, tombstoned_at = ?
              WHERE id = ?
              """,
              [now, now, object["id"]]
            )
          else
            Repo.query!(
              """
              UPDATE health_source_objects
              SET projection_state = 'projected', is_current = 1, projected_at = ?, tombstoned_at = NULL
              WHERE id = ?
              """,
              [now, object["id"]]
            )
          end

          new_keys = Projection.affected_keys_for_object(object["id"])
          {count + 1, old_keys ++ new_keys ++ keys, [object | activated]}
      end
    end)
  end

  defp stale_object?(nil, _object), do: false

  defp stale_object?(current, object) do
    current["revision"] > object["revision"] or
      (current["revision"] == object["revision"] and
         current["mapping_version"] >= object["mapping_version"])
  end

  defp skippable_apple_stale?(object, %{"connector" => "apple_health"}) do
    get_in(object, ["envelope", "revision_mode"]) in ["immutable", "content"]
  end

  defp skippable_apple_stale?(_object, _receipt), do: false

  defp mark_superseded!(object) do
    Repo.query!(
      """
      UPDATE health_source_objects
      SET projection_state = 'superseded', is_current = 0,
          projected_at = COALESCE(projected_at, CAST(unixepoch('subsec') * 1000 AS INTEGER))
      WHERE id = ? AND is_current = 0
      """,
      [object["id"]]
    )
  end

  defp current_source_object(object) do
    query_maps(
      """
      SELECT id, revision, mapping_version, is_current
      FROM health_source_objects
      WHERE source_instance_id = ? AND resource_kind = ? AND external_id = ? AND is_current = 1
      """,
      [object["source_instance_id"], object["resource_kind"], object["external_id"]]
    )
    |> List.first()
  end

  defp load_batch_objects(batch_id) do
    query_maps(
      """
      SELECT so.id, so.source_instance_id, so.resource_kind, so.external_id, so.revision,
             so.mapping_version, so.operation, so.source_hash, so.payload_hash,
             so.unmapped_count, so.envelope_json
      FROM health_ingest_batch_objects bo
      JOIN health_source_objects so ON so.id = bo.source_object_id
      WHERE bo.batch_id = ?
      ORDER BY bo.ordinal
      """,
      [batch_id]
    )
    |> Enum.map(fn row -> Map.put(row, "envelope", Jason.decode!(row["envelope_json"])) end)
  end

  defp validate_objects(objects) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      case validate_object(object) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_object(object) do
    envelope = object["envelope"]

    with :ok <- exact_hash(envelope, object["payload_hash"]),
         :ok <- validate_operation(envelope),
         :ok <- validate_object_metadata(envelope),
         :ok <- unique_child_keys(envelope),
         :ok <- validate_observations(envelope["observations"]),
         :ok <- validate_sessions(envelope["sessions"], envelope["timezone"]),
         :ok <- validate_assessments(envelope["assessments"], envelope["producer"]) do
      :ok
    end
  end

  defp exact_hash(envelope, expected) do
    if CanonicalHash.sha256(envelope) == expected,
      do: :ok,
      else: {:error, :stored_envelope_hash_mismatch}
  end

  defp validate_operation(%{"operation" => "delete"} = envelope) do
    if Enum.all?(~w(observations sessions assessments), &((envelope[&1] || []) == [])),
      do: :ok,
      else: {:error, :delete_contains_projection_data}
  end

  defp validate_operation(%{"operation" => "upsert", "producer" => producer})
       when is_binary(producer) and producer != "",
       do: :ok

  defp validate_operation(_), do: {:error, :invalid_operation}

  defp validate_object_metadata(%{"operation" => "delete"}), do: :ok

  defp validate_object_metadata(envelope) do
    with :ok <- valid_local_date(envelope["local_date"]),
         :ok <- valid_time_semantics(envelope["time_semantics"]),
         :ok <- valid_optional_datetime(envelope["started_at"]),
         :ok <- valid_optional_datetime(envelope["ended_at"]),
         :ok <- valid_optional_timezone(envelope["timezone"]),
         :ok <- valid_object_interval(envelope["started_at"], envelope["ended_at"]) do
      :ok
    end
  end

  defp unique_child_keys(envelope) do
    Enum.reduce_while(~w(observations sessions assessments), :ok, fn collection, :ok ->
      items = envelope[collection]

      if Enum.all?(items, &is_map/1) do
        keys = Enum.map(items, & &1["key"])

        if Enum.all?(keys, &is_binary/1) and length(keys) == MapSet.size(MapSet.new(keys)) do
          {:cont, :ok}
        else
          {:halt, {:error, :duplicate_child_key}}
        end
      else
        {:halt, {:error, :invalid_collection}}
      end
    end)
  end

  defp validate_observations(observations) do
    validate_collection(observations, &MetricCatalog.validate_observation/1)
  end

  defp validate_sessions(sessions, timezone) do
    validate_collection(sessions, &MetricCatalog.validate_session(&1, timezone))
  end

  defp validate_assessments(assessments, producer) do
    validate_collection(assessments, &MetricCatalog.validate_assessment(&1, producer))
  end

  defp validate_collection(items, validator) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case validator.(item) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp fail_batch(batch_id, phase, reason) do
    now = System.system_time(:millisecond)
    code = normalize_error(reason)

    Repo.query!(
      """
      UPDATE health_ingest_batches
      SET status = 'failed', failure_phase = ?, failure_code = ?, failed_at = ?,
          attempt_count = attempt_count + 1,
          updated_at = CAST(unixepoch('subsec') * 1000 AS INTEGER)
      WHERE id = ? AND status != 'projected'
      """,
      [phase, code, now, batch_id]
    )

    receipt = get_receipt(batch_id)

    if receipt && receipt["status"] == "projected" do
      {:ok, Map.put(receipt, "operation", "duplicate")}
    else
      {:error, %{"code" => code, "receipt" => receipt}}
    end
  end

  defp normalize_command(command, revision_policy) do
    cond do
      not json_term?(command) ->
        {:error, :invalid_json_shape}

      not is_map(command) ->
        {:error, :invalid_command}

      true ->
        source = command["source"]
        objects = command["objects"]

        with :ok <- validate_source(source),
             :ok <- bounded_string(command["idempotency_key"], 256),
             :ok <- exact_schema_version(command["schema_version"]),
             :ok <- object_count(objects),
             {:ok, normalized_objects} <- normalize_objects(objects, revision_policy) do
          {:ok,
           %{
             "source" => source,
             "idempotency_key" => command["idempotency_key"],
             "schema_version" => command["schema_version"],
             "objects" => normalized_objects
           }}
        end
    end
  rescue
    _ -> {:error, :invalid_envelope}
  end

  defp validate_source(source) when is_map(source) do
    with :ok <- slug(source["connector"], 80),
         :ok <- bounded_string(source["connection_id"], 256),
         :ok <- member(source["transport_kind"], @transport_kinds),
         :ok <- optional_bounded_string(source["transport_ref"], 128) do
      :ok
    end
  end

  defp validate_source(_), do: {:error, :invalid_source}

  defp exact_schema_version(@schema_version), do: :ok
  defp exact_schema_version(_), do: {:error, :unsupported_schema_version}

  defp object_count(objects)
       when is_list(objects) and objects != [] and length(objects) <= @max_objects,
       do: :ok

  defp object_count(_), do: {:error, :invalid_object_count}

  defp normalize_objects(objects, revision_policy) do
    mapper = fn object ->
      object =
        if revision_policy == :source_hash and is_map(object),
          do: Map.put_new(object, "revision", 1),
          else: object

      normalize_object(object)
    end

    with {:ok, normalized} <- map_ok(objects, mapper),
         :ok <- unique_logical_objects(normalized),
         :ok <- batch_size(normalized) do
      {:ok, normalized}
    end
  end

  defp normalize_object(object) when is_map(object) do
    normalized =
      object
      |> Map.put_new("operation", "upsert")
      |> Map.put_new("mapping_version", 1)
      |> Map.put_new("device_id", "")
      |> Map.update!("device_id", &(&1 || ""))
      |> Map.put_new("payload", %{})
      |> Map.put_new("unmapped_count", 0)
      |> Map.put_new("observations", [])
      |> Map.put_new("sessions", [])
      |> Map.put_new("assessments", [])
      |> inherit_child_defaults()
      |> canonicalize_times()

    with :ok <- slug(normalized["resource_kind"], 120),
         :ok <- bounded_string(normalized["external_id"], 512),
         :ok <- positive_integer(normalized["revision"]),
         :ok <- positive_integer(normalized["mapping_version"]),
         :ok <- optional_string(normalized["provider_revision"], 256),
         :ok <- member(normalized["operation"], ~w(upsert delete)),
         :ok <- operation_producer(normalized["operation"], normalized["producer"]),
         :ok <- optional_string(normalized["device_id"], 256),
         :ok <- optional_string(normalized["device_model"], 256),
         :ok <- optional_string(normalized["lineage_key"], 512),
         :ok <- optional_string(normalized["timezone"], 80),
         :ok <- nonnegative_integer(normalized["unmapped_count"]),
         :ok <- collections(normalized),
         :ok <- envelope_size(normalized) do
      {:ok, normalized}
    end
  end

  defp normalize_object(_), do: {:error, :invalid_object}

  defp inherit_child_defaults(object) do
    observations =
      Enum.map(object["observations"] || [], fn observation ->
        observation
        |> Map.put_new("started_at", object["started_at"])
        |> Map.put_new("ended_at", object["ended_at"])
        |> Map.put_new("local_date", object["local_date"])
        |> Map.put_new("time_semantics", object["time_semantics"])
        |> Map.put_new("completeness", "unknown")
      end)

    assessments =
      Enum.map(object["assessments"] || [], fn assessment ->
        assessment
        |> Map.put_new("state", "available")
        |> Map.put_new("period_start", object["started_at"])
        |> Map.put_new("period_end", object["ended_at"])
        |> Map.put_new("local_date", object["local_date"])
        |> Map.put_new("time_semantics", object["time_semantics"])
        |> Map.put_new("completeness", "unknown")
      end)

    sessions =
      Enum.map(object["sessions"] || [], fn session ->
        session
        |> Map.put_new("provider_type", nil)
        |> Map.put_new("completeness", "unknown")
        |> Map.put_new("segments", [])
      end)

    object
    |> Map.put("observations", observations)
    |> Map.put("assessments", assessments)
    |> Map.put("sessions", sessions)
  end

  defp canonicalize_times(object) do
    object
    |> canonicalize_fields(~w(started_at ended_at))
    |> Map.update!(
      "observations",
      &Enum.map(&1, fn item -> canonicalize_fields(item, ~w(started_at ended_at)) end)
    )
    |> Map.update!(
      "assessments",
      &Enum.map(&1, fn item -> canonicalize_fields(item, ~w(period_start period_end)) end)
    )
    |> Map.update!("sessions", fn sessions ->
      Enum.map(sessions, fn session ->
        session
        |> canonicalize_fields(~w(started_at ended_at))
        |> Map.update!("segments", fn segments ->
          Enum.map(segments, &canonicalize_fields(&1, ~w(started_at ended_at)))
        end)
      end)
    end)
  end

  defp canonicalize_fields(map, fields) do
    Enum.reduce(fields, map, fn field, acc ->
      Map.update(acc, field, nil, &canonical_datetime/1)
    end)
  end

  defp canonical_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        datetime
        |> DateTime.shift_zone!("Etc/UTC")
        |> DateTime.to_iso8601()

      _ ->
        value
    end
  end

  defp canonical_datetime(value), do: value

  defp unique_logical_objects(objects) do
    keys = Enum.map(objects, &[&1["resource_kind"], &1["external_id"]])
    if length(keys) == MapSet.size(MapSet.new(keys)), do: :ok, else: {:error, :duplicate_object}
  end

  defp batch_size(objects) do
    size = Enum.reduce(objects, 0, &(byte_size(Jason.encode!(&1)) + &2))
    if size <= @max_batch_bytes, do: :ok, else: {:error, :batch_too_large}
  end

  defp collections(object) do
    if is_map(object["payload"]) and
         Enum.all?(~w(observations sessions assessments), &is_list(object[&1])) do
      :ok
    else
      {:error, :invalid_collection}
    end
  end

  defp envelope_size(object) do
    if byte_size(Jason.encode!(object)) <= @max_envelope_bytes,
      do: :ok,
      else: {:error, :envelope_too_large}
  end

  defp batch_hash(command, :explicit) do
    CanonicalHash.sha256(%{
      "source" => command["source"],
      "schema_version" => command["schema_version"],
      "objects" => command["objects"]
    })
  end

  defp batch_hash(command, :mixed) do
    CanonicalHash.sha256(%{
      "source" => command["source"],
      "schema_version" => command["schema_version"],
      "objects" =>
        Enum.map(command["objects"], fn object ->
          summary = %{
            "resource_kind" => object["resource_kind"],
            "external_id" => object["external_id"],
            "source_hash" => source_hash(object)
          }

          summary =
            case raw_apple_metadata_timezone(object) do
              nil -> summary
              raw -> Map.put(summary, "metadata_evidence_hash", CanonicalHash.sha256(raw))
            end

          case quantity_series_evidence_hash(object) do
            nil -> summary
            evidence_hash -> Map.put(summary, "evidence_hash", evidence_hash)
          end
        end)
    })
  end

  defp batch_hash(command, :source_hash) do
    CanonicalHash.sha256(%{
      "source" => command["source"],
      "schema_version" => command["schema_version"],
      "objects" => Enum.map(command["objects"], &Map.delete(&1, "revision"))
    })
  end

  defp source_hash(object) do
    object
    |> without_apple_metadata_enrichment()
    |> without_quantity_series()
    |> with_legacy_apple_sleep_payload_labels()
    |> Map.take(~w(
      resource_kind external_id provider_revision operation producer device_id
      device_model lineage_key started_at ended_at timezone payload revision_inputs
    ))
    |> CanonicalHash.sha256()
  end

  defp without_apple_metadata_enrichment(
         %{"resource_kind" => "apple_health." <> _rest, "payload" => payload} = object
       )
       when is_map(payload) do
    metadata =
      payload
      |> Map.get("metadata", %{})
      |> Map.delete("raw_time_zone")

    Map.put(object, "payload", Map.put(payload, "metadata", metadata))
  end

  defp without_apple_metadata_enrichment(object), do: object

  defp without_quantity_series(
         %{"resource_kind" => "apple_health.quantity_sample", "payload" => payload} = object
       )
       when is_map(payload),
       do:
         Map.put(
           object,
           "payload",
           Map.drop(payload, ["series", "series_manifest"])
         )

  defp without_quantity_series(object), do: object

  # Schema 1 exposed the derived sleep-stage label in the provider payload.
  # Later schemas keep that label only in the typed session segment, but source
  # identity and idempotency evidence must remain stable across the shape-only
  # mapping upgrade. Reconstruct the legacy shape only for hashing; the stored
  # v2/v3 envelope remains provider-evidence-only.
  defp with_legacy_apple_sleep_payload_labels(
         %{
           "resource_kind" => "apple_health.sleep_session",
           "payload" => %{"segments" => payload_segments} = payload,
           "sessions" => sessions
         } = object
       )
       when is_list(payload_segments) and is_list(sessions) do
    canonical_by_key =
      sessions
      |> Enum.flat_map(&Map.get(&1, "segments", []))
      |> Map.new(fn segment -> {segment["key"], segment["canonical_label"]} end)

    legacy_segments =
      Enum.map(payload_segments, fn segment ->
        case Map.fetch(canonical_by_key, segment["key"]) do
          {:ok, canonical_label} -> Map.put(segment, "canonical_label", canonical_label)
          :error -> segment
        end
      end)

    Map.put(object, "payload", Map.put(payload, "segments", legacy_segments))
  end

  defp with_legacy_apple_sleep_payload_labels(object), do: object

  defp raw_apple_metadata_timezone(%{
         "resource_kind" => "apple_health." <> _rest,
         "payload" => %{"metadata" => %{"raw_time_zone" => raw}}
       }),
       do: raw

  defp raw_apple_metadata_timezone(_object), do: nil

  defp quantity_series_evidence_hash(%{
         "resource_kind" => "apple_health.quantity_sample",
         "payload" => %{"series" => series}
       })
       when is_list(series),
       do: CanonicalHash.sha256(series)

  defp quantity_series_evidence_hash(%{
         "resource_kind" => "apple_health.quantity_sample",
         "payload" => %{"series_manifest" => %{"series_hash" => series_hash}}
       })
       when is_binary(series_hash),
       do: series_hash

  defp quantity_series_evidence_hash(_object), do: nil

  defp assign_revisions!(
         command,
         _source_instance_id,
         :explicit,
         _provider_revision_policy,
         _transport_kind
       ),
       do: command

  defp assign_revisions!(
         command,
         source_instance_id,
         :mixed,
         _provider_revision_policy,
         _transport_kind
       ) do
    objects =
      command["objects"]
      |> Enum.with_index()
      |> Enum.map(fn {object, ordinal} ->
        revision =
          case object["revision_mode"] do
            "immutable" ->
              immutable_revision!(source_instance_id, object, ordinal)

            "content" ->
              next_mixed_revision(source_instance_id, object, ordinal)

            _unknown ->
              Repo.rollback(:invalid_revision_mode)
          end

        object
        |> Map.put("revision", revision)
        |> Map.delete("base_revision")
      end)

    Map.put(command, "objects", objects)
  end

  defp assign_revisions!(
         command,
         source_instance_id,
         :source_hash,
         provider_revision_policy,
         transport_kind
       ) do
    objects =
      Enum.map(command["objects"], fn object ->
        Map.put(
          object,
          "revision",
          next_source_revision(
            source_instance_id,
            object,
            provider_revision_policy,
            transport_kind
          )
        )
      end)

    Map.put(command, "objects", objects)
  end

  defp next_mixed_revision(source_instance_id, object, ordinal) do
    next_hash = source_hash(object)

    historical_revision =
      query_maps(
        """
        SELECT revision
        FROM health_source_objects
        WHERE source_instance_id = ? AND resource_kind = ? AND external_id = ?
          AND source_hash = ?
        ORDER BY revision ASC, mapping_version DESC, id ASC
        LIMIT 1
        """,
        [
          source_instance_id,
          object["resource_kind"],
          object["external_id"],
          next_hash
        ]
      )
      |> List.first()

    latest = latest_mixed_revision(source_instance_id, object)

    base_revision = object["base_revision"]

    cond do
      object["operation"] == "upsert" && latest && latest["operation"] == "delete" ->
        rollback_tombstoned!(ordinal)

      latest && latest["source_hash"] == next_hash ->
        latest["revision"]

      historical_revision && latest && base_revision == latest["revision"] ->
        latest["revision"] + 1

      historical_revision ->
        rollback_stale_base!(ordinal, latest)

      object["operation"] == "delete" && latest ->
        latest["revision"] + 1

      object["operation"] == "delete" ->
        1

      is_nil(latest) && base_revision == 0 ->
        1

      latest && base_revision == latest["revision"] ->
        latest["revision"] + 1

      true ->
        rollback_stale_base!(ordinal, latest)
    end
  end

  defp immutable_revision!(source_instance_id, object, ordinal) do
    case latest_mixed_revision(source_instance_id, object) do
      %{"operation" => "delete"} -> rollback_tombstoned!(ordinal)
      _latest_or_nil -> 1
    end
  end

  defp rollback_stale_base!(ordinal, nil) do
    Repo.rollback(
      {:mixed_revision_conflict, :stale_base_revision,
       %{
         "ordinal" => ordinal,
         "expected_base_revision" => 0,
         "disposition" => "reread_and_retry"
       }}
    )
  end

  defp rollback_stale_base!(ordinal, latest) do
    Repo.rollback(
      {:mixed_revision_conflict, :stale_base_revision,
       %{
         "ordinal" => ordinal,
         "expected_base_revision" => latest["revision"],
         "disposition" => "reread_and_retry"
       }}
    )
  end

  defp rollback_tombstoned!(ordinal) do
    Repo.rollback(
      {:mixed_revision_conflict, :source_object_tombstoned,
       %{"ordinal" => ordinal, "disposition" => "tombstoned"}}
    )
  end

  defp latest_mixed_revision(source_instance_id, object) do
    query_maps(
      """
      SELECT revision, operation, source_hash
      FROM health_source_objects
      WHERE source_instance_id = ? AND resource_kind = ? AND external_id = ?
      ORDER BY revision DESC, mapping_version DESC, id DESC
      LIMIT 1
      """,
      [source_instance_id, object["resource_kind"], object["external_id"]]
    )
    |> List.first()
  end

  defp next_source_revision(
         source_instance_id,
         object,
         provider_revision_policy,
         transport_kind
       ) do
    next_hash = source_hash(object)

    latest =
      query_maps(
        """
        SELECT object.revision, object.source_hash, object.provider_revision,
               EXISTS (
                 SELECT 1
                 FROM health_ingest_batch_objects batch_object
                 JOIN health_ingest_batches linked_batch ON linked_batch.id = batch_object.batch_id
                 WHERE batch_object.source_object_id = object.id
                   AND linked_batch.transport_kind != 'legacy'
               ) AS seen_nonlegacy
        FROM health_source_objects object
        WHERE object.source_instance_id = ? AND object.resource_kind = ?
          AND object.external_id = ?
        ORDER BY object.revision DESC, object.mapping_version DESC, object.id DESC
        LIMIT 1
        """,
        [source_instance_id, object["resource_kind"], object["external_id"]]
      )
      |> List.first()

    case {provider_revision_policy, latest} do
      {:monotonic_integer, latest} ->
        next_monotonic_revision!(
          object["provider_revision"],
          next_hash,
          latest,
          transport_kind
        )

      {:unordered, latest} ->
        next_unordered_revision(next_hash, latest)
    end
  end

  defp next_unordered_revision(next_hash, latest) do
    case latest do
      nil -> 1
      %{"source_hash" => ^next_hash, "revision" => revision} -> revision
      %{"revision" => revision} -> revision + 1
    end
  end

  defp next_monotonic_revision!(provider_revision, next_hash, latest, transport_kind) do
    incoming = parse_nonnegative_revision(provider_revision)

    if is_nil(incoming) do
      Repo.rollback(:invalid_provider_revision)
    end

    case latest do
      nil ->
        1

      %{"source_hash" => ^next_hash, "revision" => revision} ->
        revision

      %{
        "provider_revision" => previous,
        "revision" => revision,
        "seen_nonlegacy" => seen_nonlegacy
      } ->
        case parse_nonnegative_revision(previous) do
          nil -> revision + 1
          prior when incoming > prior -> revision + 1
          prior when incoming < prior -> Repo.rollback(:stale_provider_revision)
          _same when seen_nonlegacy == 0 and transport_kind != "legacy" -> revision + 1
          _same -> Repo.rollback(:provider_revision_conflict)
        end
    end
  end

  defp parse_nonnegative_revision(value) when is_integer(value) and value >= 0, do: value

  defp parse_nonnegative_revision(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> parsed
      _ -> nil
    end
  end

  defp parse_nonnegative_revision(_value), do: nil

  defp map_ok(items, mapper) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case mapper.(item) do
        {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp json_term?(value) when is_map(value) do
    Enum.all?(value, fn {key, item} -> is_binary(key) and json_term?(item) end)
  end

  defp json_term?(value) when is_list(value), do: Enum.all?(value, &json_term?/1)

  defp json_term?(value),
    do: is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value)

  defp slug(value, max) when is_binary(value) and byte_size(value) <= max do
    if Regex.match?(~r/^[a-z0-9][a-z0-9._-]*$/, value), do: :ok, else: {:error, :invalid_slug}
  end

  defp slug(_, _), do: {:error, :invalid_slug}

  defp optional_slug(nil, _max), do: :ok
  defp optional_slug(value, max), do: slug(value, max)

  defp operation_producer("upsert", producer), do: slug(producer, 120)
  defp operation_producer("delete", producer), do: optional_slug(producer, 120)

  defp bounded_string(value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max,
       do: :ok

  defp bounded_string(_, _), do: {:error, :invalid_string}

  defp optional_bounded_string(nil, _max), do: :ok
  defp optional_bounded_string(value, max), do: bounded_string(value, max)

  defp optional_string(nil, _max), do: :ok
  defp optional_string("", _max), do: :ok

  defp optional_string(value, max) when is_binary(value) and byte_size(value) <= max,
    do: :ok

  defp optional_string(_, _), do: {:error, :invalid_string}

  defp positive_integer(value) when is_integer(value) and value > 0, do: :ok
  defp positive_integer(_), do: {:error, :invalid_positive_integer}

  defp nonnegative_integer(value) when is_integer(value) and value >= 0, do: :ok
  defp nonnegative_integer(_), do: {:error, :invalid_nonnegative_integer}

  defp member(value, values) do
    if value in values, do: :ok, else: {:error, :invalid_enum_value}
  end

  defp validate_projection_mode(mode)
       when mode in ~w(live historical_backfill recovery_backfill reprojection),
       do: :ok

  defp validate_projection_mode(_), do: {:error, :invalid_projection_mode}

  defp validate_provider_revision_policy(policy)
       when policy in [:unordered, :monotonic_integer],
       do: :ok

  defp validate_provider_revision_policy(_policy),
    do: {:error, :invalid_provider_revision_policy}

  defp valid_local_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_local_date}
    end
  end

  defp valid_local_date(_), do: {:error, :invalid_local_date}

  defp valid_time_semantics(value), do: member(value, @time_semantics)

  defp valid_optional_datetime(nil), do: :ok

  defp valid_optional_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _, _} -> :ok
      _ -> {:error, :invalid_datetime}
    end
  end

  defp valid_optional_datetime(_), do: {:error, :invalid_datetime}

  defp valid_optional_timezone(nil), do: :ok

  defp valid_optional_timezone(timezone) when is_binary(timezone) do
    case DateTime.shift_zone(~U[2000-01-01 00:00:00Z], timezone) do
      {:ok, _datetime} -> :ok
      _ -> {:error, :invalid_timezone}
    end
  end

  defp valid_optional_timezone(_), do: {:error, :invalid_timezone}

  defp valid_object_interval(nil, nil), do: :ok
  defp valid_object_interval(_started_at, nil), do: :ok
  defp valid_object_interval(nil, _ended_at), do: {:error, :invalid_interval}

  defp valid_object_interval(started_at, ended_at) do
    with {:ok, started, _} <- DateTime.from_iso8601(started_at),
         {:ok, ended, _} <- DateTime.from_iso8601(ended_at),
         comparison when comparison in [:lt, :eq] <- DateTime.compare(started, ended) do
      :ok
    else
      _ -> {:error, :invalid_interval}
    end
  end

  defp normalize_error({:error, reason}), do: normalize_error(reason)
  defp normalize_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_error(reason) when is_binary(reason), do: reason
  defp normalize_error(_), do: "storage_error"

  defp query_maps(sql, params) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end
end
