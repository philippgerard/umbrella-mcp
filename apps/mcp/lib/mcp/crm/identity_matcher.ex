defmodule Mcp.Crm.IdentityMatcher do
  @moduledoc """
  Pure, conservative matching of provider identities to CardDAV contacts.

  Only exact, independently useful contact methods participate: an E.164
  phone, a service-qualified messaging username, or an email address. Display
  names are never evidence. A duplicate identifier or evidence pointing to
  different UIDs is ambiguous and produces no suggestion; suggestions still
  require explicit owner confirmation.

  `index/1` performs one bounded contact pass for bulk review. An identity is
  incomplete only when it supplies a usable evidence category for which at
  least one retained contact reports omitted source values. That category then
  cannot prove absence or uniqueness, while unrelated incomplete categories do
  not disable a safe exact suggestion.
  """

  @networks ~w(signal telegram whatsapp)

  @type result :: {:unique, map(), [String.t()]} | :ambiguous | :incomplete | :none
  @type index :: %{
          contacts_by_uid: %{optional(String.t()) => map()},
          phones: %{optional(String.t()) => MapSet.t(String.t())},
          emails: %{optional(String.t()) => MapSet.t(String.t())},
          usernames: %{optional({String.t(), String.t()}) => MapSet.t(String.t())},
          incomplete: %{phone: boolean(), email: boolean(), username: boolean()}
        }

  @spec suggest(map(), [map()]) :: result()
  def suggest(identity, contacts) when is_map(identity) and is_list(contacts) do
    suggest_indexed(identity, index(contacts))
  end

  @doc "Build an exact-evidence index in one pass over the retained contacts."
  @spec index([map()]) :: index()
  def index(contacts) when is_list(contacts) do
    Enum.reduce(contacts, empty_index(), &index_contact/2)
  end

  @doc "Match one identity against a previously built exact-evidence index."
  @spec suggest_indexed(map(), index()) :: result()
  def suggest_indexed(identity, index) when is_map(identity) and is_map(index) do
    case evidence(identity, index) do
      :conflicting_phone_hints ->
        :incomplete

      evidence ->
        match_evidence(evidence, index)
    end
  end

  defp match_evidence(evidence, index) do
    matched = Enum.reject(evidence, fn {_basis, uids, _incomplete?} -> MapSet.size(uids) == 0 end)

    matched_uids =
      matched
      |> Enum.flat_map(fn {_basis, set, _incomplete?} -> MapSet.to_list(set) end)
      |> MapSet.new()

    relevant_incomplete? =
      Enum.any?(evidence, fn {_basis, _uids, incomplete?} -> incomplete? end)

    cond do
      MapSet.size(matched_uids) > 1 ->
        :ambiguous

      relevant_incomplete? ->
        :incomplete

      true ->
        case MapSet.to_list(matched_uids) do
          [uid] ->
            case index.contacts_by_uid[uid] do
              nil ->
                :none

              contact ->
                {:unique, contact, for({basis, set, false} <- matched, uid in set, do: basis)}
            end

          [] ->
            :none

          _ ->
            :ambiguous
        end
    end
  end

  defp empty_index do
    %{
      contacts_by_uid: %{},
      phones: %{},
      emails: %{},
      usernames: %{},
      incomplete: %{phone: false, email: false, username: false}
    }
  end

  defp index_contact(contact, index) when is_map(contact) do
    if uid = valid_uid(contact["uid"]) do
      endpoints_incomplete? =
        contact["impps_incomplete"] == true or contact["social_profiles_incomplete"] == true

      index
      |> put_in([:contacts_by_uid, uid], contact)
      |> put_incomplete(
        :phone,
        contact["phones_incomplete"] == true or endpoints_incomplete?
      )
      |> put_incomplete(:email, contact["emails_incomplete"] == true)
      |> put_incomplete(:username, endpoints_incomplete?)
      |> put_values(:phones, contact["phones"], &normalize_e164/1, uid)
      |> put_values(:emails, contact["emails"], &normalize_email/1, uid)
      |> put_endpoints(contact["impps"], uid)
      |> put_endpoints(contact["social_profiles"], uid)
    else
      index
    end
  end

  defp index_contact(_contact, index), do: index

  defp put_incomplete(index, _category, false), do: index
  defp put_incomplete(index, category, true), do: put_in(index, [:incomplete, category], true)

  defp put_values(index, _field, values, _normalize, _uid) when not is_list(values), do: index

  defp put_values(index, field, values, normalize, uid) do
    Enum.reduce(values, index, fn value, index ->
      case normalize.(value) do
        nil -> index
        normalized -> update_in(index, [field, normalized], &MapSet.put(&1 || MapSet.new(), uid))
      end
    end)
  end

  defp put_endpoints(index, values, uid) when is_list(values) do
    Enum.reduce(values, index, fn
      endpoint, index when is_map(endpoint) ->
        case {normalize_service(endpoint["service"]), normalize_username(endpoint["username"])} do
          {service, username}
          when is_binary(service) and is_binary(username) and username != "" ->
            case normalize_e164(username) do
              phone when is_binary(phone) ->
                put_index_value(index, :phones, phone, uid)

              nil ->
                put_index_value(index, :usernames, {service, username}, uid)
            end

          _ ->
            index
        end

      _endpoint, index ->
        index
    end)
  end

  defp put_endpoints(index, _values, _uid), do: index

  defp evidence(identity, index) do
    service = normalize_service(identity["network"])
    explicit_phone = normalize_e164(identity["phone_e164"])

    username_phone =
      if service in ["signal", "telegram"], do: normalize_e164(identity["username"]), else: nil

    email = normalize_email(identity["email"])
    username = normalize_username(identity["username"])

    cond do
      present?(explicit_phone) and present?(username_phone) and explicit_phone != username_phone ->
        :conflicting_phone_hints

      present?(username_phone) ->
        [
          {"phone", lookup(index.phones, explicit_phone || username_phone),
           index.incomplete.phone},
          {"email", lookup(index.emails, email), present?(email) and index.incomplete.email}
        ]

      true ->
        [
          {"phone", lookup(index.phones, explicit_phone),
           present?(explicit_phone) and index.incomplete.phone},
          {"messaging username", lookup(index.usernames, username_key(service, username)),
           present?(service) and present?(username) and index.incomplete.username},
          {"email", lookup(index.emails, email), present?(email) and index.incomplete.email}
        ]
    end
  end

  defp put_index_value(index, field, key, uid) do
    update_in(index, [field, key], &MapSet.put(&1 || MapSet.new(), uid))
  end

  defp lookup(_values, nil), do: MapSet.new()
  defp lookup(values, key), do: Map.get(values, key, MapSet.new())

  defp username_key(service, username)
       when service in @networks and is_binary(username) and username != "",
       do: {service, username}

  defp username_key(_service, _username), do: nil

  defp valid_uid(value) when is_binary(value) do
    if value != "" and String.valid?(value) and byte_size(value) <= 512 and
         not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value),
       do: value
  end

  defp valid_uid(_value), do: nil

  defp present?(value), do: is_binary(value) and value != ""

  @doc "Normalize a phone only when it already carries an explicit country code."
  def normalize_e164(value) when is_binary(value) do
    if String.valid?(value) and not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) do
      normalized = value |> String.trim() |> String.replace(~r/[\p{Z}\p{Pd}().]/u, "")
      if Regex.match?(~r/\A\+[1-9][0-9]{7,14}\z/, normalized), do: normalized
    end
  end

  def normalize_e164(_value), do: nil

  defp normalize_email(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      email -> email
    end
  end

  defp normalize_email(_value), do: nil

  defp normalize_username(value) when is_binary(value) do
    case value |> String.trim() |> String.trim_leading("@") |> String.downcase() do
      "" -> nil
      username -> username
    end
  end

  defp normalize_username(_value), do: nil

  defp normalize_service(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "") do
      "whatsapp" -> "whatsapp"
      "signal" -> "signal"
      "telegram" -> "telegram"
      _ -> nil
    end
  end

  defp normalize_service(_value), do: nil
end
