defmodule Mcp.Contacts.Vcard do
  @moduledoc """
  Tolerant vCard 3.0/4.0 parser for the fields the contacts context exposes:
  FN, N, EMAIL (multiple), TEL (multiple), IMPP, SOCIALPROFILE (including
  Apple's grouped/X- dialect), ORG, NOTE, UID, and BDAY. Unknown properties
  (PHOTO, ADR, …) are ignored gracefully — a card that parses at all yields a
  contact map, never a crash.

  Handles RFC 6350 §3.2 line unfolding (CRLF or bare LF followed by a single
  space/tab continues the line), `item1.`-style group prefixes, parameter
  lists (`EMAIL;TYPE=work:`), and value unescaping (`\\n`, `\\,`, `\\;`, `\\\\`).

  BDAY supports the vCard 3.0/4.0 date forms: `YYYY-MM-DD`, `YYYYMMDD`, and
  the year-less `--MMDD` / `--MM-DD`; a trailing time part (`T…`) is dropped.

  `patch/2` is the write-side complement: a SURGICAL line-level editor that
  replaces only the targeted properties and re-emits every other LOGICAL line
  byte-identical — the data-fidelity guarantee the approval-gated
  `contacts.update_contact` relies on (PHOTO, ADR, CATEGORIES, and X-* custom
  properties survive an update untouched). Physical folding is normalized on
  emit (RFC 6350 §3.2, 75-octet lines).
  """

  @doc """
  Parse a payload of one or more vCards into a list of string-keyed contact
  maps: `fn`, `given_name`, `family_name`, `emails`, `phones`, `impps`,
  `social_profiles`, `org`, `note`, `uid`, `bday` (raw value). Missing fields
  are nil (lists default to []).
  """
  def parse(text) when is_binary(text) do
    text
    |> unfold()
    |> split_cards()
    |> Enum.map(&parse_card/1)
  end

  @doc "Unfold + split a raw payload into logical lines (folded lines rejoined)."
  def unfold(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.replace(~r/\n[ \t]/, "")
    |> String.split("\n", trim: true)
  end

  # Group lines into BEGIN:VCARD .. END:VCARD blocks; stray lines outside a
  # card (or an unterminated card) are dropped.
  defp split_cards(lines) do
    {cards, _cur, _in_card?} =
      Enum.reduce(lines, {[], [], false}, fn line, {cards, cur, in_card?} ->
        case line |> String.trim() |> String.upcase() do
          "BEGIN:VCARD" -> {cards, [], true}
          "END:VCARD" when in_card? -> {[Enum.reverse(cur) | cards], [], false}
          _ when in_card? -> {cards, [line | cur], in_card?}
          _ -> {cards, cur, in_card?}
        end
      end)

    Enum.reverse(cards)
  end

  defp parse_card(lines) do
    empty = %{
      "fn" => nil,
      "given_name" => nil,
      "family_name" => nil,
      "emails" => [],
      "phones" => [],
      "impps" => [],
      "social_profiles" => [],
      "org" => nil,
      "note" => nil,
      "uid" => nil,
      "bday" => nil
    }

    properties = Enum.map(lines, &parse_property_details/1) |> Enum.reject(&is_nil/1)

    group_labels =
      Map.new(properties, fn
        %{group: group, name: "X-ABLABEL", value: value} when is_binary(group) ->
          {group, value |> unescape() |> clean_apple_label()}

        _ ->
          {nil, nil}
      end)
      |> Map.delete(nil)

    properties
    |> Enum.reduce(empty, &put_parsed_property(&2, &1, group_labels))
    |> Map.update!("emails", &Enum.reverse/1)
    |> Map.update!("phones", &Enum.reverse/1)
    |> Map.update!("impps", &Enum.reverse/1)
    |> Map.update!("social_profiles", &Enum.reverse/1)
  end

  @doc """
  Split one logical line into `{NAME, params, raw_value}` (group prefix
  stripped, name upcased) or nil for a line without a `:`.
  """
  def parse_property(line) do
    case parse_property_details(line) do
      %{name: name, params: params, value: value} -> {name, params, value}
      nil -> nil
    end
  end

  defp parse_property_details(line) do
    case split_at_value_colon(line) do
      {lhs, value} ->
        [raw_name | params] = String.split(lhs, ";")

        {group, name} =
          case String.split(raw_name, ".", parts: 2) do
            [name] -> {nil, name}
            [group, name] -> {String.trim(group), name}
          end

        name = name |> String.upcase() |> String.trim()

        if name == "" do
          nil
        else
          %{group: group, name: name, params: params, value: value}
        end

      nil ->
        nil
    end
  end

  defp put_parsed_property(acc, %{name: "IMPP"} = property, group_labels) do
    case messaging_endpoint(property, group_labels, :impp) do
      nil -> acc
      endpoint -> Map.update!(acc, "impps", &[endpoint | &1])
    end
  end

  defp put_parsed_property(
         acc,
         %{name: name} = property,
         group_labels
       )
       when name in ["SOCIALPROFILE", "X-SOCIALPROFILE"] do
    case messaging_endpoint(property, group_labels, :social_profile) do
      nil -> acc
      endpoint -> Map.update!(acc, "social_profiles", &[endpoint | &1])
    end
  end

  defp put_parsed_property(acc, %{name: name, value: value}, _group_labels),
    do: put_property(acc, name, value)

  defp messaging_endpoint(property, group_labels, kind) do
    params = parameter_map(property.params)
    value = property.value |> unescape() |> String.trim()
    value_type = params["VALUE"] && String.downcase(params["VALUE"])

    service =
      params["SERVICE-TYPE"] || params["X-SERVICE-TYPE"] || group_labels[property.group] ||
        params["TYPE"]

    username =
      params["USERNAME"] || params["X-USER"] ||
        inferred_username(kind, value_type, value)

    if value == "" and blank?(username) do
      nil
    else
      %{
        "service" => nilify(service && String.trim(service)),
        "username" => nilify(username && String.trim(username)),
        "uri" => if(kind == :impp or value_type != "text", do: nilify(value), else: nil),
        "user_id" => nilify(params["X-USERID"] && String.trim(params["X-USERID"]))
      }
      |> Enum.reject(fn {_key, item} -> is_nil(item) end)
      |> Map.new()
    end
  end

  defp parameter_map(params) do
    Enum.reduce(params, %{}, fn raw, acc ->
      case String.split(raw, "=", parts: 2) do
        [key, value] ->
          key = key |> String.trim() |> String.upcase()

          value =
            value |> String.trim() |> String.trim_leading("\"") |> String.trim_trailing("\"")

          Map.put_new(acc, key, value)

        _ ->
          acc
      end
    end)
  end

  defp inferred_username(_kind, _value_type, "x-apple:" <> username), do: username
  defp inferred_username(:social_profile, "text", value), do: value

  defp inferred_username(_kind, _value_type, value) do
    case URI.parse(value) do
      %URI{host: host, path: "/" <> path} when host in ["t.me", "www.t.me"] and path != "" ->
        path |> String.split("/", parts: 2) |> hd()

      _ ->
        nil
    end
  end

  defp clean_apple_label("_$!<" <> rest) do
    String.replace_suffix(rest, ">!$_", "")
  end

  defp clean_apple_label(value), do: String.trim(value)

  defp blank?(value), do: value in [nil, ""]

  # The value starts at the first ':' OUTSIDE double quotes — a quoted
  # parameter value may itself contain a colon (RFC 6350, e.g.
  # EMAIL;LABEL="work:main":a@b.example). Byte-wise scan is UTF-8-safe here
  # because only ASCII '"' and ':' are compared and bytes are kept verbatim.
  defp split_at_value_colon(line), do: value_colon(line, [], false)

  defp value_colon(<<?:, rest::binary>>, acc, false),
    do: {acc |> Enum.reverse() |> :erlang.list_to_binary(), rest}

  defp value_colon(<<?", rest::binary>>, acc, in_quotes),
    do: value_colon(rest, [?" | acc], not in_quotes)

  defp value_colon(<<c, rest::binary>>, acc, in_quotes),
    do: value_colon(rest, [c | acc], in_quotes)

  defp value_colon(<<>>, _acc, _in_quotes), do: nil

  defp put_property(acc, "FN", v), do: Map.put(acc, "fn", acc["fn"] || nilify(unescape(v)))

  defp put_property(acc, "N", v) do
    # family;given;additional;prefix;suffix — split on UNESCAPED semicolons
    # only (an escaped \; stays inside its component), then unescape each part.
    parts = v |> split_components() |> Enum.map(&(&1 |> unescape() |> nilify()))

    acc
    |> Map.put("family_name", acc["family_name"] || Enum.at(parts, 0))
    |> Map.put("given_name", acc["given_name"] || Enum.at(parts, 1))
  end

  defp put_property(acc, "EMAIL", v) do
    case nilify(unescape(v)) do
      nil -> acc
      email -> Map.update!(acc, "emails", &[email | &1])
    end
  end

  defp put_property(acc, "TEL", v) do
    tel = v |> unescape() |> strip_tel_uri() |> nilify()
    if tel, do: Map.update!(acc, "phones", &[tel | &1]), else: acc
  end

  defp put_property(acc, "ORG", v) do
    org =
      v
      |> split_components()
      |> Enum.map(&unescape/1)
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.join(", ")
      |> nilify()

    Map.put(acc, "org", acc["org"] || org)
  end

  defp put_property(acc, "NOTE", v), do: Map.put(acc, "note", acc["note"] || nilify(unescape(v)))
  defp put_property(acc, "UID", v), do: Map.put(acc, "uid", acc["uid"] || nilify(String.trim(v)))

  defp put_property(acc, "BDAY", v),
    do: Map.put(acc, "bday", acc["bday"] || nilify(String.trim(v)))

  defp put_property(acc, _unknown, _v), do: acc

  # Split a compound value (N, ORG) on unescaped semicolons only, via a linear
  # escape-aware scan: a backslash consumes the NEXT character as escaped, so
  # "\;" keeps its semicolon inside the component while "\\;" — an escaped
  # backslash followed by a real delimiter — splits (a regex lookbehind gets
  # that case wrong). Byte-wise is UTF-8-safe here: only the ASCII bytes '\\'
  # and ';' are compared and every byte is kept verbatim. The caller unescapes
  # each part afterwards.
  defp split_components(v), do: split_components(v, <<>>, [])

  defp split_components(<<>>, cur, acc), do: Enum.reverse([cur | acc])

  defp split_components(<<?\\, c, rest::binary>>, cur, acc),
    do: split_components(rest, <<cur::binary, ?\\, c>>, acc)

  # a trailing lone backslash escapes nothing — keep it verbatim
  defp split_components(<<?\\>>, cur, acc), do: Enum.reverse([<<cur::binary, ?\\>> | acc])

  defp split_components(<<?;, rest::binary>>, cur, acc),
    do: split_components(rest, <<>>, [cur | acc])

  defp split_components(<<c, rest::binary>>, cur, acc),
    do: split_components(rest, <<cur::binary, c>>, acc)

  @doc ~S|Undo vCard value escaping: \n → newline, \, \; \\ → the literal char.|
  def unescape(v) do
    Regex.replace(~r/\\(.)/, v, fn _, c ->
      case c do
        "n" -> "\n"
        "N" -> "\n"
        other -> other
      end
    end)
  end

  @doc """
  Parse a BDAY value into `{:ok, %{year: y | nil, month: m, day: d}}` or
  `:error`. Accepts `YYYY-MM-DD`, `YYYYMMDD`, and the year-less `--MMDD` /
  `--MM-DD` (vCard 4.0 truncated form); a `T…` time suffix is ignored.
  """
  def parse_bday(nil), do: :error

  def parse_bday(s) when is_binary(s) do
    date = s |> String.trim() |> String.split("T") |> hd()

    result =
      cond do
        m = Regex.run(~r/^--(\d{2})-?(\d{2})$/, date) ->
          [_, mm, dd] = m
          {nil, mm, dd}

        m = Regex.run(~r/^(\d{4})-(\d{2})-(\d{2})$/, date) ->
          [_, yy, mm, dd] = m
          {yy, mm, dd}

        m = Regex.run(~r/^(\d{4})(\d{2})(\d{2})$/, date) ->
          [_, yy, mm, dd] = m
          {yy, mm, dd}

        true ->
          nil
      end

    with {year, mm, dd} <- result,
         month = String.to_integer(mm),
         day = String.to_integer(dd),
         true <- month in 1..12 and day in 1..31 do
      {:ok, %{year: year && String.to_integer(year), month: month, day: day}}
    else
      _ -> :error
    end
  end

  def parse_bday(_), do: :error

  # ── surgical patching (the write path) ────────────────────────────────────────

  # The properties the patcher may rewrite; everything else is untouchable.
  @scalar_props %{name: "FN", org: "ORG", note: "NOTE", birthday: "BDAY"}
  @list_props %{emails: "EMAIL", phones: "TEL"}

  @doc """
  Surgically patch a RAW vCard at the logical-line level. `changes` is an
  atom-keyed map of only the fields to modify:

    * `:name` (FN), `:org`, `:note`, `:birthday` (BDAY) — single-valued; the
      property line is rewritten (an empty string removes it).
    * `:given_name` / `:family_name` — rewritten INSIDE the structured N line,
      preserving the additional-names/prefix/suffix components verbatim.
    * `:emails` / `:phones` — the provided list replaces ALL existing
      EMAIL / TEL lines (an empty list clears them).

  Omitted keys leave their lines byte-identical; every unmodeled property
  (PHOTO, ADR, CATEGORIES, X-*, …) is left untouched — an update must never
  lose data the context doesn't model. Values are vCard-escaped on write
  (backslash, semicolon, comma, newline).

  The fidelity contract is at the LOGICAL-line level: the bytes of every
  untouched logical line are preserved exactly, while PHYSICAL folding is
  normalized on emit — a logical line longer than 75 octets is re-folded per
  RFC 6350 §3.2 (CRLF + a single space, never splitting a UTF-8 sequence), so
  the physical layout may differ from the input even though `unfold/1`
  round-trips the logical lines byte-identical. Emits CRLF line endings.
  Returns `{:ok, patched}` | `{:error, msg}`.
  """
  def patch(raw, changes) when is_binary(raw) and is_map(changes) do
    lines = unfold(raw)

    if Enum.any?(lines, &(&1 |> String.trim() |> String.upcase() == "BEGIN:VCARD")) do
      patched =
        lines
        |> patch_structured_name(changes)
        |> patch_scalars(changes)
        |> patch_lists(changes)
        |> Enum.map(&fold/1)
        |> Enum.join("\r\n")

      {:ok, patched <> "\r\n"}
    else
      {:error, "not a vCard (missing BEGIN:VCARD)"}
    end
  end

  @doc ~S|vCard value escaping for writes: `\` `;` `,` and newline.|
  def escape(v) do
    v
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace(";", "\\;")
    |> String.replace(",", "\\,")
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.replace("\n", "\\n")
  end

  @messaging_networks %{
    "signal" => "Signal",
    "telegram" => "Telegram",
    "whatsapp" => "WhatsApp"
  }

  @doc """
  Add the portable parts of a closed-set messaging identity to one raw vCard.

  The operation is additive only. A phone-backed identity emits one
  Apple-compatible grouped `IMPP` + `X-ABLabel`; it never repeats that phone as
  a service-labelled `TEL`. A distinct username plus an otherwise absent E.164
  phone emits the username IMPP and a grouped TEL. Existing properties are
  never replaced. Exact service-qualified endpoint and normalized-phone
  duplicates are omitted.

  `identity` accepts string or atom keys `network`, `phone_e164`, and
  `username`. WhatsApp requires an E.164 phone. Signal and Telegram prefer a
  real username and fall back to the phone for their IMPP handle. A username
  that strictly canonicalizes to the same E.164 phone collapses to the
  phone-backed form; two conflicting E.164 hints fail closed for Signal and
  Telegram. The return map is atom-keyed for this module's internal write
  composition:
  `{:ok, %{vcard: binary, network: binary, additions: [map], changed: boolean}}`.
  A no-op returns the original `raw` bytes exactly.
  """
  def add_messaging_identity(raw, identity) when is_binary(raw) and is_map(identity) do
    with true <- String.valid?(raw) || {:error, "vCard is not valid UTF-8"},
         {:ok, normalized} <- normalize_messaging_identity(identity),
         {:ok, lines, card} <- single_card(raw) do
      impp_missing? = not messaging_endpoint_present?(card, lines, normalized)

      tel_missing? =
        normalized.handle_kind == :username and normalized.phone != nil and
          not phone_represented?(card, lines, normalized)

      specs =
        []
        |> maybe_add_impp(impp_missing?, normalized)
        |> maybe_add_phone(tel_missing?, normalized)

      if specs == [] do
        {:ok, %{vcard: raw, network: normalized.network, additions: [], changed: false}}
      else
        {new_lines, additions} = append_grouped_properties(lines, specs)

        vcard =
          new_lines
          |> Enum.map(&fold/1)
          |> Enum.join("\r\n")
          |> Kernel.<>("\r\n")

        {:ok,
         %{
           vcard: vcard,
           network: normalized.network,
           additions: additions,
           changed: true
         }}
      end
    else
      {:error, _message} = error -> error
      false -> {:error, "vCard is not valid UTF-8"}
    end
  end

  def add_messaging_identity(_raw, _identity),
    do: {:error, "vCard and messaging identity must be valid values"}

  defp normalize_messaging_identity(identity) do
    with {:ok, network, service} <- normalize_network(identity_value(identity, :network)),
         {:ok, phone} <- normalize_optional_phone(identity_value(identity, :phone_e164)),
         {:ok, username} <- normalize_optional_username(identity_value(identity, :username)),
         {:ok, handle, handle_kind} <- messaging_handle(network, username, phone) do
      {:ok,
       %{
         network: network,
         service: service,
         phone: phone,
         username: username,
         handle: handle,
         handle_kind: handle_kind
       }}
    end
  end

  defp identity_value(identity, key) do
    case Map.fetch(identity, key) do
      {:ok, value} -> value
      :error -> Map.get(identity, Atom.to_string(key))
    end
  end

  defp normalize_network(value) when is_atom(value), do: normalize_network(Atom.to_string(value))

  defp normalize_network(value) when is_binary(value) do
    network = value |> String.trim() |> String.downcase()

    case @messaging_networks do
      %{^network => service} -> {:ok, network, service}
      _ -> {:error, "unsupported messaging network"}
    end
  end

  defp normalize_network(_value), do: {:error, "unsupported messaging network"}

  defp normalize_optional_phone(value) when value in [nil, ""], do: {:ok, nil}

  defp normalize_optional_phone(value) when is_binary(value) do
    if String.valid?(value) and byte_size(value) <= 16 and
         Regex.match?(~r/^\+[1-9][0-9]{7,14}$/, value),
       do: {:ok, value},
       else: {:error, "phone_e164 must be a strict E.164 number"}
  end

  defp normalize_optional_phone(_value),
    do: {:error, "phone_e164 must be a strict E.164 number"}

  defp normalize_optional_username(value) when value in [nil, ""], do: {:ok, nil}

  defp normalize_optional_username(value) when is_binary(value) do
    cond do
      not String.valid?(value) or byte_size(value) > 128 ->
        {:error, "username must be valid UTF-8 and at most 128 bytes"}

      Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) ->
        {:error, "username must not contain control or format characters"}

      canonical_e164(value) != nil ->
        {:ok, value}

      not Regex.match?(~r/^@?[A-Za-z0-9][A-Za-z0-9._+-]*$/, value) ->
        {:error, "username contains characters unsafe for a messaging URI"}

      true ->
        {:ok, String.trim_leading(value, "@")}
    end
  end

  defp normalize_optional_username(_value),
    do: {:error, "username must be a string"}

  defp messaging_handle("whatsapp", _username, phone) when is_binary(phone),
    do: {:ok, phone, :phone}

  defp messaging_handle("whatsapp", _username, nil),
    do: {:error, "WhatsApp enrichment requires an E.164 phone"}

  defp messaging_handle(network, username, phone)
       when network in ["signal", "telegram"] and is_binary(username) do
    username_phone = canonical_e164(username)

    cond do
      is_nil(username_phone) -> {:ok, username, :username}
      is_nil(phone) -> {:ok, username_phone, :phone}
      username_phone == phone -> {:ok, phone, :phone}
      true -> {:error, "messaging identity has conflicting E.164 username and phone hints"}
    end
  end

  defp messaging_handle(network, nil, phone)
       when network in ["signal", "telegram"] and is_binary(phone),
       do: {:ok, phone, :phone}

  defp messaging_handle(_network, nil, nil),
    do: {:error, "messaging identity needs a username or E.164 phone"}

  defp single_card(raw) do
    lines = unfold(raw)

    begin_count = Enum.count(lines, &(normalized_marker(&1) == "BEGIN:VCARD"))
    end_count = Enum.count(lines, &(normalized_marker(&1) == "END:VCARD"))

    case {begin_count, end_count, parse(raw), lines} do
      {1, 1, [card], [first | _] = logical_lines} ->
        if normalized_marker(first) == "BEGIN:VCARD" and
             normalized_marker(List.last(logical_lines)) == "END:VCARD",
           do: {:ok, logical_lines, card},
           else: {:error, "expected exactly one complete vCard"}

      _ ->
        {:error, "expected exactly one complete vCard"}
    end
  end

  defp normalized_marker(line), do: line |> String.trim() |> String.upcase()

  defp messaging_endpoint_present?(card, lines, identity) do
    endpoints = (card["impps"] || []) ++ (card["social_profiles"] || [])

    Enum.any?(endpoints, &messaging_endpoint_matches?(&1, identity)) or
      service_phone_present?(lines, identity)
  end

  defp messaging_endpoint_matches?(endpoint, identity) do
    normalize_endpoint_service(endpoint["service"]) == identity.network and
      Enum.any?(endpoint_handle_candidates(endpoint), &endpoint_handle_matches?(&1, identity))
  end

  defp service_phone_present?(lines, %{handle_kind: :phone, handle: phone, network: network}) do
    properties = Enum.map(lines, &parse_property_details/1) |> Enum.reject(&is_nil/1)

    group_labels =
      Map.new(properties, fn
        %{group: group, name: "X-ABLABEL", value: value} when is_binary(group) ->
          {group, value |> unescape() |> clean_apple_label()}

        _ ->
          {nil, nil}
      end)
      |> Map.delete(nil)

    Enum.any?(properties, fn
      %{name: "TEL"} = property ->
        params = parameter_map(property.params)

        service =
          params["SERVICE-TYPE"] || params["X-SERVICE-TYPE"] || group_labels[property.group]

        normalize_endpoint_service(service) == network and
          canonical_e164(property.value |> unescape() |> strip_tel_uri() |> String.trim()) ==
            phone

      _ ->
        false
    end)
  end

  defp service_phone_present?(_lines, _identity), do: false

  defp phone_represented?(card, lines, %{network: network, phone: phone}) do
    phone_identity = %{network: network, handle_kind: :phone, handle: phone}
    endpoints = (card["impps"] || []) ++ (card["social_profiles"] || [])

    Enum.any?(endpoints, &messaging_endpoint_matches?(&1, phone_identity)) or
      tel_phone_represented?(lines, phone)
  end

  defp tel_phone_represented?(lines, phone) do
    properties = Enum.map(lines, &parse_property_details/1) |> Enum.reject(&is_nil/1)

    Enum.any?(properties, fn
      %{name: "TEL"} = property ->
        canonical_e164(property.value |> unescape() |> strip_tel_uri() |> String.trim()) == phone

      _ ->
        false
    end)
  end

  defp strip_tel_uri(value) when is_binary(value) do
    {scheme, phone} = String.split_at(value, 4)
    if String.downcase(scheme) == "tel:", do: phone, else: value
  end

  defp normalize_endpoint_service(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "") do
      "signal" -> "signal"
      "telegram" -> "telegram"
      "whatsapp" -> "whatsapp"
      _ -> nil
    end
  end

  defp normalize_endpoint_service(_value), do: nil

  defp endpoint_handle_candidates(endpoint) do
    service = normalize_endpoint_service(endpoint["service"])

    [
      endpoint["username"]
      | uri_handle_candidates(endpoint["uri"]) ++
          service_uri_handle_candidates(endpoint["uri"], service)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp uri_handle_candidates(uri) when is_binary(uri) do
    parsed = URI.parse(uri)

    direct =
      case uri do
        "x-apple:" <> value -> value
        _ -> nil
      end

    path =
      parsed.path
      |> last_uri_segment()

    fragment =
      parsed.fragment
      |> last_uri_segment()

    authority =
      if parsed.scheme in ["im", "signal", "sgnl", "telegram", "tg", "whatsapp", "wa"],
        do: parsed.host

    [direct, authority, path, fragment]
    |> Enum.reject(&(&1 in [nil, ""]))
  end

  defp uri_handle_candidates(_uri), do: []

  defp service_uri_handle_candidates(uri, "whatsapp") when is_binary(uri) do
    parsed = URI.parse(uri)
    scheme = parsed.scheme && String.downcase(parsed.scheme)
    host = parsed.host && String.downcase(parsed.host)

    cond do
      scheme in ["http", "https"] and host == "wa.me" ->
        List.wrap(uri_phone_path(parsed.path))

      scheme == "whatsapp" and host == "send" and parsed.path in [nil, "", "/"] ->
        List.wrap(uri_phone_query(parsed.query))

      scheme in ["http", "https"] and host == "api.whatsapp.com" and
          parsed.path == "/send" ->
        List.wrap(uri_phone_query(parsed.query))

      true ->
        []
    end
  end

  defp service_uri_handle_candidates(uri, "telegram") when is_binary(uri) do
    parsed = URI.parse(uri)
    scheme = parsed.scheme && String.downcase(parsed.scheme)
    host = parsed.host && String.downcase(parsed.host)

    if scheme == "tg" and host == "resolve" and parsed.path in [nil, "", "/"] do
      List.wrap(uri_query_value(parsed.query, "domain"))
    else
      []
    end
  end

  defp service_uri_handle_candidates(_uri, _service), do: []

  defp uri_phone_path("/" <> digits), do: uri_phone_digits(digits)
  defp uri_phone_path(_path), do: nil

  defp uri_phone_query(query),
    do: query |> uri_query_value("phone") |> uri_phone_digits()

  defp uri_phone_digits(digits) when is_binary(digits) do
    if Regex.match?(~r/^[1-9][0-9]{7,14}$/, digits), do: "+" <> digits
  end

  defp uri_phone_digits(_digits), do: nil

  defp uri_query_value(query, key) when is_binary(query) do
    Enum.find_value(String.split(query, "&"), fn pair ->
      case String.split(pair, "=", parts: 2) do
        [raw_key, raw_value] ->
          with {:ok, decoded_key} <- decode_uri_query_component(raw_key),
               true <- decoded_key == key,
               {:ok, decoded_value} <- decode_uri_query_component(raw_value) do
            decoded_value
          else
            _ -> nil
          end

        _ ->
          nil
      end
    end)
  end

  defp uri_query_value(_query, _key), do: nil

  defp decode_uri_query_component(value) do
    {:ok, URI.decode_www_form(value)}
  rescue
    _ -> :error
  end

  defp last_uri_segment(value) when is_binary(value) do
    value
    |> String.split("/", trim: true)
    |> List.last()
  end

  defp last_uri_segment(_value), do: nil

  defp endpoint_handle_matches?(value, %{handle_kind: :phone, handle: phone}),
    do: canonical_e164(value) == phone

  defp endpoint_handle_matches?(value, %{handle_kind: :username, handle: username}),
    do: canonical_username(value) == canonical_username(username)

  defp canonical_e164(value) when is_binary(value) do
    decoded = URI.decode(value)

    if String.valid?(decoded) and not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, decoded) do
      phone = decoded |> String.trim() |> String.replace(~r/[\p{Z}\p{Pd}().]/u, "")
      if Regex.match?(~r/^\+[1-9][0-9]{7,14}$/, phone), do: phone
    end
  end

  defp canonical_e164(_value), do: nil

  defp canonical_username(value) when is_binary(value),
    do: value |> String.trim() |> String.trim_leading("@") |> String.downcase()

  defp canonical_username(_value), do: nil

  defp maybe_add_impp(specs, false, _identity), do: specs

  defp maybe_add_impp(specs, true, identity) do
    specs ++
      [
        %{
          property: "IMPP;X-SERVICE-TYPE=#{identity.service}:x-apple:#{escape(identity.handle)}",
          kind: "social_profile",
          service: identity.service,
          value: identity.handle
        }
      ]
  end

  defp maybe_add_phone(specs, false, _identity), do: specs

  defp maybe_add_phone(specs, true, identity) do
    specs ++
      [
        %{
          property: "TEL:#{identity.phone}",
          kind: "phone",
          service: identity.service,
          value: identity.phone
        }
      ]
  end

  defp append_grouped_properties(lines, specs) do
    used =
      Enum.reduce(lines, MapSet.new(), fn line, acc ->
        case Regex.run(~r/^item([0-9]+)\./i, line) do
          [_, number] -> MapSet.put(acc, String.to_integer(number))
          _ -> acc
        end
      end)

    {property_lines, _used, additions} =
      Enum.reduce(specs, {[], used, []}, fn spec, {property_lines, used, additions} ->
        number = Stream.iterate(1, &(&1 + 1)) |> Enum.find(&(not MapSet.member?(used, &1)))
        group = "item#{number}"

        lines = ["#{group}.#{spec.property}", "#{group}.X-ABLabel:#{spec.service}"]

        addition = %{
          "kind" => spec.kind,
          "service" => spec.service,
          "value" => spec.value
        }

        {property_lines ++ lines, MapSet.put(used, number), additions ++ [addition]}
      end)

    {insert_before_end(lines, property_lines), additions}
  end

  defp patch_scalars(lines, changes) do
    Enum.reduce(@scalar_props, lines, fn {key, prop}, acc ->
      case Map.fetch(changes, key) do
        {:ok, value} -> set_property(acc, prop, scalar_lines(prop, value))
        :error -> acc
      end
    end)
  end

  defp patch_lists(lines, changes) do
    Enum.reduce(@list_props, lines, fn {key, prop}, acc ->
      case Map.fetch(changes, key) do
        {:ok, values} when is_list(values) ->
          new_lines =
            values
            |> Enum.reject(&(&1 in [nil, ""]))
            |> Enum.map(&"#{prop}:#{escape(&1)}")

          set_property(acc, prop, new_lines)

        _ ->
          acc
      end
    end)
  end

  # Rewrite ONLY the family (1st) / given (2nd) components of the structured N
  # line, keeping the additional-names/prefix/suffix components (already in
  # their on-the-wire escaped form) verbatim.
  defp patch_structured_name(lines, changes) do
    if Map.has_key?(changes, :given_name) or Map.has_key?(changes, :family_name) do
      {family, given, rest} = current_n_components(lines)
      family = replaced_component(changes, :family_name, family)
      given = replaced_component(changes, :given_name, given)
      set_property(lines, "N", ["N:" <> Enum.join([family, given | rest], ";")])
    else
      lines
    end
  end

  defp replaced_component(changes, key, current) do
    case Map.fetch(changes, key) do
      {:ok, value} -> escape(value || "")
      :error -> current
    end
  end

  defp current_n_components(lines) do
    lines
    |> Enum.find_value(fn line ->
      case parse_property(line) do
        {"N", _params, v} -> v
        _ -> nil
      end
    end)
    |> case do
      nil ->
        {"", "", ["", "", ""]}

      v ->
        comps = split_components(v)
        [family, given | rest] = comps ++ List.duplicate("", max(0, 5 - length(comps)))
        {family, given, rest}
    end
  end

  defp scalar_lines(_prop, value) when value in [nil, ""], do: []
  defp scalar_lines(prop, value), do: ["#{prop}:#{escape(value)}"]

  # RFC 6350 §3.2 folding on emit: a logical line longer than 75 octets is
  # folded with CRLF + a single space, cut at UTF-8 character boundaries so a
  # multi-byte sequence is never split. Every physical line stays <= 75 octets
  # INCLUDING a continuation line's leading space. `unfold/1` reverses this,
  # so round-trips are stable at the logical-line level.
  @fold_octets 75

  defp fold(line) when byte_size(line) <= @fold_octets, do: line

  defp fold(line) do
    {head, rest} = take_octets(line, @fold_octets)
    fold_rest(rest, [head])
  end

  defp fold_rest(<<>>, acc), do: acc |> Enum.reverse() |> Enum.join("\r\n ")

  defp fold_rest(rest, acc) do
    {chunk, tail} = take_octets(rest, @fold_octets - 1)
    fold_rest(tail, [chunk | acc])
  end

  # Up to `n` leading octets, backing the cut off (at most 3 steps — a UTF-8
  # char is <= 4 bytes) so it never lands inside a multi-byte sequence; a
  # non-UTF-8 byte run degrades to a plain byte cut.
  defp take_octets(bin, n) when byte_size(bin) <= n, do: {bin, <<>>}

  defp take_octets(bin, n) do
    cut =
      Enum.find(n..max(n - 3, 1)//-1, n, fn i ->
        :binary.at(bin, i) not in 0x80..0xBF
      end)

    <<head::binary-size(^cut), rest::binary>> = bin
    {head, rest}
  end

  # Replace every line of `prop` (group prefixes and parameters included in the
  # match) with `new_lines`, keeping the position of the first occurrence; a
  # property that wasn't present is inserted before END:VCARD.
  defp set_property(lines, prop, new_lines) do
    matcher = fn line -> match?({^prop, _, _}, parse_property(line)) end

    if Enum.any?(lines, matcher) do
      {head, rest} = Enum.split_while(lines, &(not matcher.(&1)))
      head ++ new_lines ++ Enum.reject(rest, matcher)
    else
      insert_before_end(lines, new_lines)
    end
  end

  defp insert_before_end(lines, new_lines) do
    {head, rest} =
      Enum.split_while(lines, &(&1 |> String.trim() |> String.upcase() != "END:VCARD"))

    head ++ new_lines ++ rest
  end

  defp nilify(nil), do: nil

  defp nilify(s) do
    case String.trim(s) do
      "" -> nil
      _ -> s
    end
  end
end
