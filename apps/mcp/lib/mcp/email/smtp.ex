defmodule Mcp.Email.Smtp do
  @moduledoc """
  The SMTP transport for the Email context — `gen_smtp` client + `:mimemail` MIME
  builder. Isolated here so the rest of `Mcp.Email` is pure and testable: the
  actual network call goes through `sender/0`, overridable via the `:mcp`
  `:email_smtp_sender` app env so tests stub it with zero network.

  v1 builds a single `text/plain` UTF-8 part. The agent composes the body, so this
  is outbound-trusted content; the inbound-untrusted HTML sanitization (§10.3) is
  a read-path concern, not here. From / To / Cc / Subject / Date / Message-ID are
  all set explicitly from the staged (content-bound) effect, so the encoded bytes
  are deterministic — the approved bytes are the sent bytes.
  """

  @doc """
  Build the RFC 5322 message bytes from a resolved effect map. Pure — same effect
  in, same bytes out (Date + Message-ID come from the effect, minted at stage).
  """
  @spec build_mime(map()) :: binary()
  def build_mime(effect) do
    from = to_bin(effect["from"])
    to = Enum.map(effect["to"] || [], &to_bin/1)
    cc = Enum.map(effect["cc"] || [], &to_bin/1)
    subject = to_bin(effect["subject"] || "")
    body = to_bin(effect["body"] || "")

    headers =
      [{"From", from}] ++
        if(to == [], do: [], else: [{"To", Enum.join(to, ", ")}]) ++
        if(cc == [], do: [], else: [{"Cc", Enum.join(cc, ", ")}]) ++
        [
          {"Subject", subject},
          {"Date", to_bin(effect["date"])},
          {"Message-ID", to_bin(effect["message_id"])}
        ] ++ reply_headers(effect)

    headers = Enum.map(headers, fn {k, v} -> {to_bin(k), v} end)

    params = %{
      "transfer-encoding" => "quoted-printable",
      "content-type-params" => [{"charset", "utf-8"}],
      "disposition" => "inline",
      "disposition-params" => []
    }

    :mimemail.encode({"text", "plain", headers, params, body})
  end

  # Threading headers for a draft reply (set only when save_draft resolves them
  # from the original message). Absent on a fresh compose.
  defp reply_headers(effect) do
    irt = effect["in_reply_to"]
    refs = effect["references"]

    if(present?(irt), do: [{"In-Reply-To", to_bin(irt)}], else: []) ++
      if present?(refs), do: [{"References", to_bin(refs)}], else: []
  end

  defp present?(v), do: is_binary(v) and v != ""

  @doc """
  Deliver a resolved effect via SMTP. Returns `{:ok, receipt}` | `{:error, reason}`.
  The SMTP envelope sender is the pinned From; envelope recipients are the
  resolved To+Cc union (Bcc is forbidden upstream, §10.3).
  """
  @spec deliver(map()) :: {:ok, binary()} | {:error, term()}
  def deliver(effect) do
    cfg = config()

    cond do
      cfg == :not_configured ->
        {:error, :not_configured}

      true ->
        mime = build_mime(effect)
        from = to_bin(effect["from"])
        rcpts = Enum.map(effect["recipients"] || [], &to_bin/1)

        case sender().({from, rcpts, mime}, cfg) do
          {:ok, _receipt} = ok -> ok
          {:error, _reason} = error -> error
          other -> {:error, {:unexpected, other}}
        end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    kind, val -> {:error, {kind, val}}
  end

  @doc false
  # Default sender — the real network path. `mail` is `{from, [rcpt], body}`.
  def gen_smtp_send(mail, opts) do
    case :gen_smtp_client.send_blocking(mail, opts) do
      receipt when is_binary(receipt) -> {:ok, receipt}
      {:error, type, message} -> {:error, {type, message}}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    kind, val -> {:error, {kind, val}}
  end

  @doc false
  # `gen_smtp` reports every transaction-phase error under `:send`. A network
  # failure or malformed reply in that phase may happen after DATA and its
  # terminator were transmitted but before the relay's final 250 reached us.
  # Those outcomes, wrapper exceptions, and unknown custom-sender errors must
  # retain the durable claim. Explicit SMTP 4xx/5xx responses and failures that
  # occur before a transaction starts are definite non-deliveries.
  def failure_disposition({:send, {kind, _host, _detail}})
      when kind in [:network_failure, :unexpected_response],
      do: :indeterminate

  def failure_disposition({:send, {kind, _host, _detail}})
      when kind in [:temporary_failure, :permanent_failure, :missing_requirement],
      do: :definite

  def failure_disposition({kind, _detail})
      when kind in [:exception, :throw, :exit, :unexpected],
      do: :indeterminate

  def failure_disposition({kind, _detail})
      when kind in [:retries_exceeded, :no_more_hosts, :bad_option],
      do: :definite

  def failure_disposition(reason)
      when reason in [
             :not_configured,
             :no_relay,
             :invalid_port,
             :no_credentials,
             :nxdomain,
             :econnrefused,
             :enetunreach,
             :ehostunreach
           ],
      do: :definite

  def failure_disposition(_reason), do: :indeterminate

  defp sender, do: Application.get_env(:mcp, :email_smtp_sender, &__MODULE__.gen_smtp_send/2)

  @doc """
  gen_smtp client options from app env, or `:not_configured` if the relay /
  credentials are unset (fail-closed, like the CalDAV context).
  """
  @spec config() :: keyword() | :not_configured
  def config do
    relay = Application.get_env(:mcp, :email_smtp_relay)
    user = Application.get_env(:mcp, :email_smtp_username)
    pass = Application.get_env(:mcp, :email_smtp_password)

    if blank?(relay) or blank?(user) or blank?(pass) do
      :not_configured
    else
      port = Application.get_env(:mcp, :email_smtp_port, 465)

      base = [
        relay: relay,
        username: user,
        password: pass,
        port: port,
        auth: :always,
        retries: 1
      ]

      # verify_peer against the OS CA store by default (these are credentials over
      # the wire); EMAIL_SMTP_TLS_VERIFY=none downgrades if a relay's chain misbehaves.
      tls_client_opts =
        case Application.get_env(:mcp, :email_smtp_tls_verify, "peer") do
          "none" ->
            [verify: :verify_none]

          _ ->
            [
              verify: :verify_peer,
              depth: 3,
              cacerts: :public_key.cacerts_get(),
              server_name_indication: String.to_charlist(relay),
              customize_hostname_check: [
                match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
              ]
            ]
        end

      # Port 465 = implicit TLS (SMTPS, client opts via sockopts); 587/25 =
      # STARTTLS (tls: :always, client opts via tls_options).
      tls_opts =
        if port == 465,
          do: [ssl: true, sockopts: tls_client_opts],
          else: [tls: :always, tls_options: tls_client_opts]

      base ++ tls_opts
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(v) when is_binary(v), do: false
  defp blank?(_), do: true

  defp to_bin(nil), do: ""
  defp to_bin(v) when is_binary(v), do: v
  defp to_bin(v), do: to_string(v)
end
