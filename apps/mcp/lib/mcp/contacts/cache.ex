defmodule Mcp.Contacts.Cache do
  @moduledoc """
  TTL read-cache for the contacts fetch. Every contacts read
  (list/search/get-by-uid/birthdays) funnels through
  `Mcp.Contacts.fetch_all_contacts/1`, which pulls EVERY vCard from the
  CardDAV server — this caches that result so back-to-back reads within the
  TTL skip the expensive per-addressbook REPORTs (the cheap addressbook
  listing itself is never cached).

  Shape mirrors `Mcp.Llm.Models`: reads go straight to a public ETS table (no
  GenServer round-trip); the GenServer only owns the table. Entries are keyed
  by the sorted addressbook URLs and stamped with their insert time.

  TTL comes from `:mcp, :contacts_cache_ttl_ms` (CARDDAV_CACHE_TTL_MS, default
  5 minutes). A TTL of 0 (or nil) disables the cache entirely — `get/1` always
  misses and `put/2` is a no-op — which is what `config/test.exs` sets so the
  seam-stubbed contacts tests stay deterministic. Only a FULLY successful
  fetch is ever stored (the caller enforces that); any successful contact
  write calls `flush/0`.

  Coherence: `flush/0` drops the cache immediately, so a read STARTED after a
  write sees post-write data. One narrow race remains — a read that is already
  mid-fetch when the write lands may `put/2` its pre-write snapshot just after
  the flush, and serve it until the TTL lapses (<= 5 min). Harmless on a
  single-user node (writes are passkey-gated, human-paced) and self-healing;
  not worth a generation-guard here.
  """
  use GenServer

  @table :mcp_contacts_cache
  @default_ttl_ms 300_000

  # ── public API ──────────────────────────────────────────────────────────────

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  The cached contacts for `key` (the sorted addressbook URLs):
  `{:ok, contacts}` when a fresh entry exists, `:miss` when the cache is
  disabled (TTL 0/nil), the entry is absent, or it has outlived the TTL.
  """
  def get(key) do
    with ttl when is_integer(ttl) and ttl > 0 <- ttl_ms(),
         [{^key, inserted_at, contacts}] <- :ets.lookup(@table, key),
         true <- now_ms() - inserted_at <= ttl do
      {:ok, contacts}
    else
      _ -> :miss
    end
  rescue
    # table not created yet (GenServer not started, e.g. in some tests)
    _ -> :miss
  end

  @doc """
  Store a FULLY successful contacts fetch under `key`, stamped with the insert
  time. A no-op when the cache is disabled — never call this with an error or
  a partial (some-addressbook-failed) result.
  """
  def put(key, contacts) when is_list(contacts) do
    with ttl when is_integer(ttl) and ttl > 0 <- ttl_ms() do
      :ets.insert(@table, {key, now_ms(), contacts})
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Drop every cached fetch. Called after any SUCCESSFUL contact write
  (`Mcp.Contacts.put_contact/3` / `delete_contact/2`) so the next read
  re-fetches the post-write state.
  """
  def flush do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    _ -> :ok
  end

  defp ttl_ms, do: Application.get_env(:mcp, :contacts_cache_ttl_ms, @default_ttl_ms)

  # Monotonic time: immune to wall-clock jumps; only ever compared as a diff.
  defp now_ms, do: System.monotonic_time(:millisecond)

  # ── GenServer (owns the table; all reads/writes go straight to ETS) ─────────

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end
end
