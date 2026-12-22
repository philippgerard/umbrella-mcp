defmodule Mcp.Crm.ChatActivity do
  @moduledoc """
  Privacy-minimized, metadata-only chat activity owned by the CRM context.

  Intake accepts absolute daily snapshots for direct Signal, Telegram, and
  WhatsApp conversations. The closed schema has no message-body, title,
  attachment, reaction, quote, or CRM-contact field; unknown keys fail the
  entire batch. Provider identifiers are HMACed before persistence, candidates
  never affect CRM reads, and a live CardDAV contact must be owner-confirmed
  before activity becomes visible or advances keep-in-touch cadence. Stable
  account/peer mappings are independent of installation-specific receipt
  sequences, so review and forget decisions survive bridge reinstallation.
  """

  alias Mcp.Crm.{DirectorySnapshot, IdentityMatcher}
  alias Mcp.DataSources.Events
  alias Mcp.Repos.Crm, as: Repo

  @source "beeper"
  @schema_version 1
  @networks ~w(signal telegram whatsapp)
  @statuses ~w(candidate confirmed ignored)
  @max_identities 200
  @max_activity_days 500
  @max_daily_count 100_000
  @max_coverage_days 7_305
  @max_batch_bytes 512_000
  @max_preflight_bytes 4_096
  @max_writer_lease_bytes 4_096
  @max_future_seconds 86_400
  @max_review_rows 100
  @max_bulk_review_rows 100
  @max_activity_rows 500
  @hard_storage_limits %{
    source_instances_global: 32,
    source_instances_per_account: 8,
    identities_global: 10_000,
    identities_per_account: 5_000,
    activity_days_global: 250_000,
    activity_days_per_account: 100_000,
    ingest_batches_per_source: 512
  }

  @top_keys ~w(schema_version source account_id batch_id sequence timezone coverage identities activity_days)
  @preflight_keys ~w(schema_version source account_id)
  @writer_lease_base_keys ~w(schema_version source operation grant_id)
  @writer_lease_epoch_keys ~w(schema_version source operation grant_id epoch)
  @writer_lease_operations ~w(acquire renew release)
  @writer_lease_seconds 300
  @writer_renew_after_seconds 75
  @coverage_keys ~w(from_utc to_utc complete)
  @identity_keys ~w(network peer_id display_name phone_e164 email username)
  @active_activity_keys ~w(network peer_id chat_type local_date first_at_utc last_at_utc inbound_count outbound_count)
  @deleted_activity_keys ~w(network peer_id chat_type local_date deleted)

  @doc "Validate and atomically accept one aggregate batch from a bridge installation."
  @spec ingest(String.t(), map()) :: {:ok, map()} | {:error, String.t() | map()}
  def ingest(installation_id, params), do: ingest(installation_id, params, nil)

  @doc "Validate and atomically accept one aggregate batch under an optional writer fence."
  @spec ingest(String.t(), map(), map() | nil | :invalid) ::
          {:ok, map()} | {:error, String.t() | map()}
  def ingest(installation_id, params, writer_fence)
      when is_binary(installation_id) and is_map(params) do
    with {:ok, installation_id} <- opaque_id(installation_id, "installation_id", 128),
         {:ok, batch} <- normalize_batch(params),
         {:ok, key} <- identity_key() do
      refs = %{
        installation: hmac(key, "installation", installation_id),
        account: hmac(key, "account", batch.account_id),
        batch: hmac(key, "batch", batch.batch_id)
      }

      result =
        Repo.transaction(
          fn -> ingest_transaction(batch, refs, key, writer_fence) end,
          mode: :immediate
        )

      case result do
        {:ok, {:ok, receipt}} ->
          if receipt["operation"] == "accepted", do: Events.broadcast_chat_activity()
          {:ok, receipt}

        {:error, {:intake, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, storage_error(reason)}
      end
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def ingest(_installation_id, _params, _writer_fence), do: {:error, "invalid_batch"}

  @doc """
  Return the non-mutating intake contract and next sequence for one bridge lane.

  The sequence is advisory setup/recovery state. It must never cause a client
  to renumber or discard an existing durable outbox.
  """
  @spec preflight(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def preflight(installation_id, params)
      when is_binary(installation_id) and is_map(params) do
    with {:ok, installation_id} <- opaque_id(installation_id, "installation_id", 128),
         {:ok, account_id} <- normalize_preflight(params),
         {:ok, key} <- identity_key(),
         {:ok, expected_sequence} <-
           expected_sequence(
             hmac(key, "installation", installation_id),
             hmac(key, "account", account_id)
           ) do
      {:ok,
       %{
         "schema_version" => @schema_version,
         "source" => @source,
         "timezone" => Application.get_env(:mcp, :local_tz, "Etc/UTC"),
         "expected_sequence" => expected_sequence,
         "limits" => intake_limits()
       }}
    end
  rescue
    _ -> {:error, "storage_error"}
  catch
    :exit, _reason -> {:error, "storage_error"}
  end

  def preflight(_installation_id, _params), do: {:error, "invalid_preflight"}

  @doc "Acquire, renew, or release the destination-wide Beeper writer lease."
  @spec writer_lease(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def writer_lease(installation_id, params)
      when is_binary(installation_id) and is_map(params) do
    with {:ok, installation_id} <- opaque_id(installation_id, "installation_id", 128),
         {:ok, request} <- normalize_writer_lease(params),
         {:ok, key} <- identity_key() do
      installation_hash = hmac(key, "installation", installation_id)
      grant_hash = hmac(key, "writer-grant", request.grant_id)

      case Repo.transaction(
             fn -> writer_lease_transaction(installation_hash, grant_hash, request) end,
             mode: :immediate
           ) do
        {:ok, {:ok, response}} ->
          Events.broadcast_chat_activity()
          {:ok, response}

        {:error, {:intake, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, storage_error(reason)}
      end
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def writer_lease(_installation_id, _params), do: {:error, "invalid_writer_lease"}

  @doc "Privacy-safe state of the destination-wide Beeper writer protocol."
  @spec writer_lease_status() :: {:ok, map()} | {:error, String.t()}
  def writer_lease_status do
    now = server_unix!()
    {:ok, writer_lease_status_map(load_writer_lease(), now)}
  rescue
    _ -> {:error, "storage_error"}
  catch
    :exit, _reason -> {:error, "storage_error"}
  end

  @doc "Force the current writer grant into a released state after revision-bound approval."
  @spec expire_writer_lease(pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def expire_writer_lease(expected_revision)
      when is_integer(expected_revision) and expected_revision > 0 do
    case Repo.transaction(
           fn -> expire_writer_lease_transaction(expected_revision) end,
           mode: :immediate
         ) do
      {:ok, {:ok, response}} ->
        Events.broadcast_chat_activity()
        {:ok, response}

      {:error, {:intake, reason}} ->
        {:error, reason}

      {:error, _reason} ->
        {:error, "storage_error"}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def expire_writer_lease(_expected_revision), do: {:error, "writer_lease_conflict"}

  @doc "Maximum raw JSON request-body bytes accepted by the chat-activity batch intake."
  def max_batch_bytes, do: @max_batch_bytes

  @doc "Maximum JSON bytes accepted by the chat-activity preflight endpoint."
  def max_preflight_bytes, do: @max_preflight_bytes

  @doc "Maximum JSON bytes accepted by the writer-lease endpoint."
  def max_writer_lease_bytes, do: @max_writer_lease_bytes

  @doc "Closed, versioned per-batch limits advertised to the trusted bridge."
  def intake_limits do
    %{
      "max_batch_bytes" => @max_batch_bytes,
      "max_identities" => @max_identities,
      "max_activity_days" => @max_activity_days,
      "max_daily_count" => @max_daily_count,
      "max_coverage_days" => @max_coverage_days
    }
  end

  defp ingest_transaction(batch, refs, key, writer_fence) do
    instance_id = source_instance(refs.installation, refs.account)
    payload_hash = hmac(key, "payload", canonical_json(batch.canonical))

    case existing_batch(instance_id, refs.batch) do
      %{payload_hash: ^payload_hash} = existing ->
        {:ok, receipt(existing, "duplicate")}

      %{payload_hash: _different} ->
        with {:ok, _writer_epoch} <-
               admitted_writer_epoch(refs.installation, writer_fence, key) do
          Repo.rollback({:intake, "idempotency_conflict"})
        else
          {:error, reason} -> Repo.rollback({:intake, reason})
        end

      nil ->
        usage_before = data_usage(refs.account)

        result =
          with {:ok, writer_epoch} <-
                 admitted_writer_epoch(refs.installation, writer_fence, key),
               :ok <- require_next_sequence(instance_id, batch.sequence),
               {:ok, accepted} <-
                 insert_batch(instance_id, refs.batch, payload_hash, batch, writer_epoch),
               {:ok, identity_ids} <- upsert_identities(refs.account, batch, key),
               :ok <-
                 upsert_activity_days(
                   identity_ids,
                   batch,
                   accepted.batch_row_id,
                   writer_epoch
                 ),
               :ok <- enforce_data_capacity(refs.account, usage_before),
               :ok <- advance_source(instance_id, batch),
               :ok <- prune_ingest_batches(instance_id) do
            {:ok, receipt(accepted, "accepted")}
          end

        case result do
          {:ok, _receipt} = ok -> ok
          {:error, reason} -> Repo.rollback({:intake, reason})
        end
    end
  end

  defp source_instance(installation_hash, account_hash) do
    case Repo.query!(
           """
           INSERT INTO crm_chat_source_instances (source, installation_hash, account_hash)
           VALUES (?, ?, ?)
           ON CONFLICT(source, installation_hash, account_hash) DO NOTHING
           RETURNING id
           """,
           [@source, installation_hash, account_hash]
         ) do
      %{rows: [[id]]} ->
        enforce_source_capacity(account_hash)
        id

      %{rows: []} ->
        %{rows: [[id]]} =
          Repo.query!(
            """
            SELECT id FROM crm_chat_source_instances
            WHERE source = ? AND installation_hash = ? AND account_hash = ?
            """,
            [@source, installation_hash, account_hash]
          )

        id
    end
  end

  defp enforce_source_capacity(account_hash) do
    limits = storage_limits()

    %{rows: [[global_count, account_count]]} =
      Repo.query!(
        """
        SELECT
          (SELECT COUNT(*) FROM crm_chat_source_instances),
          (SELECT COUNT(*) FROM crm_chat_source_instances WHERE account_hash = ?)
        """,
        [account_hash]
      )

    if global_count > limits.source_instances_global or
         account_count > limits.source_instances_per_account do
      Repo.rollback({:intake, "source_capacity"})
    end
  end

  defp existing_batch(instance_id, batch_hash) do
    case Repo.query!(
           """
           SELECT id, receipt_id, sequence, payload_hash, identity_count, activity_day_count,
                  writer_epoch
           FROM crm_chat_ingest_batches
           WHERE source_instance_id = ? AND batch_hash = ?
           """,
           [instance_id, batch_hash]
         ) do
      %{
        rows: [
          [
            batch_row_id,
            receipt_id,
            sequence,
            payload_hash,
            identity_count,
            activity_day_count,
            writer_epoch
          ]
        ]
      } ->
        %{
          batch_row_id: batch_row_id,
          receipt_id: receipt_id,
          sequence: sequence,
          payload_hash: payload_hash,
          identity_count: identity_count,
          activity_day_count: activity_day_count,
          writer_epoch: writer_epoch
        }

      _ ->
        nil
    end
  end

  defp require_next_sequence(instance_id, sequence) do
    %{rows: [[last_sequence]]} =
      Repo.query!("SELECT last_sequence FROM crm_chat_source_instances WHERE id = ?", [
        instance_id
      ])

    expected = last_sequence + 1

    if sequence == expected,
      do: :ok,
      else: {:error, %{"code" => "sequence_conflict", "expected_sequence" => expected}}
  end

  defp expected_sequence(installation_hash, account_hash) do
    case Repo.query(
           """
           SELECT last_sequence FROM crm_chat_source_instances
           WHERE source = ? AND installation_hash = ? AND account_hash = ?
           """,
           [@source, installation_hash, account_hash]
         ) do
      {:ok, %{rows: [[last_sequence]]}} when is_integer(last_sequence) and last_sequence >= 0 ->
        {:ok, last_sequence + 1}

      {:ok, %{rows: []}} ->
        {:ok, 1}

      _ ->
        {:error, "storage_error"}
    end
  end

  defp upsert_identities(account_hash, batch, key) do
    identity_ids =
      Enum.reduce(batch.identities, %{}, fn identity, acc ->
        peer_hash = peer_hash(key, account_hash, identity.network, identity.peer_id)
        lane = {identity.network, identity.peer_id}

        if tombstoned?(account_hash, identity.network, peer_hash) do
          Map.put(acc, lane, :suppressed)
        else
          identity_id =
            case Map.fetch(batch.seen_ranges, lane) do
              {:ok, seen} ->
                upsert_active_identity(account_hash, peer_hash, identity, seen)

              :error ->
                existing_identity(account_hash, identity.network, peer_hash)
            end

          Map.put(acc, lane, identity_id)
        end
      end)

    {:ok, identity_ids}
  end

  defp upsert_active_identity(account_hash, peer_hash, identity, seen) do
    Repo.query!(
      """
      INSERT INTO crm_external_identities (
        account_hash, network, peer_hash, status,
        observed_display_name, phone_e164, email, username,
        first_seen_at, last_seen_at
      ) VALUES (?, ?, ?, 'candidate', ?, ?, ?, ?, ?, ?)
      ON CONFLICT(account_hash, network, peer_hash) DO UPDATE SET
        observed_display_name = CASE
          WHEN crm_external_identities.status = 'ignored' THEN NULL
          ELSE COALESCE(excluded.observed_display_name, crm_external_identities.observed_display_name)
        END,
        phone_e164 = CASE
          WHEN crm_external_identities.status = 'ignored' THEN NULL
          ELSE COALESCE(excluded.phone_e164, crm_external_identities.phone_e164)
        END,
        email = CASE
          WHEN crm_external_identities.status = 'ignored' THEN NULL
          ELSE COALESCE(excluded.email, crm_external_identities.email)
        END,
        username = CASE
          WHEN crm_external_identities.status = 'ignored' THEN NULL
          ELSE COALESCE(excluded.username, crm_external_identities.username)
        END,
        first_seen_at = MIN(crm_external_identities.first_seen_at, excluded.first_seen_at),
        last_seen_at = MAX(crm_external_identities.last_seen_at, excluded.last_seen_at),
        revision = crm_external_identities.revision + 1,
        updated_at = datetime('now')
      """,
      [
        account_hash,
        identity.network,
        peer_hash,
        identity.display_name,
        identity.phone_e164,
        identity.email,
        identity.username,
        seen.first,
        seen.last
      ]
    )

    existing_identity(account_hash, identity.network, peer_hash)
  end

  defp existing_identity(account_hash, network, peer_hash) do
    case Repo.query!(
           """
           SELECT id, status FROM crm_external_identities
           WHERE account_hash = ? AND network = ? AND peer_hash = ?
           """,
           [account_hash, network, peer_hash]
         ) do
      %{rows: [[id, status]]} -> if(status == "ignored", do: :suppressed, else: id)
      _ -> :suppressed
    end
  end

  defp tombstoned?(account_hash, network, peer_hash) do
    case Repo.query!(
           """
           SELECT 1 FROM crm_external_identity_tombstones
           WHERE account_hash = ? AND network = ? AND peer_hash = ?
           LIMIT 1
           """,
           [account_hash, network, peer_hash]
         ) do
      %{rows: [[1]]} -> true
      _ -> false
    end
  end

  defp upsert_activity_days(identity_ids, batch, accepted_order, writer_epoch) do
    Enum.each(batch.activity_days, fn day ->
      case Map.fetch!(identity_ids, {day.network, day.peer_id}) do
        :suppressed ->
          :ok

        identity_id ->
          Repo.query!(
            """
            INSERT INTO crm_chat_activity_days (
              identity_id, local_date, bucket_timezone, first_at_utc, last_at_utc,
              inbound_count, outbound_count, deleted, accepted_order, writer_epoch
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(identity_id, local_date) DO UPDATE SET
              bucket_timezone = excluded.bucket_timezone,
              first_at_utc = excluded.first_at_utc,
              last_at_utc = excluded.last_at_utc,
              inbound_count = excluded.inbound_count,
              outbound_count = excluded.outbound_count,
              deleted = excluded.deleted,
              accepted_order = excluded.accepted_order,
              writer_epoch = excluded.writer_epoch,
              updated_at = datetime('now')
            WHERE excluded.writer_epoch > crm_chat_activity_days.writer_epoch
               OR (
                 excluded.writer_epoch = crm_chat_activity_days.writer_epoch AND
                 excluded.accepted_order > crm_chat_activity_days.accepted_order
               )
            """,
            [
              identity_id,
              day.local_date,
              batch.timezone,
              day.first_at_utc,
              day.last_at_utc,
              day.inbound_count,
              day.outbound_count,
              bool_to_int(day.deleted),
              accepted_order,
              writer_epoch
            ]
          )
      end
    end)

    :ok
  end

  defp data_usage(account_hash) do
    %{rows: [[identities_global, identities_account, days_global, days_account]]} =
      Repo.query!(
        """
        SELECT
          (SELECT COUNT(*) FROM crm_external_identities),
          (SELECT COUNT(*) FROM crm_external_identities WHERE account_hash = ?),
          (SELECT COUNT(*) FROM crm_chat_activity_days),
          (SELECT COUNT(*)
             FROM crm_chat_activity_days AS a
             JOIN crm_external_identities AS e ON e.id = a.identity_id
            WHERE e.account_hash = ?)
        """,
        [account_hash, account_hash]
      )

    %{
      identities_global: identities_global,
      identities_account: identities_account,
      activity_days_global: days_global,
      activity_days_account: days_account
    }
  end

  defp enforce_data_capacity(account_hash, usage_before) do
    limits = storage_limits()
    usage_after = data_usage(account_hash)

    cond do
      grew_past_limit?(
        usage_before.identities_global,
        usage_after.identities_global,
        limits.identities_global
      ) or
          grew_past_limit?(
            usage_before.identities_account,
            usage_after.identities_account,
            limits.identities_per_account
          ) ->
        Repo.rollback({:intake, "identity_capacity"})

      grew_past_limit?(
        usage_before.activity_days_global,
        usage_after.activity_days_global,
        limits.activity_days_global
      ) or
          grew_past_limit?(
            usage_before.activity_days_account,
            usage_after.activity_days_account,
            limits.activity_days_per_account
          ) ->
        Repo.rollback({:intake, "activity_capacity"})

      true ->
        :ok
    end
  end

  defp grew_past_limit?(before_count, after_count, limit),
    do: after_count > before_count and after_count > limit

  defp insert_batch(instance_id, batch_hash, payload_hash, batch, writer_epoch) do
    receipt_id = Ecto.UUID.generate()

    case Repo.query!(
           """
           INSERT INTO crm_chat_ingest_batches (
             receipt_id, source_instance_id, batch_hash, sequence, payload_hash,
             schema_version,
             timezone, coverage_from_utc, coverage_to_utc, coverage_complete,
             identity_count, activity_day_count, writer_epoch
           ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
           RETURNING id, receipt_id, sequence, identity_count, activity_day_count, writer_epoch
           """,
           [
             receipt_id,
             instance_id,
             batch_hash,
             batch.sequence,
             payload_hash,
             @schema_version,
             batch.timezone,
             batch.coverage.from_utc,
             batch.coverage.to_utc,
             bool_to_int(batch.coverage.complete),
             length(batch.identities),
             length(batch.activity_days),
             writer_epoch
           ]
         ) do
      %{
        rows: [
          [batch_row_id, id, sequence, identity_count, activity_day_count, accepted_writer_epoch]
        ]
      } ->
        {:ok,
         %{
           batch_row_id: batch_row_id,
           receipt_id: id,
           sequence: sequence,
           identity_count: identity_count,
           activity_day_count: activity_day_count,
           writer_epoch: accepted_writer_epoch
         }}
    end
  end

  defp advance_source(instance_id, batch) do
    Repo.query!(
      """
      UPDATE crm_chat_source_instances SET
        last_sequence = ?,
        coverage_from_utc = ?,
        coverage_to_utc = ?,
        coverage_complete = ?,
        last_success_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
        updated_at = datetime('now')
      WHERE id = ?
      """,
      [
        batch.sequence,
        batch.coverage.from_utc,
        batch.coverage.to_utc,
        bool_to_int(batch.coverage.complete),
        instance_id
      ]
    )

    :ok
  end

  defp prune_ingest_batches(instance_id) do
    keep = storage_limits().ingest_batches_per_source

    Repo.query!(
      """
      DELETE FROM crm_chat_ingest_batches
      WHERE source_instance_id = ?
        AND id NOT IN (
          SELECT id FROM crm_chat_ingest_batches
          WHERE source_instance_id = ?
          ORDER BY id DESC
          LIMIT ?
        )
      """,
      [instance_id, instance_id, keep]
    )

    :ok
  end

  defp receipt(row, operation) do
    %{
      "accepted" => true,
      "receipt_id" => row.receipt_id,
      "operation" => operation,
      "sequence" => row.sequence,
      "identity_count" => row.identity_count,
      "activity_day_count" => row.activity_day_count
    }
  end

  # ── owner review ────────────────────────────────────────────────────────────

  @doc "Number of external identities still awaiting owner review, or a storage error."
  def candidate_count do
    candidate_count_result()
  end

  @doc false
  def candidate_count_result do
    %{rows: [[count]]} =
      Repo.query!("SELECT COUNT(*) FROM crm_external_identities WHERE status = 'candidate'")

    {:ok, count}
  rescue
    _ -> {:error, "storage_error"}
  end

  @doc "Bounded identity rows with a privacy-safe stable account lane, never raw identifiers or hashes."
  def list_identities(opts \\ %{}) do
    status = normalized_status(opts[:status] || opts["status"] || "candidate")
    limit = clamp(opts[:limit] || opts["limit"], @max_review_rows)

    with {:ok, status} <- status do
      %{rows: [[total]]} =
        Repo.query!("SELECT COUNT(*) FROM crm_external_identities WHERE status = ?", [status])

      %{rows: rows} =
        Repo.query!(
          """
          SELECT e.id, e.revision, e.status, e.network, e.account_hash,
                 e.observed_display_name, e.phone_e164, e.email, e.username,
                 e.contact_uid, c.display_name,
                 MIN(a.local_date), MAX(a.local_date), COUNT(a.id),
                 COALESCE(SUM(a.inbound_count), 0), COALESCE(SUM(a.outbound_count), 0)
          FROM crm_external_identities e
          LEFT JOIN crm_contacts c ON c.uid = e.contact_uid
          LEFT JOIN crm_chat_activity_days a ON a.identity_id = e.id AND a.deleted = 0
          WHERE e.status = ?
          GROUP BY e.id
          ORDER BY e.last_seen_at DESC, e.id DESC
          LIMIT ?
          """,
          [status, limit]
        )

      identities = Enum.map(rows, &identity_row/1)
      {:ok, %{identities: identities, total: total, truncated: total > length(identities)}}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  @doc "Load review rows and conservative exact-match suggestions from a complete strict snapshot."
  def load_review(status \\ "candidate", limit \\ @max_review_rows, opts \\ [])

  def load_review(status, limit, opts) when is_list(opts) do
    with {:ok, result} <- list_identities(%{status: status, limit: limit}),
         {:ok, contacts, false} <- identity_contacts(opts) do
      index = IdentityMatcher.index(contacts)

      {rows, incomplete_suggestion_count} =
        Enum.map_reduce(result.identities, 0, fn identity, incomplete_count ->
          case IdentityMatcher.suggest_indexed(identity, index) do
            {:unique, contact, basis} ->
              {identity
               |> Map.put("suggested_contact", review_contact(contact))
               |> Map.put("match_basis", basis)
               |> Map.put("match_state", "unique"), incomplete_count}

            :ambiguous ->
              {Map.put(identity, "match_state", "ambiguous"), incomplete_count}

            :incomplete ->
              {Map.put(identity, "match_state", "incomplete"), incomplete_count + 1}

            :none ->
              {Map.put(identity, "match_state", "none"), incomplete_count}
          end
        end)

      {:ok,
       result
       |> Map.put(:identities, rows)
       |> Map.put(:incomplete_suggestion_count, incomplete_suggestion_count)}
    else
      {:ok, _contacts, true} -> {:error, "contact_directory_bounded"}
      {:error, _reason} = error -> error
    end
  end

  @doc "Search the shared strict CardDAV snapshot for owner-selected link targets."
  def search_contacts(query) when is_binary(query) do
    if not String.valid?(query) do
      {:error, "search query is required"}
    else
      query = String.trim(query)

      if query == "" do
        {:error, "search query is required"}
      else
        with {:ok, contacts, source_truncated?} <- identity_contacts() do
          q = String.downcase(query)

          results =
            contacts
            |> Enum.filter(&reviewable_contact?/1)
            |> Enum.filter(&contact_matches?(&1, q))
            |> Enum.take(20)
            |> Enum.map(&review_contact/1)

          {:ok,
           %{
             contacts: results,
             source_truncated?: source_truncated?,
             contact_points_incomplete?: Enum.any?(contacts, &contact_evidence_incomplete?/1)
           }}
        end
      end
    end
  end

  def search_contacts(_query), do: {:error, "search query is required"}

  defp admitted_writer_epoch(installation_hash, writer_fence, key) do
    case load_writer_lease() do
      nil ->
        legacy_writer_epoch(writer_fence)

      lease ->
        with {:ok, fence} <- normalize_writer_fence(writer_fence),
             true <- secure_equal?(lease.owner_installation_hash, installation_hash),
             true <- lease.writer_epoch == fence.epoch,
             true <- secure_equal?(lease.grant_hash, hmac(key, "writer-grant", fence.grant_id)),
             true <- is_nil(lease.released_at),
             true <- lease.lease_expires_at > server_unix!() do
          {:ok, lease.writer_epoch}
        else
          {:error, _reason} = error -> error
          false -> {:error, "writer_superseded"}
        end
    end
  end

  defp legacy_writer_epoch(nil), do: {:ok, 0}

  defp legacy_writer_epoch(writer_fence) do
    case normalize_writer_fence(writer_fence) do
      {:ok, _fence} -> {:error, "writer_superseded"}
      {:error, _reason} -> {:error, "invalid_writer_fence"}
    end
  end

  defp writer_lease_transaction(installation_hash, grant_hash, %{operation: "acquire"}) do
    now = server_unix!()

    case load_writer_lease() do
      nil ->
        lease = insert_writer_lease(installation_hash, grant_hash, now)
        {:ok, writer_lease_response(lease, "active", now)}

      lease ->
        acquire_writer_lease(lease, installation_hash, grant_hash, now)
    end
  end

  defp writer_lease_transaction(installation_hash, grant_hash, %{
         operation: "renew",
         epoch: epoch
       }) do
    now = server_unix!()

    case load_writer_lease() do
      lease when is_map(lease) ->
        if writer_grant_matches?(lease, installation_hash, epoch, grant_hash) and
             is_nil(lease.released_at) do
          renewed = renew_writer_lease(lease, now)
          {:ok, writer_lease_response(renewed, "active", now)}
        else
          Repo.rollback({:intake, "writer_superseded"})
        end

      nil ->
        Repo.rollback({:intake, "writer_superseded"})
    end
  end

  defp writer_lease_transaction(installation_hash, grant_hash, %{
         operation: "release",
         epoch: epoch
       }) do
    now = server_unix!()

    case load_writer_lease() do
      lease when is_map(lease) ->
        if writer_grant_matches?(lease, installation_hash, epoch, grant_hash) do
          released = release_writer_lease(lease, now)
          {:ok, writer_lease_response(released, "released", now)}
        else
          Repo.rollback({:intake, "writer_superseded"})
        end

      nil ->
        Repo.rollback({:intake, "writer_superseded"})
    end
  end

  defp acquire_writer_lease(lease, installation_hash, grant_hash, now) do
    same_owner? = secure_equal?(lease.owner_installation_hash, installation_hash)
    same_grant? = secure_equal?(lease.grant_hash, grant_hash)
    available? = not is_nil(lease.released_at) or lease.lease_expires_at <= now

    cond do
      same_owner? and same_grant? and is_nil(lease.released_at) ->
        renewed = renew_writer_lease(lease, now)
        {:ok, writer_lease_response(renewed, "active", now)}

      available? ->
        acquired = transition_writer_lease(lease, installation_hash, grant_hash, now)
        {:ok, writer_lease_response(acquired, "active", now)}

      true ->
        {:ok, writer_lease_response(lease, "standby", now)}
    end
  end

  defp insert_writer_lease(installation_hash, grant_hash, now) do
    lease_expires_at = now + @writer_lease_seconds

    %{rows: [row]} =
      Repo.query!(
        """
        INSERT INTO crm_chat_writer_lease (
          singleton, owner_installation_hash, writer_epoch, grant_hash,
          lease_expires_at, released_at, revision, acquired_at, renewed_at
        ) VALUES (1, ?, 1, ?, ?, NULL, 1, ?, ?)
        RETURNING owner_installation_hash, writer_epoch, grant_hash,
                  lease_expires_at, released_at, revision, acquired_at, renewed_at
        """,
        [installation_hash, grant_hash, lease_expires_at, now, now]
      )

    writer_lease_row(row)
  end

  defp renew_writer_lease(_lease, now) do
    lease_expires_at = now + @writer_lease_seconds

    %{rows: [row]} =
      Repo.query!(
        """
        UPDATE crm_chat_writer_lease SET
          lease_expires_at = ?,
          renewed_at = ?,
          updated_at = datetime('now')
        WHERE singleton = 1
        RETURNING owner_installation_hash, writer_epoch, grant_hash,
                  lease_expires_at, released_at, revision, acquired_at, renewed_at
        """,
        [lease_expires_at, now]
      )

    writer_lease_row(row)
  end

  defp transition_writer_lease(lease, installation_hash, grant_hash, now) do
    lease_expires_at = now + @writer_lease_seconds

    %{rows: [row]} =
      Repo.query!(
        """
        UPDATE crm_chat_writer_lease SET
          owner_installation_hash = ?,
          writer_epoch = ?,
          grant_hash = ?,
          lease_expires_at = ?,
          released_at = NULL,
          revision = ?,
          acquired_at = ?,
          renewed_at = ?,
          updated_at = datetime('now')
        WHERE singleton = 1
        RETURNING owner_installation_hash, writer_epoch, grant_hash,
                  lease_expires_at, released_at, revision, acquired_at, renewed_at
        """,
        [
          installation_hash,
          lease.writer_epoch + 1,
          grant_hash,
          lease_expires_at,
          lease.revision + 1,
          now,
          now
        ]
      )

    writer_lease_row(row)
  end

  defp release_writer_lease(%{released_at: released_at} = lease, _now)
       when is_integer(released_at),
       do: lease

  defp release_writer_lease(lease, now) do
    %{rows: [row]} =
      Repo.query!(
        """
        UPDATE crm_chat_writer_lease SET
          lease_expires_at = ?,
          released_at = ?,
          revision = ?,
          updated_at = datetime('now')
        WHERE singleton = 1
        RETURNING owner_installation_hash, writer_epoch, grant_hash,
                  lease_expires_at, released_at, revision, acquired_at, renewed_at
        """,
        [now, now, lease.revision + 1]
      )

    writer_lease_row(row)
  end

  defp expire_writer_lease_transaction(expected_revision) do
    now = server_unix!()

    case load_writer_lease() do
      nil ->
        Repo.rollback({:intake, "writer_lease_not_configured"})

      %{
        revision: ^expected_revision,
        released_at: nil,
        lease_expires_at: lease_expires_at
      } = lease
      when lease_expires_at > now ->
        released = release_writer_lease(lease, now)
        {:ok, writer_lease_status_map(released, now)}

      _lease ->
        Repo.rollback({:intake, "writer_lease_conflict"})
    end
  end

  defp load_writer_lease do
    case Repo.query!("""
         SELECT owner_installation_hash, writer_epoch, grant_hash,
                lease_expires_at, released_at, revision, acquired_at, renewed_at
         FROM crm_chat_writer_lease
         WHERE singleton = 1
         """) do
      %{rows: [row]} -> writer_lease_row(row)
      %{rows: []} -> nil
    end
  end

  defp writer_lease_row([
         owner_installation_hash,
         writer_epoch,
         grant_hash,
         lease_expires_at,
         released_at,
         revision,
         acquired_at,
         renewed_at
       ]) do
    %{
      owner_installation_hash: owner_installation_hash,
      writer_epoch: writer_epoch,
      grant_hash: grant_hash,
      lease_expires_at: lease_expires_at,
      released_at: released_at,
      revision: revision,
      acquired_at: acquired_at,
      renewed_at: renewed_at
    }
  end

  defp writer_grant_matches?(lease, installation_hash, epoch, grant_hash) do
    secure_equal?(lease.owner_installation_hash, installation_hash) and
      lease.writer_epoch == epoch and
      secure_equal?(lease.grant_hash, grant_hash)
  end

  defp writer_lease_response(lease, status, now) do
    renew_after =
      case status do
        "active" -> @writer_renew_after_seconds
        "standby" -> max(lease.lease_expires_at - now, 1)
        "released" -> 0
      end

    %{
      "schema_version" => @schema_version,
      "source" => @source,
      "status" => status,
      "epoch" => lease.writer_epoch,
      "lease_expires_at" => unix_iso8601(lease.lease_expires_at),
      "server_time" => unix_iso8601(now),
      "renew_after_seconds" => renew_after
    }
  end

  defp writer_lease_status_map(nil, _now) do
    %{
      "protocol_mode" => "legacy",
      "fencing_active" => false,
      "status" => "inactive",
      "epoch" => nil,
      "revision" => nil,
      "lease_expires_at" => nil,
      "acquired_at" => nil,
      "renewed_at" => nil
    }
  end

  defp writer_lease_status_map(lease, now) do
    status =
      cond do
        not is_nil(lease.released_at) -> "released"
        lease.lease_expires_at <= now -> "expired"
        true -> "held"
      end

    %{
      "protocol_mode" => "fenced",
      "fencing_active" => true,
      "status" => status,
      "epoch" => lease.writer_epoch,
      "revision" => lease.revision,
      "lease_expires_at" => unix_iso8601(lease.lease_expires_at),
      "acquired_at" => unix_iso8601(lease.acquired_at),
      "renewed_at" => unix_iso8601(lease.renewed_at)
    }
  end

  defp server_unix! do
    %{rows: [[now]]} =
      Repo.query!("SELECT CAST(strftime('%s', 'now') AS INTEGER)")

    now
  end

  defp unix_iso8601(unix), do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp secure_equal?(left, right)
       when is_binary(left) and is_binary(right) and byte_size(left) == byte_size(right),
       do: Plug.Crypto.secure_compare(left, right)

  defp secure_equal?(_left, _right), do: false

  @doc "Confirm one candidate against a UID in the shared strict CardDAV snapshot."
  def confirm_identity(id, revision, contact_uid)
      when is_integer(id) and is_integer(revision) and is_binary(contact_uid) do
    with {:ok, contacts, source_truncated?} <- identity_contacts(),
         {:ok, contact} <- find_identity_contact(contacts, contact_uid, source_truncated?),
         true <- reviewable_contact?(contact),
         name <- review_contact_name(contact) do
      confirmation_nonce = new_confirmation_nonce()

      result =
        Repo.transaction(
          fn ->
            Repo.query!(
              """
              INSERT INTO crm_contacts (uid, display_name) VALUES (?, ?)
              ON CONFLICT(uid) DO UPDATE SET
                display_name = excluded.display_name,
                updated_at = datetime('now')
              WHERE crm_contacts.display_name <> excluded.display_name
              """,
              [contact_uid, name]
            )

            case Repo.query!(
                   """
                   UPDATE crm_external_identities SET
                     status = 'confirmed', contact_uid = ?, confirmed_at = datetime('now'),
                     confirmation_nonce = ?,
                     revision = revision + 1, updated_at = datetime('now')
                   WHERE id = ? AND revision = ? AND status = 'candidate'
                   RETURNING id, revision
                   """,
                   [contact_uid, confirmation_nonce, id, revision]
                 ) do
              %{rows: [[^id, new_revision]]} ->
                {:ok,
                 %{
                   "id" => id,
                   "revision" => new_revision,
                   "status" => "confirmed",
                   "contact_uid" => contact_uid,
                   "contact" => name
                 }}

              _ ->
                Repo.rollback("review_conflict")
            end
          end,
          mode: :immediate
        )

      unwrap_transaction(result)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "contact_not_found"}
    end
  end

  def confirm_identity(_id, _revision, _contact_uid), do: {:error, "invalid_review"}

  @doc """
  Confirm a bounded set of candidate identities against their current unique
  exact CardDAV suggestions.

  The caller supplies only local identity ids and revisions. One complete
  strict directory snapshot and one exact-evidence index resolve every target;
  display names never participate. Every candidate revision and every
  suggestion is validated before one immediate transaction changes anything.
  """
  @spec confirm_suggested_identities([{pos_integer(), pos_integer()}]) ::
          {:ok, map()} | {:error, String.t()}
  def confirm_suggested_identities(selections) when is_list(selections) do
    with {:ok, selections} <- normalize_bulk_selections(selections),
         {:ok, identities} <- selected_candidate_identities(selections),
         {:ok, contacts, false} <- identity_contacts(),
         {:ok, confirmations} <- exact_confirmations(identities, contacts) do
      result =
        Repo.transaction(
          fn -> confirm_suggested_transaction(selections, confirmations) end,
          mode: :immediate
        )

      unwrap_transaction(result)
    else
      {:ok, _contacts, true} -> {:error, "contact_directory_bounded"}
      {:error, _reason} = error -> error
      _ -> {:error, "invalid_review"}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def confirm_suggested_identities(_selections), do: {:error, "invalid_review"}

  @doc "Ignore a candidate and purge its observed labels and stored activity."
  def ignore_identity(id, revision) when is_integer(id) and is_integer(revision) do
    result =
      Repo.transaction(
        fn ->
          case Repo.query!(
                 """
                 UPDATE crm_external_identities SET
                   status = 'ignored', contact_uid = NULL, confirmed_at = NULL,
                   confirmation_nonce = NULL,
                   observed_display_name = NULL, phone_e164 = NULL, email = NULL, username = NULL,
                   revision = revision + 1, updated_at = datetime('now')
                 WHERE id = ? AND revision = ? AND status = 'candidate'
                 RETURNING id, revision
                 """,
                 [id, revision]
               ) do
            %{rows: [[^id, new_revision]]} ->
              Repo.query!("DELETE FROM crm_chat_activity_days WHERE identity_id = ?", [id])
              {:ok, %{"id" => id, "revision" => new_revision, "status" => "ignored"}}

            _ ->
              {:error, "review_conflict"}
          end
        end,
        mode: :immediate
      )

    unwrap_transaction(result)
  end

  def ignore_identity(_id, _revision), do: {:error, "invalid_review"}

  @doc """
  Ignore a bounded set of current candidates in one all-or-nothing transaction.

  All ids and revisions are checked before any row is cleared. As with the
  single-row operation, activity and observed matching hints are purged and the
  ignored row continues to suppress later bridge replay.
  """
  @spec ignore_identities([{pos_integer(), pos_integer()}]) ::
          {:ok, map()} | {:error, String.t()}
  def ignore_identities(selections) when is_list(selections) do
    with {:ok, selections} <- normalize_bulk_selections(selections) do
      result =
        Repo.transaction(
          fn -> ignore_identities_transaction(selections) end,
          mode: :immediate
        )

      unwrap_transaction(result)
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def ignore_identities(_selections), do: {:error, "invalid_review"}

  @doc "Return a confirmed or ignored identity to the candidate queue."
  def reconsider_identity(id, revision) when is_integer(id) and is_integer(revision) do
    case Repo.query!(
           """
           UPDATE crm_external_identities SET
             status = 'candidate', contact_uid = NULL, confirmed_at = NULL,
             confirmation_nonce = NULL,
             revision = revision + 1, updated_at = datetime('now')
           WHERE id = ? AND revision = ? AND status IN ('confirmed', 'ignored')
           RETURNING id, revision
           """,
           [id, revision]
         ) do
      %{rows: [[^id, new_revision]]} ->
        {:ok, %{"id" => id, "revision" => new_revision, "status" => "candidate"}}

      _ ->
        {:error, "review_conflict"}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  def reconsider_identity(_id, _revision), do: {:error, "invalid_review"}

  defp new_confirmation_nonce do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.encode16(case: :lower)
  end

  # ── bounded CRM reads and lifecycle integration ────────────────────────────

  @doc "List only owner-confirmed daily chat aggregates."
  def list_activity(opts \\ %{}) do
    with {:ok, page} <- list_activity_page(opts), do: {:ok, page.activity}
  end

  @doc "List a bounded page of confirmed daily chat aggregates with explicit truncation."
  def list_activity_page(opts \\ %{}) do
    with {:ok, from} <- optional_date(opts[:from]),
         {:ok, to} <- optional_date(opts[:to]),
         {:ok, network} <- optional_network(opts[:network]) do
      filters =
        [
          optional_filter(opts[:contact_uid], "e.contact_uid = ?"),
          from && {"a.local_date >= ?", from},
          to && {"a.local_date <= ?", to},
          network && {"e.network = ?", network}
        ]
        |> Enum.reject(&is_nil/1)

      where =
        case filters do
          [] -> ""
          rows -> " AND " <> Enum.map_join(rows, " AND ", &elem(&1, 0))
        end

      limit = clamp(opts[:limit], @max_activity_rows)
      args = Enum.map(filters, &elem(&1, 1)) ++ [limit + 1]

      %{rows: rows} =
        Repo.query!(
          """
          SELECT e.contact_uid, c.display_name, e.network, e.account_hash,
                 a.local_date, a.bucket_timezone,
                 a.first_at_utc, a.last_at_utc, a.inbound_count, a.outbound_count
          FROM crm_chat_activity_days a
          JOIN crm_external_identities e ON e.id = a.identity_id AND e.status = 'confirmed'
          JOIN crm_contacts c ON c.uid = e.contact_uid
          WHERE a.deleted = 0#{where}
          ORDER BY a.local_date DESC, a.last_at_utc DESC, a.id DESC
          LIMIT ?
          """,
          args
        )

      activity =
        rows
        |> Enum.take(limit)
        |> Enum.map(fn [
                         uid,
                         name,
                         net,
                         account_hash,
                         date,
                         timezone,
                         first,
                         last,
                         inbound,
                         outbound
                       ] ->
          %{
            "contact_uid" => uid,
            "contact" => name,
            "network" => net,
            "account_ref" => account_ref(account_hash),
            "local_date" => date,
            "timezone" => timezone,
            "first_at_utc" => first,
            "last_at_utc" => last,
            "inbound_count" => inbound,
            "outbound_count" => outbound
          }
        end)

      {:ok, %{activity: activity, truncated: length(rows) > limit}}
    end
  rescue
    _ -> {:error, "storage_error"}
  end

  @doc "Latest confirmed day with outbound direct-chat activity for a contact."
  def last_outbound_on(contact_uid) when is_binary(contact_uid) do
    case Repo.query!(
           """
           SELECT MAX(a.local_date)
           FROM crm_chat_activity_days a
           JOIN crm_external_identities e ON e.id = a.identity_id
           WHERE e.status = 'confirmed' AND e.contact_uid = ?
             AND a.deleted = 0 AND a.outbound_count > 0
           """,
           [contact_uid]
         ) do
      %{rows: [[date]]} -> date
      _ -> nil
    end
  end

  def last_outbound_on(_contact_uid), do: nil

  @doc false
  def relink_contact(old_uid, new_uid) do
    %{num_rows: count} =
      Repo.query!(
        """
        UPDATE crm_external_identities SET
          contact_uid = ?, revision = revision + 1, updated_at = datetime('now')
        WHERE status = 'confirmed' AND contact_uid = ?
        """,
        [new_uid, old_uid]
      )

    count
  end

  @doc false
  def forget_contact(contact_uid) do
    %{rows: identities} =
      Repo.query!(
        """
        SELECT id, account_hash, network, peer_hash
        FROM crm_external_identities
        WHERE status = 'confirmed' AND contact_uid = ?
        """,
        [contact_uid]
      )

    Enum.each(identities, fn [id, account_hash, network, peer_hash] ->
      Repo.query!(
        """
        INSERT OR IGNORE INTO crm_external_identity_tombstones
          (account_hash, network, peer_hash, reason)
        VALUES (?, ?, ?, 'contact_forgotten')
        """,
        [account_hash, network, peer_hash]
      )

      Repo.query!("DELETE FROM crm_chat_activity_days WHERE identity_id = ?", [id])
      Repo.query!("DELETE FROM crm_external_identities WHERE id = ?", [id])
    end)

    length(identities)
  end

  @doc "Privacy-safe operational state for the Data Sources adapter."
  def source_status do
    %{rows: [[instances]]} = Repo.query!("SELECT COUNT(*) FROM crm_chat_source_instances")

    {last_success, coverage_from, coverage_to, complete} = latest_source_coverage()

    %{
      available: true,
      instances: instances,
      last_success_at: last_success,
      coverage_from_utc: coverage_from,
      coverage_to_utc: coverage_to,
      coverage_complete: instances > 0 and complete == 1
    }
  rescue
    _ -> unavailable_source_status()
  end

  # ── closed-schema normalization ────────────────────────────────────────────

  defp normalize_writer_lease(params) do
    with :ok <-
           exact_keys(params, @writer_lease_epoch_keys, @writer_lease_base_keys),
         true <- params["schema_version"] == @schema_version || {:error, "unsupported_schema"},
         true <- params["source"] == @source || {:error, "invalid_source"},
         true <-
           params["operation"] in @writer_lease_operations ||
             {:error, "invalid_writer_lease"},
         :ok <- writer_lease_operation_keys(params),
         {:ok, grant_id} <- writer_grant_id(params["grant_id"]),
         {:ok, epoch} <- writer_lease_epoch(params["operation"], params["epoch"]) do
      {:ok, %{operation: params["operation"], grant_id: grant_id, epoch: epoch}}
    else
      {:error, _reason} = error -> error
    end
  end

  defp writer_lease_operation_keys(%{"operation" => "acquire"} = params),
    do: exact_keys(params, @writer_lease_base_keys, @writer_lease_base_keys)

  defp writer_lease_operation_keys(params),
    do: exact_keys(params, @writer_lease_epoch_keys, @writer_lease_epoch_keys)

  defp writer_lease_epoch("acquire", nil), do: {:ok, nil}

  defp writer_lease_epoch(operation, epoch) when operation in ~w(renew release) do
    if is_integer(epoch) and epoch > 0,
      do: {:ok, epoch},
      else: {:error, "invalid_writer_lease"}
  end

  defp writer_lease_epoch(_operation, _epoch), do: {:error, "invalid_writer_lease"}

  defp writer_grant_id(value) when is_binary(value) and byte_size(value) in 32..128//1 do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value),
      do: {:ok, value},
      else: {:error, "invalid_writer_lease"}
  end

  defp writer_grant_id(_value), do: {:error, "invalid_writer_lease"}

  defp normalize_writer_fence(nil), do: {:error, "writer_fence_required"}
  defp normalize_writer_fence(:invalid), do: {:error, "invalid_writer_fence"}

  defp normalize_writer_fence(%{epoch: epoch, grant_id: grant_id}) do
    with {:ok, epoch} <- header_epoch(epoch),
         {:ok, grant_id} <- writer_grant_id(grant_id) do
      {:ok, %{epoch: epoch, grant_id: grant_id}}
    else
      _ -> {:error, "invalid_writer_fence"}
    end
  end

  defp normalize_writer_fence(_writer_fence), do: {:error, "invalid_writer_fence"}

  defp header_epoch(value) when is_binary(value) do
    case Integer.parse(value) do
      {epoch, ""} when epoch > 0 -> {:ok, epoch}
      _ -> {:error, "invalid_writer_fence"}
    end
  end

  defp header_epoch(value) when is_integer(value) and value > 0, do: {:ok, value}
  defp header_epoch(_value), do: {:error, "invalid_writer_fence"}

  defp normalize_preflight(params) do
    with :ok <- exact_keys(params, @preflight_keys, @preflight_keys),
         true <- params["schema_version"] == @schema_version || {:error, "unsupported_schema"},
         true <- params["source"] == @source || {:error, "invalid_source"},
         {:ok, account_id} <- opaque_id(params["account_id"], "account_id", 256) do
      {:ok, account_id}
    else
      {:error, _} = error -> error
    end
  end

  defp normalize_batch(params) do
    with :ok <- exact_keys(params, @top_keys, @top_keys),
         true <- params["schema_version"] == @schema_version || {:error, "unsupported_schema"},
         true <- params["source"] == @source || {:error, "invalid_source"},
         {:ok, account_id} <- opaque_id(params["account_id"], "account_id", 256),
         {:ok, batch_id} <- opaque_id(params["batch_id"], "batch_id", 128),
         {:ok, sequence} <- positive_integer(params["sequence"], "sequence"),
         {:ok, timezone} <- configured_timezone(params["timezone"]),
         {:ok, coverage} <- normalize_coverage(params["coverage"]),
         {:ok, identities} <- normalize_identities(params["identities"]),
         {:ok, activity_days} <-
           normalize_activity_days(params["activity_days"], timezone, coverage),
         :ok <- same_identity_lanes(identities, activity_days) do
      seen_ranges = seen_ranges(activity_days)

      canonical = %{
        "schema_version" => @schema_version,
        "source" => @source,
        "account_id" => account_id,
        "batch_id" => batch_id,
        "sequence" => sequence,
        "timezone" => timezone,
        "coverage" => coverage.canonical,
        "identities" => Enum.map(identities, & &1.canonical),
        "activity_days" => Enum.map(activity_days, & &1.canonical)
      }

      {:ok,
       %{
         account_id: account_id,
         batch_id: batch_id,
         sequence: sequence,
         timezone: timezone,
         coverage: coverage,
         identities: identities,
         activity_days: activity_days,
         seen_ranges: seen_ranges,
         canonical: canonical
       }}
    else
      {:error, _} = error -> error
    end
  end

  defp normalize_coverage(value) when is_map(value) do
    with :ok <- exact_keys(value, @coverage_keys, @coverage_keys),
         {:ok, from_dt, from_utc} <- utc_datetime(value["from_utc"], "coverage.from_utc"),
         {:ok, to_dt, to_utc} <- utc_datetime(value["to_utc"], "coverage.to_utc"),
         true <- DateTime.compare(from_dt, to_dt) != :gt || {:error, "invalid_coverage"},
         true <- reasonable_coverage?(from_dt, to_dt) || {:error, "invalid_coverage"},
         true <- is_boolean(value["complete"]) || {:error, "invalid_coverage"} do
      {:ok,
       %{
         from_dt: from_dt,
         to_dt: to_dt,
         from_utc: from_utc,
         to_utc: to_utc,
         complete: value["complete"],
         canonical: %{
           "from_utc" => from_utc,
           "to_utc" => to_utc,
           "complete" => value["complete"]
         }
       }}
    else
      {:error, _} = error -> error
    end
  end

  defp normalize_coverage(_value), do: {:error, "invalid_coverage"}

  defp normalize_identities(values) when is_list(values) and length(values) <= @max_identities do
    with {:ok, identities} <- map_ok(values, &normalize_identity/1),
         true <-
           unique_by?(identities, &{&1.network, &1.peer_id}) || {:error, "duplicate_identity"} do
      {:ok, identities}
    else
      {:error, _} = error -> error
      false -> {:error, "duplicate_identity"}
    end
  end

  defp normalize_identities(_values), do: {:error, "too_many_identities"}

  defp normalize_identity(value) when is_map(value) do
    required = ~w(network peer_id)

    with :ok <- exact_keys(value, @identity_keys, required),
         {:ok, network} <- network(value["network"]),
         {:ok, peer_id} <- opaque_id(value["peer_id"], "peer_id", 256),
         {:ok, display_name} <- optional_human_text(value["display_name"], "display_name", 120),
         {:ok, phone_e164} <- optional_e164(value["phone_e164"]),
         {:ok, email} <- optional_email(value["email"]),
         {:ok, username} <- optional_human_text(value["username"], "username", 128) do
      canonical =
        %{
          "network" => network,
          "peer_id" => peer_id,
          "display_name" => display_name,
          "phone_e164" => phone_e164,
          "email" => email,
          "username" => username
        }
        |> drop_nils()

      {:ok,
       %{
         network: network,
         peer_id: peer_id,
         display_name: display_name,
         phone_e164: phone_e164,
         email: email,
         username: username,
         canonical: canonical
       }}
    end
  end

  defp normalize_identity(_value), do: {:error, "invalid_identity"}

  defp normalize_activity_days(values, timezone, coverage)
       when is_list(values) and length(values) <= @max_activity_days do
    with {:ok, days} <- map_ok(values, &normalize_activity_day(&1, timezone, coverage)),
         true <-
           unique_by?(days, &{&1.network, &1.peer_id, &1.local_date}) ||
             {:error, "duplicate_activity_day"} do
      {:ok, days}
    else
      {:error, _} = error -> error
      false -> {:error, "duplicate_activity_day"}
    end
  end

  defp normalize_activity_days(_values, _timezone, _coverage),
    do: {:error, "too_many_activity_days"}

  defp normalize_activity_day(value, timezone, coverage) when is_map(value) do
    if value["deleted"] == true do
      normalize_deleted_activity_day(value, timezone, coverage)
    else
      normalize_active_activity_day(value, timezone, coverage)
    end
  end

  defp normalize_activity_day(_value, _timezone, _coverage),
    do: {:error, "invalid_activity_day"}

  defp normalize_active_activity_day(value, timezone, coverage) do
    with :ok <- exact_keys(value, @active_activity_keys, @active_activity_keys),
         {:ok, network} <- network(value["network"]),
         {:ok, peer_id} <- opaque_id(value["peer_id"], "peer_id", 256),
         true <- value["chat_type"] == "direct" || {:error, "direct_chats_only"},
         {:ok, local_date} <- date(value["local_date"], "local_date"),
         {:ok, first_dt, first_utc} <- utc_datetime(value["first_at_utc"], "first_at_utc"),
         {:ok, last_dt, last_utc} <- utc_datetime(value["last_at_utc"], "last_at_utc"),
         true <- DateTime.compare(first_dt, last_dt) != :gt || {:error, "invalid_activity_range"},
         true <-
           within_coverage?(first_dt, last_dt, coverage) || {:error, "activity_outside_coverage"},
         true <- local_day?(first_dt, local_date, timezone) || {:error, "local_date_mismatch"},
         true <- local_day?(last_dt, local_date, timezone) || {:error, "local_date_mismatch"},
         {:ok, inbound_count} <- daily_count(value["inbound_count"], "inbound_count"),
         {:ok, outbound_count} <- daily_count(value["outbound_count"], "outbound_count"),
         true <- inbound_count + outbound_count > 0 || {:error, "empty_activity_day"} do
      canonical = %{
        "network" => network,
        "peer_id" => peer_id,
        "chat_type" => "direct",
        "local_date" => local_date,
        "first_at_utc" => first_utc,
        "last_at_utc" => last_utc,
        "inbound_count" => inbound_count,
        "outbound_count" => outbound_count
      }

      {:ok,
       %{
         network: network,
         peer_id: peer_id,
         local_date: local_date,
         first_at_utc: first_utc,
         last_at_utc: last_utc,
         inbound_count: inbound_count,
         outbound_count: outbound_count,
         deleted: false,
         canonical: canonical
       }}
    else
      {:error, _} = error -> error
    end
  end

  defp normalize_deleted_activity_day(value, timezone, coverage) do
    with :ok <- exact_keys(value, @deleted_activity_keys, @deleted_activity_keys),
         {:ok, network} <- network(value["network"]),
         {:ok, peer_id} <- opaque_id(value["peer_id"], "peer_id", 256),
         true <- value["chat_type"] == "direct" || {:error, "direct_chats_only"},
         true <- value["deleted"] == true || {:error, "invalid_activity_deletion"},
         {:ok, local_date} <- date(value["local_date"], "local_date"),
         true <-
           local_date_within_coverage?(local_date, timezone, coverage) ||
             {:error, "activity_outside_coverage"} do
      canonical = %{
        "network" => network,
        "peer_id" => peer_id,
        "chat_type" => "direct",
        "local_date" => local_date,
        "deleted" => true
      }

      {:ok,
       %{
         network: network,
         peer_id: peer_id,
         local_date: local_date,
         first_at_utc: nil,
         last_at_utc: nil,
         inbound_count: 0,
         outbound_count: 0,
         deleted: true,
         canonical: canonical
       }}
    else
      {:error, _} = error -> error
    end
  end

  defp same_identity_lanes(identities, activity_days) do
    identity_lanes = MapSet.new(identities, &{&1.network, &1.peer_id})
    activity_lanes = MapSet.new(activity_days, &{&1.network, &1.peer_id})
    if identity_lanes == activity_lanes, do: :ok, else: {:error, "identity_activity_mismatch"}
  end

  defp seen_ranges(activity_days) do
    activity_days
    |> Enum.reject(& &1.deleted)
    |> Enum.reduce(%{}, fn day, acc ->
      Map.update(
        acc,
        {day.network, day.peer_id},
        %{first: day.first_at_utc, last: day.last_at_utc},
        fn range ->
          %{first: min(range.first, day.first_at_utc), last: max(range.last, day.last_at_utc)}
        end
      )
    end)
  end

  defp exact_keys(map, allowed, required) do
    keys = Map.keys(map)

    cond do
      not Enum.all?(keys, &is_binary/1) -> {:error, "invalid_keys"}
      Enum.any?(keys, &(&1 not in allowed)) -> {:error, "unknown_field"}
      Enum.any?(required, &(not Map.has_key?(map, &1))) -> {:error, "missing_field"}
      true -> :ok
    end
  end

  defp opaque_id(value, _field, max) when is_binary(value) and byte_size(value) in 1..max//1 do
    if Regex.match?(~r/\A[\x21-\x7E]+\z/, value),
      do: {:ok, value},
      else: {:error, "invalid_identifier"}
  end

  defp opaque_id(_value, _field, _max), do: {:error, "invalid_identifier"}

  defp optional_human_text(nil, _field, _max), do: {:ok, nil}

  defp optional_human_text(value, _field, max) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" -> {:ok, nil}
      String.length(value) > max -> {:error, "invalid_identity_hint"}
      Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) -> {:error, "invalid_identity_hint"}
      true -> {:ok, value}
    end
  end

  defp optional_human_text(_value, _field, _max), do: {:error, "invalid_identity_hint"}

  defp optional_e164(nil), do: {:ok, nil}

  defp optional_e164(value) do
    case IdentityMatcher.normalize_e164(value) do
      nil -> {:error, "invalid_phone_e164"}
      normalized -> {:ok, normalized}
    end
  end

  defp optional_email(nil), do: {:ok, nil}

  defp optional_email(value) when is_binary(value) and byte_size(value) <= 254 do
    email = value |> String.trim() |> String.downcase()

    if not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, email) and
         Regex.match?(~r/\A[^\s@]+@[^\s@]+\.[^\s@]+\z/u, email),
       do: {:ok, email},
       else: {:error, "invalid_email"}
  end

  defp optional_email(_value), do: {:error, "invalid_email"}

  defp positive_integer(value, _field) when is_integer(value) and value > 0, do: {:ok, value}
  defp positive_integer(_value, _field), do: {:error, "invalid_sequence"}

  defp configured_timezone(value) when is_binary(value) do
    configured = Application.get_env(:mcp, :local_tz, "Etc/UTC")
    if value == configured, do: {:ok, value}, else: {:error, "timezone_mismatch"}
  end

  defp configured_timezone(_value), do: {:error, "timezone_mismatch"}

  defp network(value) when value in @networks, do: {:ok, value}
  defp network(_value), do: {:error, "unsupported_network"}

  defp optional_network(nil), do: {:ok, nil}
  defp optional_network(value), do: network(value)

  defp normalized_status(value) when value in @statuses, do: {:ok, value}
  defp normalized_status(_value), do: {:error, "invalid_status"}

  defp daily_count(value, _field)
       when is_integer(value) and value >= 0 and value <= @max_daily_count,
       do: {:ok, value}

  defp daily_count(_value, _field), do: {:error, "invalid_count"}

  defp utc_datetime(value, _field) when is_binary(value) do
    with {:ok, dt, _offset} <- DateTime.from_iso8601(value) do
      utc = DateTime.shift_zone!(dt, "Etc/UTC")
      {microsecond, _precision} = utc.microsecond
      utc = %{utc | microsecond: {microsecond, 6}}
      {:ok, utc, DateTime.to_iso8601(utc)}
    else
      _ -> {:error, "invalid_timestamp"}
    end
  end

  defp utc_datetime(_value, _field), do: {:error, "invalid_timestamp"}

  defp date(value, _field) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, parsed} -> {:ok, Date.to_iso8601(parsed)}
      _ -> {:error, "invalid_date"}
    end
  end

  defp date(_value, _field), do: {:error, "invalid_date"}

  defp optional_date(nil), do: {:ok, nil}
  defp optional_date(value), do: date(value, "date")

  defp within_coverage?(first, last, coverage) do
    DateTime.compare(first, coverage.from_dt) in [:eq, :gt] and
      DateTime.compare(last, coverage.to_dt) in [:eq, :lt]
  end

  defp reasonable_coverage?(from, to) do
    DateTime.diff(to, from, :day) <= @max_coverage_days and
      DateTime.compare(to, DateTime.add(DateTime.utc_now(), @max_future_seconds, :second)) != :gt
  end

  defp local_day?(datetime, iso_date, timezone) do
    datetime |> DateTime.shift_zone!(timezone) |> DateTime.to_date() |> Date.to_iso8601() ==
      iso_date
  rescue
    _ -> false
  end

  defp local_date_within_coverage?(iso_date, timezone, coverage) do
    {:ok, local_date} = Date.from_iso8601(iso_date)
    from_date = coverage.from_dt |> DateTime.shift_zone!(timezone) |> DateTime.to_date()
    to_date = coverage.to_dt |> DateTime.shift_zone!(timezone) |> DateTime.to_date()

    Date.compare(local_date, from_date) in [:eq, :gt] and
      Date.compare(local_date, to_date) in [:eq, :lt]
  rescue
    _ -> false
  end

  defp map_ok(values, mapper) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case mapper.(value) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp unique_by?(values, mapper) do
    values |> Enum.map(mapper) |> then(&(length(&1) == MapSet.size(MapSet.new(&1))))
  end

  defp identity_key do
    case Application.get_env(:mcp, Mcp.Vault, [])[:key] do
      key when is_binary(key) and byte_size(key) == 32 ->
        {:ok, :crypto.mac(:hmac, :sha256, key, "crm-chat-identity:v1")}

      _ ->
        {:error, "identity_key_unavailable"}
    end
  end

  defp hmac(key, domain, value) do
    :crypto.mac(:hmac, :sha256, key, domain <> <<0>> <> value)
    |> Base.encode16(case: :lower)
  end

  defp peer_hash(key, account_hash, network, peer_id) do
    hmac(key, "peer", account_hash <> <<0>> <> network <> <<0>> <> peer_id)
  end

  defp account_ref(account_hash) when is_binary(account_hash) do
    alias_digest =
      :crypto.hash(:sha256, "crm-chat-account-ref:v1" <> <<0>> <> account_hash)
      |> Base.encode16(case: :lower)

    "beeper-account-" <> String.slice(alias_digest, 0, 16)
  end

  defp storage_limits do
    configured = Application.get_env(:mcp, :crm_chat_storage_limits, %{})

    Map.new(@hard_storage_limits, fn {key, hard_limit} ->
      configured_limit = if is_map(configured), do: configured[key], else: nil

      limit =
        if is_integer(configured_limit) and configured_limit > 0,
          do: min(configured_limit, hard_limit),
          else: hard_limit

      {key, limit}
    end)
  end

  defp canonical_json(value) when is_map(value) do
    body =
      value
      |> Enum.map(fn {key, item} -> {to_string(key), item} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, item} ->
        Jason.encode!(key) <> ":" <> canonical_json(item)
      end)

    "{" <> body <> "}"
  end

  defp canonical_json(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical_json/1) <> "]"

  defp canonical_json(value), do: Jason.encode!(value)

  defp normalize_bulk_selections(selections)
       when length(selections) in 1..@max_bulk_review_rows do
    normalized = Enum.map(selections, &normalize_bulk_selection/1)

    with true <- Enum.all?(normalized, &match?({:ok, {_id, _revision}}, &1)),
         rows <- Enum.map(normalized, fn {:ok, row} -> row end),
         true <- rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == length(rows) do
      {:ok, Enum.sort_by(rows, &elem(&1, 0))}
    else
      _ -> {:error, "invalid_review"}
    end
  end

  defp normalize_bulk_selections(_selections), do: {:error, "invalid_review"}

  defp normalize_bulk_selection({id, revision})
       when is_integer(id) and id > 0 and is_integer(revision) and revision > 0,
       do: {:ok, {id, revision}}

  defp normalize_bulk_selection(%{id: id, revision: revision}),
    do: normalize_bulk_selection({id, revision})

  defp normalize_bulk_selection(%{"id" => id, "revision" => revision}),
    do: normalize_bulk_selection({id, revision})

  defp normalize_bulk_selection(_selection), do: :error

  defp selected_candidate_identities(selections) do
    ids = Enum.map(selections, &elem(&1, 0))
    placeholders = Enum.map_join(ids, ",", fn _ -> "?" end)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, revision, status, network, observed_display_name,
               phone_e164, email, username
        FROM crm_external_identities
        WHERE id IN (#{placeholders})
        """,
        ids
      )

    by_id =
      Map.new(rows, fn [id, revision, status, network, display_name, phone, email, username] ->
        {id,
         %{
           "id" => id,
           "revision" => revision,
           "status" => status,
           "network" => network,
           "display_name" => display_name,
           "phone_e164" => phone,
           "email" => email,
           "username" => username
         }
         |> drop_nils()}
      end)

    identities =
      Enum.map(selections, fn {id, _revision} -> Map.get(by_id, id) end)

    current? =
      Enum.zip(selections, identities)
      |> Enum.all?(fn
        {{id, revision},
         %{"id" => current_id, "revision" => current_revision, "status" => "candidate"}}
        when current_id == id and current_revision == revision ->
          true

        _ ->
          false
      end)

    if current?, do: {:ok, identities}, else: {:error, "review_conflict"}
  end

  defp exact_confirmations(identities, contacts) do
    index = IdentityMatcher.index(contacts)

    Enum.reduce_while(identities, {:ok, []}, fn identity, {:ok, confirmations} ->
      case IdentityMatcher.suggest_indexed(identity, index) do
        {:unique, contact, _basis} ->
          if reviewable_contact?(contact) do
            confirmation = %{
              id: identity["id"],
              contact_uid: contact["uid"],
              contact: review_contact_name(contact)
            }

            {:cont, {:ok, [confirmation | confirmations]}}
          else
            {:halt, {:error, "contact_not_found"}}
          end

        _ ->
          {:halt, {:error, "no_unique_exact_match"}}
      end
    end)
    |> case do
      {:ok, confirmations} -> {:ok, Enum.reverse(confirmations)}
      error -> error
    end
  end

  defp confirm_suggested_transaction(selections, confirmations) do
    case selected_candidate_identities(selections) do
      {:ok, _identities} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    confirmations
    |> Enum.uniq_by(& &1.contact_uid)
    |> Enum.each(fn confirmation ->
      Repo.query!(
        """
        INSERT INTO crm_contacts (uid, display_name) VALUES (?, ?)
        ON CONFLICT(uid) DO UPDATE SET
          display_name = excluded.display_name,
          updated_at = datetime('now')
        WHERE crm_contacts.display_name <> excluded.display_name
        """,
        [confirmation.contact_uid, confirmation.contact]
      )
    end)

    confirmations_by_id = Map.new(confirmations, &{&1.id, &1})

    identities =
      Enum.map(selections, fn {id, revision} ->
        confirmation = Map.fetch!(confirmations_by_id, id)

        case Repo.query!(
               """
               UPDATE crm_external_identities SET
                 status = 'confirmed', contact_uid = ?, confirmed_at = datetime('now'),
                 confirmation_nonce = ?, revision = revision + 1, updated_at = datetime('now')
               WHERE id = ? AND revision = ? AND status = 'candidate'
               RETURNING id
               """,
               [confirmation.contact_uid, new_confirmation_nonce(), id, revision]
             ) do
          %{rows: [[^id]]} -> %{"id" => id, "status" => "confirmed"}
          _ -> Repo.rollback("review_conflict")
        end
      end)

    {:ok, %{"count" => length(identities), "identities" => identities}}
  end

  defp ignore_identities_transaction(selections) do
    case selected_candidate_identities(selections) do
      {:ok, _identities} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    identities =
      Enum.map(selections, fn {id, revision} ->
        case Repo.query!(
               """
               UPDATE crm_external_identities SET
                 status = 'ignored', contact_uid = NULL, confirmed_at = NULL,
                 confirmation_nonce = NULL,
                 observed_display_name = NULL, phone_e164 = NULL, email = NULL, username = NULL,
                 revision = revision + 1, updated_at = datetime('now')
               WHERE id = ? AND revision = ? AND status = 'candidate'
               RETURNING id
               """,
               [id, revision]
             ) do
          %{rows: [[^id]]} ->
            Repo.query!("DELETE FROM crm_chat_activity_days WHERE identity_id = ?", [id])
            %{"id" => id, "status" => "ignored"}

          _ ->
            Repo.rollback("review_conflict")
        end
      end)

    {:ok, %{"count" => length(identities), "identities" => identities}}
  end

  defp identity_contacts(opts \\ []) do
    case Application.get_env(:mcp, :crm_identity_contacts) do
      fun when is_function(fun, 0) ->
        normalize_identity_contacts(fun.())

      nil ->
        module =
          Application.get_env(:mcp, :crm_identity_directory_module, DirectorySnapshot)

        normalize_identity_contacts(module.fetch(force: Keyword.get(opts, :fresh, false) == true))

      _invalid ->
        {:error, "contact_directory_unavailable"}
    end
  rescue
    _error -> {:error, "contact_directory_unavailable"}
  catch
    _, _ -> {:error, "contact_directory_unavailable"}
  end

  defp normalize_identity_contacts({:ok, contacts, source_truncated?})
       when is_list(contacts) and is_boolean(source_truncated?),
       do: {:ok, contacts, source_truncated?}

  # Compatibility seam for focused tests and existing local callers. Production
  # uses DirectorySnapshot and therefore always carries explicit boundedness.
  defp normalize_identity_contacts({:ok, contacts}) when is_list(contacts),
    do: {:ok, contacts, false}

  defp normalize_identity_contacts({:error, _reason} = error), do: error
  defp normalize_identity_contacts(_result), do: {:error, "contact_directory_unavailable"}

  defp find_identity_contact(contacts, contact_uid, source_truncated?) do
    case Enum.find(contacts, &(&1["uid"] == contact_uid)) do
      nil when source_truncated? -> {:error, "contact_directory_bounded"}
      nil -> {:error, "contact_not_found"}
      contact -> {:ok, contact}
    end
  end

  defp contact_matches?(contact, query) do
    endpoints = (contact["impps"] || []) ++ (contact["social_profiles"] || [])

    name_match? = human_name_match?(contact["name"], query)
    phone_match? = phone_match?(contact["phones"] || [], query)

    values =
      (contact["emails"] || []) ++
        (contact["phones"] || []) ++
        Enum.flat_map(endpoints, fn
          endpoint when is_map(endpoint) ->
            [endpoint["service"], endpoint["username"], endpoint["uri"]]

          _endpoint ->
            []
        end)

    name_match? or phone_match? or Enum.any?(values, &contains_query?(&1, query))
  end

  defp human_name_match?(name, query) when is_binary(name) do
    if not String.valid?(name) do
      false
    else
      contains_query?(name, query) or matching_outer_name_terms?(name, query)
    end
  end

  defp human_name_match?(_name, _query), do: false

  defp matching_outer_name_terms?(name, query) do
    name_terms = search_terms(name)
    query_terms = search_terms(query)

    length(name_terms) >= 2 and length(query_terms) >= 2 and
      (length(name_terms) >= 3 or length(query_terms) >= 3) and
      hd(name_terms) == hd(query_terms) and List.last(name_terms) == List.last(query_terms)
  end

  defp search_terms(value) do
    value
    |> String.downcase()
    |> String.split(~r/\s+/u, trim: true)
  end

  defp phone_match?(phones, query) when is_list(phones) do
    case IdentityMatcher.normalize_e164(query) do
      nil -> false
      normalized -> Enum.any?(phones, &(IdentityMatcher.normalize_e164(&1) == normalized))
    end
  end

  defp phone_match?(_phones, _query), do: false

  defp contains_query?(value, query) when is_binary(value) do
    String.valid?(value) and String.contains?(String.downcase(value), query)
  end

  defp contains_query?(_value, _query), do: false

  defp contact_evidence_incomplete?(contact) when is_map(contact) do
    Enum.any?(~w(phones emails impps social_profiles), fn key ->
      contact[key <> "_incomplete"] == true
    end)
  end

  defp contact_evidence_incomplete?(_contact), do: true

  defp review_contact_name(contact) do
    case bounded_text(contact["name"], 160) do
      name when is_binary(name) ->
        if String.trim(name) == "", do: "Unnamed contact", else: name

      _name ->
        "Unnamed contact"
    end
  end

  defp review_contact(contact) do
    %{
      "uid" => contact["uid"],
      "name" => bounded_text(contact["name"], 160),
      "emails" => bounded_list(contact["emails"], 3, 254),
      "phones" => bounded_list(contact["phones"], 3, 40),
      "impps" => bounded_endpoints(contact["impps"]),
      "social_profiles" => bounded_endpoints(contact["social_profiles"])
    }
    |> drop_nils()
  end

  defp reviewable_contact?(%{"uid" => uid}) when is_binary(uid) and byte_size(uid) in 1..512//1,
    do: not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, uid)

  defp reviewable_contact?(_contact), do: false

  defp bounded_list(values, count, max) when is_list(values) do
    values |> Enum.filter(&is_binary/1) |> Enum.take(count) |> Enum.map(&bounded_text(&1, max))
  end

  defp bounded_list(_values, _count, _max), do: []

  defp bounded_endpoints(values) when is_list(values) do
    values
    |> Enum.take(3)
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn endpoint ->
      endpoint
      |> Map.take(["service", "username", "uri"])
      |> Map.new(fn {key, value} -> {key, bounded_text(value, 256)} end)
      |> drop_nils()
    end)
  end

  defp bounded_endpoints(_values), do: []

  defp bounded_text(value, max) when is_binary(value) do
    value
    |> String.replace(~r/[\p{Cc}\p{Cf}]/u, "�")
    |> String.slice(0, max)
  end

  defp bounded_text(_value, _max), do: nil

  defp identity_row([
         id,
         revision,
         status,
         network,
         account_hash,
         display_name,
         phone_e164,
         email,
         username,
         contact_uid,
         contact,
         first_activity_on,
         last_activity_on,
         activity_day_count,
         inbound_count,
         outbound_count
       ]) do
    %{
      "id" => id,
      "revision" => revision,
      "status" => status,
      "network" => network,
      "account_ref" => account_ref(account_hash),
      "display_name" => display_name,
      "phone_e164" => phone_e164,
      "email" => email,
      "username" => username,
      "contact_uid" => contact_uid,
      "contact" => contact,
      "first_activity_on" => first_activity_on,
      "last_activity_on" => last_activity_on,
      "activity_day_count" => activity_day_count,
      "inbound_count" => inbound_count,
      "outbound_count" => outbound_count
    }
    |> drop_nils()
  end

  defp optional_filter(value, sql) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> {sql, trimmed}
    end
  end

  defp optional_filter(_value, _sql), do: nil

  defp unwrap_transaction({:ok, result}), do: result
  defp unwrap_transaction({:error, reason}) when is_binary(reason), do: {:error, reason}
  defp unwrap_transaction({:error, _reason}), do: {:error, "storage_error"}

  defp storage_error(%{sqlite: %{code: _code}}), do: "storage_error"
  defp storage_error(_reason), do: "storage_error"

  defp drop_nils(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp bool_to_int(true), do: 1
  defp bool_to_int(false), do: 0

  defp unavailable_source_status do
    %{
      available: false,
      instances: 0,
      last_success_at: nil,
      coverage_from_utc: nil,
      coverage_to_utc: nil,
      coverage_complete: false
    }
  end

  defp latest_source_coverage do
    case Repo.query!("""
         SELECT s.last_success_at, b.coverage_from_utc, b.coverage_to_utc, b.coverage_complete
         FROM crm_chat_ingest_batches AS b
         JOIN crm_chat_source_instances AS s ON s.id = b.source_instance_id
         ORDER BY b.id DESC
         LIMIT 1
         """) do
      %{rows: [[last_success, coverage_from, coverage_to, complete]]} ->
        {last_success, coverage_from, coverage_to, complete}

      _ ->
        {nil, nil, nil, 0}
    end
  end

  defp clamp(value, max) when is_integer(value) and value > 0, do: min(value, max)
  defp clamp(_value, max), do: max
end
