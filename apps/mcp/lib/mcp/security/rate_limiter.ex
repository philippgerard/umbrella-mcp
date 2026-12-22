defmodule Mcp.Security.RateLimiter do
  @moduledoc """
  In-memory (ETS) rate limiter + failed-attempt lockout for the internet-facing
  auth endpoints (`/oauth/authorize`, `/oauth/token`, `/oauth/register`, and the
  Console `/login`). No external dependency: this GenServer owns a single public
  ETS table and periodically sweeps expired rows.

  Two independent mechanisms keyed by `{bucket, key}` (key = client IP):

    * `hit/4` — a fixed-window request cap (coarse anti-hammering on every hit).
    * `record_failure/2` + `locked?/2` — exponential lockout after repeated
      failed owner-password attempts, so the single static credential cannot be
      brute-forced online. `clear/2` resets the streak on a successful login.

  Row shapes (ETS `:set`):
    * window: `{{:win, bucket, key, window}, count, expires_at_ms}`
    * lock:   `{{:lock, bucket, key}, fails, locked_until_ms, expires_at_ms}`
  """
  use GenServer

  @table :mcp_rate_limiter
  @sweep_ms 60_000

  # Lockout policy: after @fail_threshold failures, lock the IP out for a window
  # that doubles each further failure, capped at @max_lock_ms. A streak is
  # forgotten after @fail_ttl_ms of inactivity.
  @fail_threshold 5
  @base_lock_ms 30_000
  @max_lock_ms 15 * 60_000
  @fail_ttl_ms 30 * 60_000

  # Global tarpit (IP-rotation defense): the per-IP lockout alone is bypassable by
  # rotating source IPs, so once AGGREGATE failures across all keys in the streak
  # window exceed @global_tarpit_threshold, every attempt waits an escalating
  # delay (capping brute-force throughput). It is a delay, never a lock — the
  # owner can always still authenticate — so it can't be weaponised into a denial
  # of the owner's own login.
  @global_key "__global__"
  @global_tarpit_threshold 20
  @global_tarpit_step_ms 200
  @global_tarpit_max_ms 3_000

  # Global HARD ceiling (distributed brute-force cap): the per-IP lockout and the
  # tarpit are both defeatable by an attacker who can rotate the client key — a
  # direct, proxy-bypassing peer spoofing X-Forwarded-For, or a botnet. Once the
  # AGGREGATE failure streak for a bucket crosses this ceiling, EVERY attempt is
  # locked for a short cooldown (re-armed by each further failure), regardless of
  # key — a hard cap that key rotation cannot bypass, so the single static owner
  # password can't be ground down by rotating IPs. Set well above human
  # fat-fingering; the cooldown is short so a burst can't lock the owner out for
  # long. Both are app-env tunable.
  @global_lock_threshold 50
  @global_lock_ms 60_000

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, %{}}
  end

  @doc """
  Count one hit in the current fixed window. Returns `:ok`, or
  `{:error, retry_after_seconds}` once more than `limit` hits land in `window_ms`.
  """
  @spec hit(atom(), String.t(), pos_integer(), pos_integer()) :: :ok | {:error, pos_integer()}
  def hit(bucket, key, limit, window_ms) when limit > 0 and window_ms > 0 do
    now = now_ms()
    window = div(now, window_ms)
    ekey = {:win, bucket, key, window}
    count = :ets.update_counter(@table, ekey, {2, 1}, {ekey, 0, (window + 1) * window_ms})

    if count > limit do
      {:error, max(1, ceil(((window + 1) * window_ms - now) / 1000))}
    else
      :ok
    end
  end

  @doc """
  Is this `{bucket, key}` currently locked out? `:ok` | `{:locked, retry_after_seconds}`.
  Locked if EITHER the per-key exponential lockout OR the bucket-wide global
  ceiling (`bump_global/2`, key-rotation-proof) is currently active.
  """
  @spec locked?(atom(), String.t()) :: :ok | {:locked, pos_integer()}
  def locked?(bucket, key) do
    now = now_ms()

    cond do
      secs = lock_secs({:lock, bucket, key}, now) -> {:locked, secs}
      secs = lock_secs({:lock, bucket, @global_key}, now) -> {:locked, secs}
      true -> :ok
    end
  end

  # Remaining lock seconds for a lock row, or false when it isn't currently locked.
  defp lock_secs(ekey, now) do
    case :ets.lookup(@table, ekey) do
      [{_, _fails, locked_until, _exp}] when is_integer(locked_until) and locked_until > now ->
        max(1, ceil((locked_until - now) / 1000))

      _ ->
        false
    end
  end

  @doc "Record a failed attempt; applies (and extends) an exponential lockout past the threshold."
  @spec record_failure(atom(), String.t()) :: :ok
  def record_failure(bucket, key) do
    now = now_ms()
    ekey = {:lock, bucket, key}
    fails = :ets.update_counter(@table, ekey, {2, 1}, {ekey, 0, 0, 0})

    locked_until =
      if fails >= @fail_threshold do
        backoff = min(@max_lock_ms, @base_lock_ms * pow2(fails - @fail_threshold))
        now + backoff
      else
        0
      end

    :ets.update_element(@table, ekey, [{3, locked_until}, {4, now + @fail_ttl_ms}])
    bump_global(bucket, now)
    :ok
  end

  defp bump_global(bucket, now) do
    gkey = {:lock, bucket, @global_key}
    fails = :ets.update_counter(@table, gkey, {2, 1}, {gkey, 0, 0, 0})

    # Arm (and re-arm on every further failure) the bucket-wide hard lock once the
    # aggregate streak crosses the ceiling — the key-rotation-proof cap read by
    # locked?/2. Below the ceiling this stays 0 (only the soft tarpit applies).
    locked_until = if fails >= global_lock_threshold(), do: now + global_lock_ms(), else: 0

    :ets.update_element(@table, gkey, [{3, locked_until}, {4, now + @fail_ttl_ms}])
    :ok
  end

  defp global_lock_threshold,
    do: Application.get_env(:mcp, :rate_limiter_global_lock_threshold, @global_lock_threshold)

  defp global_lock_ms,
    do: Application.get_env(:mcp, :rate_limiter_global_lock_ms, @global_lock_ms)

  @doc """
  The current global tarpit delay (ms; 0 when calm) for `bucket`, from the
  aggregate failure streak across all keys. Apply before verifying the credential
  on every attempt (see `tarpit/1`) — it is a delay, never a lock.
  """
  @spec global_delay_ms(atom()) :: non_neg_integer()
  def global_delay_ms(bucket) do
    case :ets.lookup(@table, {:lock, bucket, @global_key}) do
      [{_, fails, _lu, exp}] when fails > @global_tarpit_threshold ->
        if exp > now_ms(),
          do:
            min(
              @global_tarpit_max_ms,
              (fails - @global_tarpit_threshold) * @global_tarpit_step_ms
            ),
          else: 0

      _ ->
        0
    end
  end

  @doc "Sleep the current global tarpit delay for `bucket` (a no-op when calm, or when disabled in test)."
  @spec tarpit(atom()) :: :ok
  def tarpit(bucket) do
    if Application.get_env(:mcp, :rate_limiter_tarpit, true) do
      case global_delay_ms(bucket) do
        0 -> :ok
        ms -> Process.sleep(ms)
      end
    else
      :ok
    end
  end

  @doc "Reset the failure streak / lockout for this `{bucket, key}` (call on a successful login)."
  @spec clear(atom(), String.t()) :: :ok
  def clear(bucket, key) do
    :ets.delete(@table, {:lock, bucket, key})
    :ok
  end

  # ── housekeeping ──────────────────────────────────────────────────────────────

  @impl true
  def handle_info(:sweep, state) do
    now = now_ms()
    # window rows (arity 3): expires_at at position 3
    :ets.select_delete(@table, [{{{:win, :_, :_, :_}, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    # lock rows (arity 4): expires_at at position 4
    :ets.select_delete(@table, [{{{:lock, :_, :_}, :_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
  defp now_ms, do: System.system_time(:millisecond)
  defp pow2(n) when n <= 0, do: 1
  defp pow2(n), do: Bitwise.bsl(1, min(n, 20))
end
