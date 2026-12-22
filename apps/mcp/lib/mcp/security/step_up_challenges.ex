defmodule Mcp.Security.StepUpChallenges do
  @moduledoc """
  Single-use, session-bound challenges for Console passkey authentication and
  step-up ceremonies.

  A challenge is keyed by `{console_session_id, purpose}`. Issuing another
  challenge for the same key replaces the previous one, and consuming it uses
  `:ets.take/2`, so concurrent verification attempts cannot both obtain the
  bytes. Entries expire after two minutes and are removed before their expiry is
  reported to the caller.

  Login challenges have an independent bounded capacity because issuance is
  reachable before authentication. Other purposes, including Inspector
  step-up, do not consume that capacity. Replacement timers are cancelled so
  repeated page loads cannot accumulate timers behind one live entry.

  The table is private to this process. In particular, raw challenge bytes never
  enter the signed browser session.
  """
  use GenServer

  @ttl_ms 120_000
  @fallback_return_to "/inspector"
  @default_console_login_capacity 4_096

  @type purpose :: atom()
  @type issued :: %{
          challenge: binary(),
          expires_at_ms: integer(),
          return_to: String.t()
        }

  def start_link(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, opts)
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @doc "Issue a fresh challenge, replacing any outstanding challenge for this session/purpose."
  @spec issue(String.t(), purpose(), String.t()) ::
          {:ok, issued()} | {:error, :capacity | :invalid_key}
  def issue(console_session_id, purpose, return_to \\ @fallback_return_to),
    do: issue(__MODULE__, console_session_id, purpose, return_to)

  @doc false
  @spec issue(GenServer.server(), String.t(), purpose(), String.t()) ::
          {:ok, issued()} | {:error, :capacity | :invalid_key}
  def issue(server, console_session_id, purpose, return_to) do
    if valid_key?(console_session_id, purpose) do
      GenServer.call(server, {:issue, console_session_id, purpose, sanitize_return_to(return_to)})
    else
      {:error, :invalid_key}
    end
  end

  @doc "Atomically consume the outstanding challenge for this session/purpose."
  @spec consume(String.t(), purpose()) ::
          {:ok, issued()} | {:error, :not_found | :expired | :invalid_key}
  def consume(console_session_id, purpose), do: consume(__MODULE__, console_session_id, purpose)

  @doc false
  @spec consume(GenServer.server(), String.t(), purpose()) ::
          {:ok, issued()} | {:error, :not_found | :expired | :invalid_key}
  def consume(server, console_session_id, purpose) do
    if valid_key?(console_session_id, purpose) do
      GenServer.call(server, {:consume, console_session_id, purpose})
    else
      {:error, :invalid_key}
    end
  end

  @doc "Remove any outstanding challenge for this session/purpose."
  @spec invalidate(String.t(), purpose()) :: :ok
  def invalidate(console_session_id, purpose),
    do: invalidate(__MODULE__, console_session_id, purpose)

  @doc false
  @spec invalidate(GenServer.server(), String.t(), purpose()) :: :ok
  def invalidate(server, console_session_id, purpose) do
    if valid_key?(console_session_id, purpose) do
      GenServer.call(server, {:invalidate, console_session_id, purpose})
    else
      :ok
    end
  end

  @doc "Keep redirects on the Inspector surface; unsafe values collapse to `/inspector`."
  @spec sanitize_return_to(term()) :: String.t()
  def sanitize_return_to(return_to) when is_binary(return_to) and byte_size(return_to) <= 2_048 do
    uri = URI.parse(return_to)

    if local_inspector_uri?(uri) and safe_bytes?(return_to) do
      return_to
    else
      @fallback_return_to
    end
  rescue
    _ -> @fallback_return_to
  end

  def sanitize_return_to(_return_to), do: @fallback_return_to

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, :monotonic_time_millisecond)
    table = :ets.new(__MODULE__, [:set, :private, read_concurrency: true])

    {:ok,
     %{
       clock: clock,
       console_login_capacity: Keyword.get(opts, :console_login_capacity),
       purpose_counts: %{},
       table: table
     }}
  end

  @impl true
  def handle_call({:issue, session_id, purpose, return_to}, _from, state) do
    key = {session_id, purpose}

    if new_entry_at_capacity?(state, key, purpose) do
      {:reply, {:error, :capacity}, state}
    else
      state = remove_existing_entry(state, key)
      now = now(state.clock)
      challenge = :crypto.strong_rand_bytes(32)
      expires_at_ms = now + @ttl_ms

      timer_ref =
        Process.send_after(
          self(),
          {:expire, key, challenge},
          @ttl_ms
        )

      :ets.insert(
        state.table,
        {key, challenge, expires_at_ms, return_to, timer_ref}
      )

      state = increment_count(state, purpose)

      {:reply, {:ok, %{challenge: challenge, expires_at_ms: expires_at_ms, return_to: return_to}},
       state}
    end
  end

  def handle_call({:consume, session_id, purpose}, _from, state) do
    {reply, state} =
      case :ets.take(state.table, {session_id, purpose}) do
        [{{^session_id, ^purpose}, challenge, expires_at_ms, return_to, timer_ref}] ->
          cancel_timer(timer_ref)

          reply =
            if expires_at_ms > now(state.clock) do
              {:ok, %{challenge: challenge, expires_at_ms: expires_at_ms, return_to: return_to}}
            else
              {:error, :expired}
            end

          {reply, decrement_count(state, purpose)}

        [] ->
          {{:error, :not_found}, state}
      end

    {:reply, reply, state}
  end

  def handle_call({:invalidate, session_id, purpose}, _from, state) do
    state = remove_existing_entry(state, {session_id, purpose})
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:expire, key, challenge}, state) do
    state =
      case :ets.lookup(state.table, key) do
        [{^key, ^challenge, expires_at_ms, return_to, _timer_ref}] ->
          current_time = now(state.clock)

          if expires_at_ms <= current_time do
            :ets.delete(state.table, key)
            {_session_id, purpose} = key
            decrement_count(state, purpose)
          else
            timer_ref =
              Process.send_after(
                self(),
                {:expire, key, challenge},
                max(expires_at_ms - current_time, 1)
              )

            :ets.insert(
              state.table,
              {key, challenge, expires_at_ms, return_to, timer_ref}
            )

            state
          end

        _ ->
          state
      end

    {:noreply, state}
  end

  defp new_entry_at_capacity?(state, key, purpose) do
    not :ets.member(state.table, key) and
      case capacity_for(state, purpose) do
        :infinity -> false
        capacity -> Map.get(state.purpose_counts, purpose, 0) >= capacity
      end
  end

  defp capacity_for(state, :console_login) do
    case state.console_login_capacity do
      capacity when is_integer(capacity) and capacity > 0 ->
        capacity

      _ ->
        configured_console_login_capacity()
    end
  end

  defp capacity_for(_state, _purpose), do: :infinity

  defp configured_console_login_capacity do
    case Application.get_env(
           :mcp,
           :console_login_challenge_capacity,
           @default_console_login_capacity
         ) do
      capacity when is_integer(capacity) and capacity > 0 -> capacity
      _invalid -> @default_console_login_capacity
    end
  end

  defp remove_existing_entry(state, key) do
    case :ets.take(state.table, key) do
      [{^key, _challenge, _expires_at_ms, _return_to, timer_ref}] ->
        cancel_timer(timer_ref)
        {_session_id, purpose} = key
        decrement_count(state, purpose)

      [] ->
        state
    end
  end

  defp increment_count(state, purpose) do
    update_in(state.purpose_counts, &Map.update(&1, purpose, 1, fn count -> count + 1 end))
  end

  defp decrement_count(state, purpose) do
    update_in(state.purpose_counts, fn counts ->
      case Map.get(counts, purpose, 0) do
        count when count > 1 -> Map.put(counts, purpose, count - 1)
        _ -> Map.delete(counts, purpose)
      end
    end)
  end

  defp cancel_timer(timer_ref) when is_reference(timer_ref) do
    _ = Process.cancel_timer(timer_ref, async: true, info: false)
    :ok
  end

  defp valid_key?(session_id, purpose),
    do:
      is_binary(session_id) and byte_size(session_id) >= 16 and byte_size(session_id) <= 128 and
        is_atom(purpose)

  defp local_inspector_uri?(%URI{
         scheme: nil,
         authority: nil,
         userinfo: nil,
         host: nil,
         port: nil,
         fragment: nil,
         path: path
       })
       when is_binary(path),
       do: Regex.match?(~r|\A/inspector(?:/[A-Za-z0-9_-]+)*\z|, path)

  defp local_inspector_uri?(_uri), do: false

  defp safe_bytes?(value) do
    not String.contains?(value, ["\\", "\r", "\n", "\0"])
  end

  # Store an atom, not an anonymous function, in the supervised production
  # process so umbrella coverage recompilation cannot leave a stale local fun.
  defp now(:monotonic_time_millisecond), do: System.monotonic_time(:millisecond)
  defp now(clock) when is_function(clock, 0), do: clock.()
end
