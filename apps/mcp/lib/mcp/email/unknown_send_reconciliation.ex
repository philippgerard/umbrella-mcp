defmodule Mcp.Email.UnknownSendReconciliation do
  @moduledoc """
  Reconciles SMTP attempts whose transport outcome is indeterminate.

  An outstanding `Mcp.Email.SendClaim` is a permanent no-retry reservation for
  the original `client_request_id`. Reconciliation can close that reservation
  in exactly two ways:

    * exact Message-ID evidence in the owner-configured Sent mailbox records a
      successful send automatically; or
    * an owner-approved Console action records either `delivered` or
      `not_delivered`.

  Neither path replays SMTP. Both atomically insert the terminal send-ledger row
  and delete the claim under an immediate Email-repository transaction.
  """

  import Ecto.Query

  alias Mcp.Email.{SendClaim, SentMessage}
  alias Mcp.Repos.Email, as: Repo

  @tool "console.reconcile_email_send"
  @evidence_checker_env :email_sent_evidence_checker
  @in_flight "in_flight"
  @max_message_id_bytes 998
  @max_unknown_sends 100
  @outcome_unknown "outcome_unknown"

  @doc """
  List privacy-safe metadata for outstanding indeterminate sends.

  The message body, To/Cc breakdown, and pinned From address are intentionally
  absent. The recipient union is decoded only for the owner-facing review.
  """
  def list_unknown_sends do
    _ = recover_abandoned_in_flight(limit: @max_unknown_sends)

    from(c in SendClaim,
      where: c.state == @outcome_unknown,
      order_by: [desc: c.claimed_at, asc: c.client_request_id],
      limit: @max_unknown_sends
    )
    |> Repo.all()
    |> Enum.map(fn claim ->
      %{
        client_request_id: claim.client_request_id,
        subject: claim.subject,
        recipients: decode_list_or_empty(claim.recipients_json),
        message_id: claim.message_id,
        claimed_at: claim.claimed_at
      }
    end)
  end

  @doc "Total outstanding indeterminate sends, including rows beyond the display limit."
  def unknown_send_count do
    _ = recover_abandoned_in_flight(limit: @max_unknown_sends)

    from(c in SendClaim, where: c.state == @outcome_unknown)
    |> Repo.aggregate(:count, :client_request_id)
  end

  @doc """
  Check one outstanding claim against exact Message-ID evidence in the
  configured Sent mailbox.

  IMAP SEARCH is only a candidate lookup: its substring semantics are never
  trusted as delivery evidence. At least one fetched `Message-ID` header must
  match the staged ID exactly before the local ledger changes.
  """
  def check_unknown_send(client_request_id) when is_binary(client_request_id) do
    case reconciliation_claim(client_request_id) do
      {:ok, claim} ->
        with {:ok, _snapshot} <- claim_snapshot(claim),
             {:ok, mailbox} <- sent_mailbox(),
             {:ok, criteria} <- message_id_search_criteria(claim.message_id),
             {:ok, messages} <- check_evidence(mailbox, criteria) do
          if exact_message_id_evidence?(messages, claim.message_id) do
            resolve_from_evidence(claim)
          else
            {:ok, :not_found}
          end
        end

      {:error, :not_found} ->
        if sent_ledger_entry?(client_request_id),
          do: {:ok, :resolved},
          else: {:error, :not_found}

      {:error, _reason} = error ->
        error
    end
  end

  def check_unknown_send(_client_request_id), do: {:error, :invalid_client_request_id}

  @doc false
  def mark_outcome_unknown(%SendClaim{} = observed) do
    case Repo.transaction(
           fn ->
             case Repo.get(SendClaim, observed.client_request_id) do
               %SendClaim{state: @in_flight} = current ->
                 if same_claim?(current, observed) do
                   current
                   |> Ecto.Changeset.change(state: @outcome_unknown)
                   |> Repo.update!()
                 else
                   Repo.rollback(:drift)
                 end

               _other ->
                 Repo.rollback(:drift)
             end
           end,
           mode: :immediate
         ) do
      {:ok, %SendClaim{} = claim} ->
        broadcast_update()
        {:ok, claim}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def mark_outcome_unknown(_claim), do: {:error, :invalid_claim}

  @doc false
  def recover_abandoned_send(client_request_id) when is_binary(client_request_id) do
    case Repo.get(SendClaim, client_request_id) do
      %SendClaim{state: @in_flight} = claim -> promote_if_abandoned(claim)
      %SendClaim{state: @outcome_unknown} = claim -> {:ok, claim}
      %SendClaim{} -> {:error, :malformed_claim}
      nil -> {:error, :not_found}
    end
  end

  def recover_abandoned_send(_client_request_id), do: {:error, :invalid_client_request_id}

  @doc """
  Convert claims whose exact attempting process is no longer alive into
  reviewable unknown outcomes.

  Runtime reads use a bounded batch. The synchronous boot barrier passes
  `limit: :infinity`; after a BEAM restart every owner is dead, while an
  application-only restart still preserves any live one-shot attempt.
  """
  def recover_abandoned_in_flight(opts \\ []) do
    claims =
      SendClaim
      |> where([c], c.state == @in_flight)
      |> order_by([c], asc: c.claimed_at, asc: c.client_request_id)
      |> recovery_limit(Keyword.get(opts, :limit, @max_unknown_sends))
      |> Repo.all()

    Enum.reduce_while(claims, {:ok, 0}, fn claim, {:ok, count} ->
      case promote_if_abandoned(claim) do
        {:ok, %SendClaim{state: @outcome_unknown}} -> {:cont, {:ok, count + 1}}
        {:error, reason} when reason in [:send_in_flight, :drift] -> {:cont, {:ok, count}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  rescue
    exception -> {:error, {:exception, exception}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Snapshot an outstanding claim into the canonical, content-bound effect staged
  as `console.reconcile_email_send`.
  """
  def prepare_unknown_send_resolution(client_request_id, resolution, created_by)
      when is_binary(client_request_id) do
    with {:ok, resolution} <- normalize_resolution(resolution),
         :ok <- validate_created_by(created_by),
         {:ok, claim} <- reconciliation_claim(client_request_id),
         {:ok, snapshot} <- claim_snapshot(claim) do
      {:ok,
       %{
         "client_request_id" => claim.client_request_id,
         "resolution" => resolution,
         "expected" => snapshot,
         "created_by" => created_by
       }}
    end
  end

  def prepare_unknown_send_resolution(_client_request_id, _resolution, _created_by),
    do: {:error, :invalid_client_request_id}

  @doc false
  def execute_resolution(effect) when is_map(effect) do
    with {:ok, resolution} <- normalize_resolution(effect["resolution"]),
         :ok <- validate_effect_precondition(effect),
         {:ok, outcome} <- resolve_manual(effect, resolution) do
      broadcast_update()
      audit_resolution(effect["created_by"], resolution, effect["client_request_id"])
      {:ok, outcome}
    end
  end

  def execute_resolution(_effect), do: {:error, :missing_precondition}

  @doc false
  def message_id_search_criteria(message_id) do
    with {:ok, message_id} <- validate_message_id(message_id) do
      escaped =
        message_id
        |> String.replace("\\", "\\\\")
        |> String.replace("\"", "\\\"")

      {:ok, ~s(HEADER Message-ID "#{escaped}")}
    end
  end

  @doc false
  def tool, do: @tool

  defp resolve_from_evidence(%SendClaim{} = observed) do
    case Repo.transaction(
           fn ->
             case Repo.get(SendClaim, observed.client_request_id) do
               %SendClaim{state: @outcome_unknown} = current ->
                 if same_claim?(current, observed) do
                   _row =
                     insert_terminal!(
                       current,
                       "sent",
                       smtp_response: "verified in configured Sent mailbox"
                     )

                   Repo.delete!(current)
                   :resolved
                 else
                   Repo.rollback(:drift)
                 end

               nil ->
                 if sent_ledger_entry?(observed.client_request_id),
                   do: :already_resolved,
                   else: Repo.rollback(:drift)
             end
           end,
           mode: :immediate
         ) do
      {:ok, :resolved} ->
        broadcast_update()

        Mcp.Approvals.console_audit(
          "console",
          "email_send_reconcile_sent_evidence",
          audit_target(observed.client_request_id)
        )

        {:ok, :resolved}

      {:ok, :already_resolved} ->
        {:ok, :resolved}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_manual(effect, resolution) do
    case Repo.transaction(
           fn ->
             case Repo.get(SendClaim, effect["client_request_id"]) do
               %SendClaim{state: @outcome_unknown} = claim ->
                 if claim_matches_effect?(claim, effect) do
                   {status, opts} = manual_terminal(resolution)
                   row = insert_terminal!(claim, status, opts)
                   Repo.delete!(claim)

                   %{
                     "client_request_id" => row.client_request_id,
                     "message_id" => row.message_id,
                     "resolution" => resolution,
                     "status" => row.status
                   }
                 else
                   Repo.rollback(:drift)
                 end

               _other ->
                 Repo.rollback(:drift)
             end
           end,
           mode: :immediate
         ) do
      {:ok, outcome} -> {:ok, outcome}
      {:error, reason} -> {:error, reason}
    end
  end

  defp manual_terminal("delivered") do
    {"sent", [smtp_response: "owner confirmed delivery after indeterminate SMTP outcome"]}
  end

  defp manual_terminal("not_delivered") do
    {"failed", [error: "owner confirmed non-delivery after indeterminate SMTP outcome"]}
  end

  defp insert_terminal!(claim, status, opts) do
    Repo.insert!(%SentMessage{
      client_request_id: claim.client_request_id,
      connection_id: claim.connection_id,
      from_addr: claim.from_addr,
      to_json: claim.to_json,
      cc_json: claim.cc_json,
      recipients_json: claim.recipients_json,
      subject: claim.subject,
      message_id: claim.message_id,
      status: status,
      smtp_response: opts[:smtp_response],
      error: opts[:error],
      sent_at: claim.claimed_at
    })
  end

  defp claim_snapshot(%SendClaim{} = claim) do
    with :ok <- validate_claim_scalar_fields(claim),
         {:ok, to} <- decode_string_list(claim.to_json),
         {:ok, cc} <- decode_string_list(claim.cc_json),
         {:ok, recipients} <- decode_string_list(claim.recipients_json),
         {:ok, message_id} <- validate_message_id(claim.message_id) do
      {:ok,
       %{
         "connection_id" => claim.connection_id,
         "from" => claim.from_addr,
         "to" => to,
         "cc" => cc,
         "recipients" => recipients,
         "subject" => claim.subject,
         "message_id" => message_id,
         "claimed_at" => claim.claimed_at
       }}
    end
  end

  defp validate_claim_scalar_fields(%SendClaim{} = claim) do
    cond do
      not is_binary(claim.client_request_id) or claim.client_request_id == "" ->
        {:error, :malformed_claim}

      byte_size(claim.client_request_id) > 128 ->
        {:error, :malformed_claim}

      not (is_nil(claim.connection_id) or is_binary(claim.connection_id)) ->
        {:error, :malformed_claim}

      not is_binary(claim.attempt_owner) ->
        {:error, :malformed_claim}

      not is_binary(claim.from_addr) or claim.from_addr == "" ->
        {:error, :malformed_claim}

      not (is_nil(claim.subject) or is_binary(claim.subject)) ->
        {:error, :malformed_claim}

      not is_integer(claim.claimed_at) ->
        {:error, :malformed_claim}

      true ->
        :ok
    end
  end

  defp validate_effect_precondition(effect) do
    required = ["client_request_id", "expected", "resolution", "created_by"]
    expected_keys = ~w(connection_id from to cc recipients subject message_id claimed_at)
    expected = effect["expected"]

    cond do
      MapSet.new(Map.keys(effect)) != MapSet.new(required) ->
        {:error, :missing_precondition}

      not is_binary(effect["client_request_id"]) or effect["client_request_id"] == "" ->
        {:error, :missing_precondition}

      byte_size(effect["client_request_id"]) > 128 ->
        {:error, :missing_precondition}

      not is_map(expected) ->
        {:error, :missing_precondition}

      MapSet.new(Map.keys(expected)) != MapSet.new(expected_keys) ->
        {:error, :missing_precondition}

      not (is_nil(expected["connection_id"]) or is_binary(expected["connection_id"])) ->
        {:error, :missing_precondition}

      not is_binary(expected["from"]) or expected["from"] == "" ->
        {:error, :missing_precondition}

      not string_list?(expected["to"]) or not string_list?(expected["cc"]) or
          not string_list?(expected["recipients"]) ->
        {:error, :missing_precondition}

      not (is_nil(expected["subject"]) or is_binary(expected["subject"])) ->
        {:error, :missing_precondition}

      not is_integer(expected["claimed_at"]) ->
        {:error, :missing_precondition}

      not is_binary(effect["created_by"]) or effect["created_by"] == "" ->
        {:error, :missing_precondition}

      true ->
        case validate_message_id(expected["message_id"]) do
          {:ok, _message_id} -> :ok
          {:error, _reason} -> {:error, :missing_precondition}
        end
    end
  end

  defp claim_matches_effect?(claim, effect) do
    case claim_snapshot(claim) do
      {:ok, snapshot} ->
        effect["client_request_id"] == claim.client_request_id and effect["expected"] == snapshot

      {:error, _reason} ->
        false
    end
  end

  defp reconciliation_claim(client_request_id) do
    case Repo.get(SendClaim, client_request_id) do
      %SendClaim{state: @outcome_unknown} = claim -> {:ok, claim}
      %SendClaim{state: @in_flight} = claim -> promote_if_abandoned(claim)
      %SendClaim{} -> {:error, :malformed_claim}
      nil -> {:error, :not_found}
    end
  end

  defp promote_if_abandoned(%SendClaim{} = observed) do
    case Repo.transaction(
           fn ->
             case Repo.get(SendClaim, observed.client_request_id) do
               %SendClaim{state: @in_flight} = current ->
                 cond do
                   not same_attempt?(current, observed) ->
                     Repo.rollback(:drift)

                   attempt_owner_alive?(current.attempt_owner) ->
                     Repo.rollback(:send_in_flight)

                   true ->
                     claim =
                       current
                       |> Ecto.Changeset.change(state: @outcome_unknown)
                       |> Repo.update!()

                     {:promoted, claim}
                 end

               %SendClaim{state: @outcome_unknown} = current ->
                 if same_attempt?(current, observed),
                   do: {:existing, current},
                   else: Repo.rollback(:drift)

               _other ->
                 Repo.rollback(:drift)
             end
           end,
           mode: :immediate
         ) do
      {:ok, {:promoted, %SendClaim{} = claim}} ->
        broadcast_update()
        {:ok, claim}

      {:ok, {:existing, %SendClaim{} = claim}} ->
        {:ok, claim}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp broadcast_update, do: Mcp.DataSources.Events.broadcast_email_delivery()

  defp attempt_owner_alive?(encoded_owner) when is_binary(encoded_owner) do
    owner = :erlang.binary_to_term(encoded_owner, [:safe])
    is_pid(owner) and node(owner) == node() and Process.alive?(owner)
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  defp attempt_owner_alive?(_encoded_owner), do: false

  defp recovery_limit(query, :infinity), do: query

  defp recovery_limit(query, limit) when is_integer(limit) and limit > 0,
    do: from(c in query, limit: ^limit)

  defp recovery_limit(query, _invalid_limit),
    do: from(c in query, limit: @max_unknown_sends)

  defp same_claim?(left, right) do
    left.state == right.state and same_attempt?(left, right)
  end

  defp same_attempt?(left, right) do
    left.client_request_id == right.client_request_id and
      left.attempt_owner == right.attempt_owner and
      left.connection_id == right.connection_id and
      left.from_addr == right.from_addr and
      left.to_json == right.to_json and
      left.cc_json == right.cc_json and
      left.recipients_json == right.recipients_json and
      left.subject == right.subject and
      left.message_id == right.message_id and
      left.claimed_at == right.claimed_at
  end

  defp sent_ledger_entry?(client_request_id) do
    Repo.exists?(
      from(s in SentMessage,
        where: s.client_request_id == ^client_request_id and s.status == "sent"
      )
    )
  end

  defp exact_message_id_evidence?(messages, message_id) when is_list(messages) do
    Enum.any?(messages, fn
      %{"headers" => %{"message-id" => candidate}} when is_binary(candidate) ->
        String.trim(candidate) == message_id

      _ ->
        false
    end)
  end

  defp check_evidence(mailbox, criteria) do
    checker =
      Application.get_env(:mcp, @evidence_checker_env, &default_evidence_checker/2)

    if is_function(checker, 2) do
      try do
        case checker.(mailbox, criteria) do
          {:ok, messages} when is_list(messages) -> {:ok, messages}
          {:error, _reason} = error -> error
          _other -> {:error, :malformed_sent_evidence_response}
        end
      rescue
        _exception -> {:error, :sent_evidence_check_failed}
      catch
        _kind, _reason -> {:error, :sent_evidence_check_failed}
      end
    else
      {:error, :sent_evidence_check_failed}
    end
  end

  defp default_evidence_checker(mailbox, criteria),
    do: Mcp.Email.sent_message_headers(mailbox, criteria)

  defp sent_mailbox do
    case Application.get_env(:mcp, :email_sent_mailbox) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, :sent_mailbox_not_configured}
          mailbox -> {:ok, mailbox}
        end

      _other ->
        {:error, :sent_mailbox_not_configured}
    end
  end

  defp validate_message_id(message_id) when is_binary(message_id) do
    valid? =
      byte_size(message_id) in 3..@max_message_id_bytes and
        Regex.match?(~r/\A<[^<>\x00-\x20\x7F"\\]+@[^<>\x00-\x20\x7F"\\]+>\z/u, message_id)

    if valid?, do: {:ok, message_id}, else: {:error, :malformed_message_id}
  end

  defp validate_message_id(_message_id), do: {:error, :malformed_message_id}

  defp normalize_resolution(resolution) when resolution in [:delivered, "delivered"],
    do: {:ok, "delivered"}

  defp normalize_resolution(resolution)
       when resolution in [:not_delivered, "not_delivered"],
       do: {:ok, "not_delivered"}

  defp normalize_resolution(_resolution), do: {:error, :invalid_resolution}

  defp validate_created_by(created_by)
       when is_binary(created_by) and byte_size(created_by) in 1..200 do
    if String.contains?(created_by, ["\r", "\n", <<0>>]),
      do: {:error, :invalid_created_by},
      else: :ok
  end

  defp validate_created_by(_created_by), do: {:error, :invalid_created_by}

  defp decode_string_list(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) ->
        if string_list?(list), do: {:ok, list}, else: {:error, :malformed_claim}

      _other ->
        {:error, :malformed_claim}
    end
  end

  defp decode_string_list(_json), do: {:error, :malformed_claim}

  defp decode_list_or_empty(json) do
    case decode_string_list(json) do
      {:ok, list} -> list
      {:error, _reason} -> []
    end
  end

  defp string_list?(value),
    do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp audit_resolution(actor, resolution, client_request_id) do
    Mcp.Approvals.console_audit(
      actor,
      "email_send_reconcile_#{resolution}",
      audit_target(client_request_id)
    )
  end

  defp audit_target(client_request_id), do: String.slice(client_request_id, 0, 128)
end
