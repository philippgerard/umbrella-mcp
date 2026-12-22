defmodule Mcp.Auth.ServiceTokens do
  @moduledoc """
  Named, scoped, revocable bearer tokens for non-interactive MCP clients (agent
  runtimes, workflow automations, cron) — the static-token analogue of an OAuth
  connection.

  `create/3` mints a random token (returned PLAINTEXT exactly once) and stores only
  its sha256 hash plus the granted scope subset (validated against the vocabulary).
  `verify/1` is what `McpWeb.RequireMcpAuth` + `Mcp.Auth.AnubisValidator` call on
  every `/mcp` request, so a scope change or revocation takes effect on the NEXT
  call — identical liveness to OAuth tokens.
  """
  import Ecto.Query
  alias Mcp.Repos.Auth, as: Repo
  alias Mcp.Auth.ServiceToken

  @prefix "mcpt_"
  @touch_throttle_s 60

  @doc """
  Mint a token granting `scopes` (filtered to the supported vocabulary). `opts`:
  `:expires_at` (unix-seconds; nil = never). Returns `{:ok, %{token, id, name,
  scope}}` with the PLAINTEXT token (shown once) | `{:error, message}`.
  """
  def create(name, scopes, opts \\ []) when is_binary(name) and is_list(scopes) do
    name = String.trim(name)
    scope = normalize_scope(scopes)

    cond do
      name == "" ->
        {:error, "a name is required"}

      scope == "" ->
        {:error, "at least one valid scope is required"}

      true ->
        token = @prefix <> (:crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false))

        row = %ServiceToken{
          name: name,
          token_hash: hash(token),
          scope: scope,
          expires_at: opts[:expires_at],
          revoked: false
        }

        case Repo.insert(row) do
          {:ok, st} -> {:ok, %{token: token, id: st.id, name: st.name, scope: scope}}
          {:error, cs} -> {:error, inspect(cs.errors)}
        end
    end
  end

  @doc "All tokens (no secret material), newest first — for the Console list."
  def list, do: Repo.all(from(t in ServiceToken, order_by: [desc: t.inserted_at]))

  @doc """
  Replace a token's granted scopes (filtered to the vocabulary, must keep ≥1). The
  token string is unchanged; the new scope set takes effect on its NEXT call.
  `{:ok, scope_string} | {:error, message}`.
  """
  def set_scopes(id, scopes) when is_list(scopes) do
    scope = normalize_scope(scopes)

    case Repo.get(ServiceToken, id) do
      nil -> {:error, "no such token"}
      _t when scope == "" -> {:error, "at least one valid scope is required"}
      t -> Repo.update!(Ecto.Changeset.change(t, scope: scope)) && {:ok, scope}
    end
  end

  @doc """
  Atomically replace a token's scopes only when its current normalized grant still
  equals `previous_scopes`. This compare-and-set is used by direct scope edits and
  delayed passkey approvals so stale state cannot overwrite a newer edit. Returns
  the same success shape as `set_scopes/2`, `{:error, :drift}` for a stale grant, or
  `{:error, "no such token"}` when the target was removed.
  """
  def set_scopes_if_current(id, previous_scopes, scopes)
      when is_list(previous_scopes) and is_list(scopes) do
    expected_scope = normalize_scope(previous_scopes)
    scope = normalize_scope(scopes)

    if scope == "" do
      {:error, "at least one valid scope is required"}
    else
      Repo.transaction(
        fn ->
          case Repo.get(ServiceToken, id) do
            nil ->
              Repo.rollback("no such token")

            token ->
              actual_scope = token.scope |> scope_list() |> normalize_scope()

              if actual_scope == expected_scope do
                Repo.update!(Ecto.Changeset.change(token, scope: scope))
                scope
              else
                Repo.rollback(:drift)
              end
          end
        end,
        mode: :immediate
      )
    end
  end

  @doc """
  Verify a presented bearer: hash match, not revoked, not expired. Pure (no write).
  `{:ok, %{id, name, scope}} | :error`.
  """
  def verify(token) when is_binary(token) do
    case Repo.get_by(ServiceToken, token_hash: hash(token)) do
      %ServiceToken{revoked: false} = t ->
        if expired?(t), do: :error, else: {:ok, %{id: t.id, name: t.name, scope: t.scope}}

      _ ->
        :error
    end
  end

  def verify(_), do: :error

  @doc "Best-effort last-used bump (throttled to once/60s); called once per request from the validator."
  def record_use(id) do
    now = System.system_time(:second)

    Repo.update_all(
      from(s in ServiceToken,
        where:
          s.id == ^id and (is_nil(s.last_used_at) or s.last_used_at < ^(now - @touch_throttle_s))
      ),
      set: [last_used_at: now]
    )

    :ok
  rescue
    _ -> :ok
  end

  @doc "Revoke a token by id (denies it on the next call; keeps the row for the audit list)."
  def revoke(id) do
    case Repo.get(ServiceToken, id) do
      nil -> :error
      t -> Repo.update!(Ecto.Changeset.change(t, revoked: true)) && :ok
    end
  end

  @doc """
  Revoke a token only when its current normalized scope set still equals
  `previous_scopes`. This is the compare-and-set de-escalation used when removing
  a token's only scope necessarily revokes the credential itself.
  """
  def revoke_if_scopes_current(id, previous_scopes) when is_list(previous_scopes) do
    expected_scope = normalize_scope(previous_scopes)

    Repo.transaction(
      fn ->
        case Repo.get(ServiceToken, id) do
          nil ->
            Repo.rollback("no such token")

          token ->
            actual_scope = token.scope |> scope_list() |> normalize_scope()

            if actual_scope == expected_scope do
              Repo.update!(Ecto.Changeset.change(token, revoked: true))
              :revoked
            else
              Repo.rollback(:drift)
            end
        end
      end,
      mode: :immediate
    )
  end

  @doc "Permanently delete a token by id."
  def delete(id) do
    Repo.delete_all(from(t in ServiceToken, where: t.id == ^id))
    :ok
  end

  defp expired?(%ServiceToken{expires_at: nil}), do: false
  defp expired?(%ServiceToken{expires_at: exp}), do: exp <= System.system_time(:second)

  # Filter to the supported vocabulary, de-dupe, and store as a stable sorted
  # space-joined string (matches the OAuth grant representation).
  defp normalize_scope(scopes),
    do:
      scopes
      |> Enum.filter(&(&1 in Mcp.Auth.Config.scopes_supported()))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.join(" ")

  defp scope_list(scope) when is_binary(scope), do: String.split(scope, " ", trim: true)
  defp scope_list(_scope), do: []

  defp hash(token), do: :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)
end
