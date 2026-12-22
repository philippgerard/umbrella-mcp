defmodule Mcp.Crm.ContactEnrichment do
  @moduledoc """
  Prepares and executes an optional CardDAV enrichment for an already-confirmed
  chat identity.

  Linking and enrichment deliberately remain separate effects. The local CRM
  link must exist before this module is called; `prepare/1` reuses the current
  complete strict CRM directory snapshot to resolve one unique same-origin
  resource, then GETs only that current vCard and ETag through `Mcp.Contacts`.
  A Console-only approval persists those exact bytes, while `execute/1`
  revalidates the meaningful CRM identity state before sending the staged
  CardDAV update.

  Routine chat ingestion revisions are not part of the precondition. The
  fingerprint covers only the confirmed contact link, network, and portable
  identity hints that determine the enrichment, so an unchanged observation
  cannot make a pending approval drift.
  """

  alias Mcp.Crm.{DirectorySnapshot, IdentityMatcher}
  alias Mcp.Repos.Crm, as: Repo

  @networks ~w(signal telegram whatsapp)
  @max_batch_identities 25
  @max_batch_contacts 25
  @max_batch_staged_bytes 1_048_576
  @batch_concurrency 4
  @type prepare_result :: {:ok, map() | :already_present} | {:error, atom()}

  @doc """
  Resolve one confirmed identity into a content-bound CardDAV effect.

  Returns `{:ok, :already_present}` when every eligible entry is already on the
  card, `{:ok, effect}` when an approval should be staged, or an error without
  changing either CRM or CardDAV.
  """
  @spec prepare(integer()) :: prepare_result()
  def prepare(identity_id) when is_integer(identity_id) and identity_id > 0 do
    with {:ok, identity} <- confirmed_identity(identity_id),
         :ok <- require_portable_hint(identity),
         {:ok, href} <- directory_module().resolve_contact_href(identity.contact_uid),
         {:ok, prepared} <-
           contacts_module().prepare_add_messaging_identity_at_href(
             identity.contact_uid,
             href,
             contact_identity(identity)
           ),
         {:ok, prepared} <- normalize_prepared(prepared, identity) do
      if prepared["changed"] do
        {:ok, approval_effect(identity, prepared)}
      else
        {:ok, :already_present}
      end
    else
      {:error, reason} -> {:error, safe_prepare_error(reason)}
    end
  rescue
    _error -> {:error, :contact_enrichment_unavailable}
  catch
    _, _ -> {:error, :contact_enrichment_unavailable}
  end

  def prepare(_identity_id), do: {:error, :invalid_identity}

  @doc """
  Prepare one bounded, content-bound CardDAV effect for several confirmed links.

  Identities sharing a CardDAV contact are folded into one exact vCard/ETag
  target. Each unique card is fetched once. The returned approval payload is
  capped so a bulk convenience cannot turn the plaintext pending-action store
  into an unbounded copy of contact cards.
  """
  @spec prepare_batch([pos_integer()]) :: prepare_result()
  def prepare_batch(identity_ids) when is_list(identity_ids) do
    with {:ok, identity_ids} <- normalize_batch_identity_ids(identity_ids),
         {:ok, identities} <- confirmed_identities(identity_ids),
         :ok <- require_portable_hints(identities),
         groups <- group_identities_by_contact(identities),
         :ok <- require_contact_bound(groups),
         {:ok, prepared_cards} <- prepare_contact_groups(groups),
         {:ok, result} <- batch_approval_effect(identities, prepared_cards) do
      {:ok, result}
    else
      {:error, reason} -> {:error, safe_prepare_error(reason)}
    end
  rescue
    _error -> {:error, :contact_enrichment_unavailable}
  catch
    _, _ -> {:error, :contact_enrichment_unavailable}
  end

  def prepare_batch(_identity_ids), do: {:error, :invalid_identity_batch}

  @doc """
  Execute the exact staged CardDAV update after revalidating its CRM binding.

  The returned outcome is deliberately locator-free because approval outcomes
  are persisted and may later be rendered or notified.
  """
  @spec execute(map()) :: {:ok, map()} | {:error, atom()}
  def execute(
        %{
          "identity_id" => identity_id,
          "identity_state_sha256" => expected_fingerprint,
          "contact_uid" => expected_contact_uid,
          "network" => expected_network,
          "additions" => additions,
          "changed" => changed
        } = effect
      )
      when is_integer(identity_id) and identity_id > 0 and
             is_binary(expected_fingerprint) and byte_size(expected_fingerprint) == 64 and
             is_binary(expected_contact_uid) and expected_contact_uid != "" and
             expected_network in @networks and is_list(additions) and is_boolean(changed) do
    with {:ok, identity} <- confirmed_identity(identity_id),
         :ok <- revalidate_identity(identity, effect),
         :ok <- validate_additions(additions, changed) do
      execute_prepared(effect, additions, changed)
    end
  rescue
    _error -> {:error, :contact_enrichment_unavailable}
  catch
    _, _ -> {:error, :contact_enrichment_unavailable}
  end

  def execute(_effect), do: {:error, :missing_precondition}

  @doc """
  Execute a plural, exact staged CardDAV effect.

  Every selected identity fingerprint and every card shape is validated before
  any provider write starts. Independent cards then run with bounded
  concurrency. The worker stream is fully drained; a non-all-success result is
  reported as drift, uncertain, or possibly partial and never as a clean
  no-write outcome.
  """
  @spec execute_batch(map()) :: {:ok, map()} | {:error, atom()}
  def execute_batch(%{"identities" => identity_effects, "cards" => cards} = effect)
      when is_list(identity_effects) and is_list(cards) do
    with :ok <- validate_batch_effect(effect),
         :ok <- revalidate_batch_identities(identity_effects) do
      execute_prepared_cards(effect, cards)
    end
  rescue
    _error -> {:error, :contact_enrichment_unavailable}
  catch
    _, _ -> {:error, :contact_enrichment_unavailable}
  end

  def execute_batch(_effect), do: {:error, :missing_precondition}

  defp confirmed_identity(identity_id) do
    case Repo.query(
           """
           SELECT id, status, contact_uid, network, phone_e164, username,
                  confirmed_at, confirmation_nonce
           FROM crm_external_identities
           WHERE id = ?
           """,
           [identity_id]
         ) do
      {:ok,
       %{
         rows: [
           [
             ^identity_id,
             "confirmed",
             contact_uid,
             network,
             phone_e164,
             username,
             confirmed_at,
             confirmation_nonce
           ]
         ]
       }}
      when is_binary(contact_uid) and contact_uid != "" and network in @networks and
             is_binary(confirmed_at) and confirmed_at != "" and
             is_binary(confirmation_nonce) and byte_size(confirmation_nonce) == 64 ->
        {:ok,
         %{
           id: identity_id,
           status: "confirmed",
           contact_uid: contact_uid,
           network: network,
           phone_e164: phone_e164,
           username: username,
           confirmed_at: confirmed_at,
           confirmation_nonce: confirmation_nonce
         }}

      {:ok,
       %{
         rows: [
           [
             ^identity_id,
             _status,
             _uid,
             _network,
             _phone,
             _username,
             _confirmed_at,
             _confirmation_nonce
           ]
         ]
       }} ->
        {:error, :identity_not_confirmed}

      {:ok, %{rows: []}} ->
        {:error, :identity_not_found}

      _other ->
        {:error, :contact_enrichment_unavailable}
    end
  end

  defp normalize_batch_identity_ids(identity_ids)
       when length(identity_ids) in 1..@max_batch_identities do
    if Enum.all?(identity_ids, &(is_integer(&1) and &1 > 0)) and
         length(Enum.uniq(identity_ids)) == length(identity_ids) do
      {:ok, Enum.sort(identity_ids)}
    else
      {:error, :invalid_identity_batch}
    end
  end

  defp normalize_batch_identity_ids(_identity_ids), do: {:error, :invalid_identity_batch}

  defp confirmed_identities(identity_ids) do
    Enum.reduce_while(identity_ids, {:ok, []}, fn identity_id, {:ok, identities} ->
      case confirmed_identity(identity_id) do
        {:ok, identity} -> {:cont, {:ok, [identity | identities]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, identities} -> {:ok, Enum.reverse(identities)}
      error -> error
    end
  end

  defp require_portable_hints(identities) do
    Enum.reduce_while(identities, :ok, fn identity, :ok ->
      case require_portable_hint(identity) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp group_identities_by_contact(identities) do
    identities
    |> Enum.group_by(& &1.contact_uid)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp require_contact_bound(groups) when length(groups) <= @max_batch_contacts, do: :ok
  defp require_contact_bound(_groups), do: {:error, :too_many_contacts}

  defp prepare_contact_groups(groups) do
    with {:ok, targets} <- resolve_group_targets(groups) do
      results =
        targets
        |> Task.async_stream(
          fn {contact_uid, href, identities} ->
            result =
              contacts_module().prepare_add_messaging_identities_at_href(
                contact_uid,
                href,
                Enum.map(identities, &contact_identity/1)
              )

            {contact_uid, identities, result}
          end,
          max_concurrency: min(@batch_concurrency, max(length(targets), 1)),
          ordered: true,
          timeout: :infinity
        )
        |> Enum.to_list()

      normalize_prepared_groups(results)
    end
  end

  defp resolve_group_targets(groups) do
    Enum.reduce_while(groups, {:ok, []}, fn {contact_uid, identities}, {:ok, targets} ->
      case directory_module().resolve_contact_href(contact_uid) do
        {:ok, href} when is_binary(href) and href != "" ->
          {:cont, {:ok, [{contact_uid, href, identities} | targets]}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        _ ->
          {:halt, {:error, :contact_target_unavailable}}
      end
    end)
    |> case do
      {:ok, targets} -> {:ok, Enum.reverse(targets)}
      error -> error
    end
  end

  defp normalize_prepared_groups(results) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, {contact_uid, identities, {:ok, prepared}}}, {:ok, cards} ->
        case normalize_batch_prepared(prepared, contact_uid, identities) do
          {:ok, card} -> {:cont, {:ok, [card | cards]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      {:ok, {_contact_uid, _identities, {:error, reason}}}, _acc ->
        {:halt, {:error, reason}}

      {:exit, _reason}, _acc ->
        {:halt, {:error, :carddav_prepare_failed}}

      _invalid, _acc ->
        {:halt, {:error, :invalid_contact_effect}}
    end)
    |> case do
      {:ok, cards} -> {:ok, Enum.reverse(cards)}
      error -> error
    end
  end

  defp normalize_batch_prepared(
         %{
           "href" => href,
           "etag" => etag,
           "vcard" => vcard,
           "uid" => contact_uid,
           "name" => name,
           "additions" => additions,
           "changed" => changed
         },
         expected_contact_uid,
         identities
       )
       when is_binary(href) and href != "" and is_binary(etag) and etag != "" and
              is_binary(vcard) and vcard != "" and is_binary(contact_uid) and
              is_list(additions) and is_boolean(changed) and is_list(identities) and
              identities != [] do
    with true <- contact_uid == expected_contact_uid || {:error, :contact_changed},
         :ok <- validate_additions(additions, changed),
         true <- (is_nil(name) or is_binary(name)) || {:error, :invalid_contact_effect} do
      {:ok,
       %{
         "contact_uid" => contact_uid,
         "contact" => contact_name(name),
         "identity_ids" => Enum.map(identities, & &1.id),
         "additions" => additions,
         "changed" => changed,
         "href" => href,
         "etag" => etag,
         "vcard" => vcard
       }}
    else
      {:error, _reason} = error -> error
    end
  end

  defp normalize_batch_prepared(_prepared, _expected_contact_uid, _identities),
    do: {:error, :invalid_contact_effect}

  defp require_portable_hint(%{network: "whatsapp", phone_e164: phone}) do
    if valid_phone?(phone), do: :ok, else: {:error, :no_portable_identity_hint}
  end

  defp require_portable_hint(%{network: network, username: username, phone_e164: phone})
       when network in ["signal", "telegram"] do
    if present?(username) or valid_phone?(phone),
      do: :ok,
      else: {:error, :no_portable_identity_hint}
  end

  defp require_portable_hint(_identity), do: {:error, :unsupported_network}

  defp valid_phone?(phone), do: not is_nil(IdentityMatcher.normalize_e164(phone))

  defp contact_identity(identity) do
    %{
      "network" => identity.network,
      "phone_e164" => identity.phone_e164,
      "username" => identity.username
    }
  end

  defp normalize_prepared(
         %{
           "href" => href,
           "etag" => etag,
           "vcard" => vcard,
           "uid" => contact_uid,
           "name" => name,
           "network" => network,
           "additions" => additions,
           "changed" => changed
         } = prepared,
         identity
       )
       when is_binary(href) and href != "" and is_binary(etag) and etag != "" and
              is_binary(vcard) and vcard != "" and is_binary(contact_uid) and
              is_list(additions) and is_boolean(changed) do
    with true <- contact_uid == identity.contact_uid || {:error, :contact_changed},
         true <- network == identity.network || {:error, :identity_changed},
         :ok <- validate_additions(additions, changed),
         true <- (is_nil(name) or is_binary(name)) || {:error, :invalid_contact_effect} do
      {:ok,
       Map.take(prepared, [
         "href",
         "etag",
         "vcard",
         "uid",
         "name",
         "network",
         "additions",
         "changed"
       ])}
    else
      {:error, _reason} = error -> error
    end
  end

  defp normalize_prepared(_prepared, _identity), do: {:error, :invalid_contact_effect}

  defp validate_additions([], false), do: :ok

  defp validate_additions(additions, true) when additions != [] do
    if Enum.all?(additions, &valid_addition?/1),
      do: :ok,
      else: {:error, :invalid_contact_effect}
  end

  defp validate_additions(_additions, _changed), do: {:error, :invalid_contact_effect}

  defp valid_addition?(%{"kind" => kind, "service" => service, "value" => value})
       when is_binary(kind) and kind != "" and is_binary(service) and service != "" and
              is_binary(value) and value != "",
       do: true

  defp valid_addition?(_addition), do: false

  defp approval_effect(identity, prepared) do
    %{
      "identity_id" => identity.id,
      "identity_state_sha256" => identity_fingerprint(identity),
      "contact_uid" => identity.contact_uid,
      "contact" => contact_name(prepared["name"]),
      "network" => identity.network,
      "additions" => prepared["additions"],
      "changed" => true,
      "href" => prepared["href"],
      "etag" => prepared["etag"],
      "vcard" => prepared["vcard"]
    }
  end

  defp batch_approval_effect(identities, prepared_cards) do
    cards = Enum.filter(prepared_cards, & &1["changed"])

    if cards == [] do
      {:ok, :already_present}
    else
      identity_effects =
        Enum.map(identities, fn identity ->
          %{
            "identity_id" => identity.id,
            "identity_state_sha256" => identity_fingerprint(identity),
            "contact_uid" => identity.contact_uid,
            "network" => identity.network
          }
        end)

      cards = Enum.map(cards, &Map.delete(&1, "changed"))

      effect = %{
        "identities" => identity_effects,
        "cards" => cards,
        "identity_count" => length(identity_effects),
        "contact_count" => length(cards),
        "addition_count" => Enum.sum(Enum.map(cards, &length(&1["additions"])))
      }

      if staged_bytes(effect) <= @max_batch_staged_bytes,
        do: {:ok, effect},
        else: {:error, :batch_payload_too_large}
    end
  end

  defp validate_batch_effect(effect) do
    identity_effects = effect["identities"]
    cards = effect["cards"]
    identity_ids = Enum.map(identity_effects, & &1["identity_id"])
    contact_uids = Enum.map(cards, & &1["contact_uid"])
    hrefs = Enum.map(cards, & &1["href"])

    cond do
      length(identity_effects) not in 1..@max_batch_identities ->
        {:error, :missing_precondition}

      length(cards) not in 1..@max_batch_contacts ->
        {:error, :missing_precondition}

      effect["identity_count"] != length(identity_effects) ->
        {:error, :missing_precondition}

      effect["contact_count"] != length(cards) ->
        {:error, :missing_precondition}

      effect["addition_count"] != Enum.sum(Enum.map(cards, &length(&1["additions"] || []))) ->
        {:error, :missing_precondition}

      staged_bytes(effect) > @max_batch_staged_bytes ->
        {:error, :missing_precondition}

      length(Enum.uniq(identity_ids)) != length(identity_ids) ->
        {:error, :missing_precondition}

      length(Enum.uniq(contact_uids)) != length(contact_uids) ->
        {:error, :missing_precondition}

      length(Enum.uniq(hrefs)) != length(hrefs) ->
        {:error, :missing_precondition}

      not Enum.all?(identity_effects, &valid_batch_identity_effect?/1) ->
        {:error, :missing_precondition}

      not Enum.all?(cards, &valid_batch_card?/1) ->
        {:error, :missing_precondition}

      not valid_batch_relationships?(identity_effects, cards) ->
        {:error, :missing_precondition}

      true ->
        :ok
    end
  end

  defp valid_batch_identity_effect?(%{
         "identity_id" => identity_id,
         "identity_state_sha256" => fingerprint,
         "contact_uid" => contact_uid,
         "network" => network
       })
       when is_integer(identity_id) and identity_id > 0 and is_binary(fingerprint) and
              byte_size(fingerprint) == 64 and is_binary(contact_uid) and contact_uid != "" and
              network in @networks,
       do: true

  defp valid_batch_identity_effect?(_effect), do: false

  defp valid_batch_card?(%{
         "contact_uid" => contact_uid,
         "identity_ids" => identity_ids,
         "additions" => additions,
         "href" => href,
         "etag" => etag,
         "vcard" => vcard
       })
       when is_binary(contact_uid) and contact_uid != "" and is_list(identity_ids) and
              identity_ids != [] and is_list(additions) and additions != [] and
              is_binary(href) and href != "" and is_binary(etag) and etag != "" and
              is_binary(vcard) and vcard != "" do
    length(Enum.uniq(identity_ids)) == length(identity_ids) and
      Enum.all?(identity_ids, &(is_integer(&1) and &1 > 0)) and
      Enum.all?(additions, &valid_addition?/1)
  end

  defp valid_batch_card?(_card), do: false

  defp valid_batch_relationships?(identity_effects, cards) do
    expected_by_contact =
      Enum.group_by(identity_effects, & &1["contact_uid"], & &1["identity_id"])

    Enum.all?(cards, fn card ->
      Enum.sort(card["identity_ids"]) ==
        expected_by_contact |> Map.get(card["contact_uid"], []) |> Enum.sort()
    end)
  end

  defp revalidate_batch_identities(identity_effects) do
    identity_ids = Enum.map(identity_effects, & &1["identity_id"])

    with {:ok, identities} <- confirmed_identities(identity_ids) do
      current_by_id = Map.new(identities, &{&1.id, &1})

      Enum.reduce_while(identity_effects, :ok, fn effect, :ok ->
        case Map.fetch(current_by_id, effect["identity_id"]) do
          {:ok, identity} ->
            case revalidate_identity(identity, effect) do
              :ok -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, reason}}
            end

          :error ->
            {:halt, {:error, :identity_changed}}
        end
      end)
    end
  end

  defp execute_prepared_cards(effect, cards) do
    results =
      cards
      |> Task.async_stream(
        fn card -> contacts_module().put_contact(card["href"], card["etag"], card["vcard"]) end,
        max_concurrency: min(@batch_concurrency, length(cards)),
        ordered: false,
        timeout: :infinity
      )
      |> Enum.to_list()

    successes = Enum.count(results, &match?({:ok, {:ok, _outcome}}, &1))

    cond do
      successes == length(cards) ->
        {:ok,
         %{
           "updated_contact_count" => length(cards),
           "identity_count" => effect["identity_count"],
           "addition_count" => effect["addition_count"]
         }}

      successes > 0 ->
        {:error, :carddav_batch_possibly_partial}

      Enum.all?(results, &match?({:ok, {:error, :drift}}, &1)) ->
        {:error, :drift}

      true ->
        {:error, :carddav_batch_outcome_uncertain}
    end
  end

  defp staged_bytes(effect), do: effect |> Mcp.Approvals.canonical_json() |> byte_size()

  defp revalidate_identity(identity, effect) do
    current_fingerprint = identity_fingerprint(identity)

    cond do
      identity.contact_uid != effect["contact_uid"] -> {:error, :contact_changed}
      identity.network != effect["network"] -> {:error, :identity_changed}
      current_fingerprint != effect["identity_state_sha256"] -> {:error, :identity_changed}
      true -> :ok
    end
  end

  defp identity_fingerprint(identity) do
    identity
    |> identity_fingerprint_fields()
    |> Mcp.Approvals.canonical_json()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp identity_fingerprint_fields(identity) do
    %{
      "status" => identity.status,
      "contact_uid" => identity.contact_uid,
      "network" => identity.network,
      "phone_e164" => identity.phone_e164,
      "username" => identity.username,
      "confirmed_at" => identity.confirmed_at,
      "confirmation_nonce" => identity.confirmation_nonce
    }
  end

  defp execute_prepared(_effect, [], false) do
    {:ok, %{"updated" => false, "already_present" => true, "addition_count" => 0}}
  end

  defp execute_prepared(effect, additions, true) do
    with href when is_binary(href) and href != "" <- effect["href"],
         etag when is_binary(etag) and etag != "" <- effect["etag"],
         vcard when is_binary(vcard) and vcard != "" <- effect["vcard"],
         {:ok, _provider_outcome} <- contacts_module().put_contact(href, etag, vcard) do
      {:ok,
       %{
         "updated" => true,
         "already_present" => false,
         "addition_count" => length(additions)
       }}
    else
      {:error, :drift} -> {:error, :drift}
      {:error, _reason} -> {:error, :carddav_update_failed}
      _invalid -> {:error, :missing_precondition}
    end
  end

  defp execute_prepared(_effect, _additions, _changed), do: {:error, :missing_precondition}

  defp contact_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> "Unnamed contact"
      trimmed -> String.slice(trimmed, 0, 160)
    end
  end

  defp contact_name(_name), do: "Unnamed contact"

  defp safe_prepare_error(reason) when is_atom(reason), do: reason
  defp safe_prepare_error(_reason), do: :carddav_prepare_failed

  defp contacts_module do
    Application.get_env(:mcp, :crm_contact_enrichment_contacts_module, Mcp.Contacts)
  end

  defp directory_module do
    Application.get_env(
      :mcp,
      :crm_contact_enrichment_directory_module,
      DirectorySnapshot
    )
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false
end
