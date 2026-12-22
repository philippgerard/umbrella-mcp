defmodule Mcp.Food.Cache do
  @moduledoc """
  Persistent lookup cache for the external food databases (OFF/USDA), backed by
  the adopted `food_lookup_cache` table (ported from the earlier TypeScript server's `cache.ts`).
  Payloads are JSON; timestamps are Unix-milliseconds so the table stays
  byte-compatible with the live foodlog.db. Reads lazily evict an expired row.
  """
  alias Mcp.Repos.Food, as: Repo

  # 90 days for a barcode→product mapping (stable), 30 days for a fuzzy search.
  @ttl_barcode 90 * 24 * 60 * 60 * 1000
  @ttl_search 30 * 24 * 60 * 60 * 1000

  def ttl_barcode, do: @ttl_barcode
  def ttl_search, do: @ttl_search

  @doc "Stable cache key: `<provider>:<kind>:<normalized term>`."
  def cache_key(provider, kind, term) when is_binary(term) do
    "#{provider}:#{kind}:#{term |> String.downcase() |> String.trim()}"
  end

  @doc "Return the cached JSON-decoded payload, or nil (evicting an expired row)."
  def get(key) do
    case Repo.query!("SELECT payload, expires_at FROM food_lookup_cache WHERE cache_key = ?", [
           key
         ]) do
      %{rows: [[payload, expires_at] | _]} ->
        if expires_at < now_ms() do
          Repo.query!("DELETE FROM food_lookup_cache WHERE cache_key = ?", [key])
          nil
        else
          case Jason.decode(payload) do
            {:ok, v} -> v
            _ -> nil
          end
        end

      _ ->
        nil
    end
  end

  @doc "Upsert a payload under `key` with a TTL (ms from now)."
  def put(key, payload, ttl_ms) do
    now = now_ms()

    Repo.query!(
      """
      INSERT INTO food_lookup_cache (cache_key, payload, fetched_at, expires_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(cache_key) DO UPDATE SET
        payload = excluded.payload,
        fetched_at = excluded.fetched_at,
        expires_at = excluded.expires_at
      """,
      [key, Jason.encode!(payload), now, now + ttl_ms]
    )

    :ok
  end

  defp now_ms, do: System.system_time(:millisecond)
end
