defmodule Mcp.Security.SecretRevealGrants do
  @moduledoc """
  Ephemeral, value-free authority for recovering the stored Beeper ingest token.

  A Settings LiveView prepares a grant for the exact pending-action row, catalog
  key, secret revision, rotated Console session, and originating process. Fresh
  passkey execution changes that grant from `prepared` to `authorized`. Only the
  recorded origin process may then claim a fresh redemption capability, and an
  authenticated controller must present that capability to redeem the grant
  once. Plaintext secret bytes never enter this process.

  Grants use private ETS, monitor the originating LiveView, and are
  content-bound to their expiry messages. Disconnect, logout/session rotation,
  expiry, redemption, or a node restart therefore fails closed.
  """
  use GenServer

  @prepared_ttl_seconds 120
  @authorized_ttl_seconds 30
  @default_capacity 128
  @binding_domain "mcp.secret-reveal.session.v1\0"
  @capability_domain "mcp.secret-reveal.redemption.v1\0"
  @uuid_re ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
  @revision_re ~r/\A[A-Za-z0-9_-]{32,128}\z/
  @capability_re ~r/\A[A-Za-z0-9_-]{43}\z/
  @empty_digest <<0::256>>

  def start_link(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, opts)
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @doc "Prepare value-free authority for one newly staged reveal request."
  def prepare(request_id, console_session_id, context, key, expected_revision, origin_pid),
    do:
      prepare(
        __MODULE__,
        request_id,
        console_session_id,
        context,
        key,
        expected_revision,
        origin_pid
      )

  @doc false
  def prepare(
        server,
        request_id,
        console_session_id,
        context,
        key,
        expected_revision,
        origin_pid
      ) do
    with {:ok, binding} <- session_binding(console_session_id),
         true <- valid_request?(request_id, context, key, expected_revision, origin_pid) do
      GenServer.call(
        server,
        {:prepare, request_id, binding, context, key, expected_revision, origin_pid}
      )
    else
      _ -> {:error, :invalid_grant}
    end
  end

  @doc "Require the prepared row, same Console session, and live origin before approval."
  def preflight(request_id, console_session_id),
    do: preflight(__MODULE__, request_id, console_session_id)

  @doc false
  def preflight(server, request_id, console_session_id) do
    with true <- valid_request_id?(request_id),
         {:ok, binding} <- session_binding(console_session_id) do
      GenServer.call(server, {:preflight, request_id, binding})
    else
      _ -> {:error, :reveal_unavailable}
    end
  end

  @doc "Authorize the exact prepared grant after fresh-passkey confirmation."
  def authorize(request_id, console_session_id, context, key, expected_revision),
    do:
      authorize(
        __MODULE__,
        request_id,
        console_session_id,
        context,
        key,
        expected_revision
      )

  @doc false
  def authorize(server, request_id, console_session_id, context, key, expected_revision) do
    with true <-
           valid_request_id?(request_id) and valid_metadata?(context, key, expected_revision),
         {:ok, binding} <- session_binding(console_session_id) do
      GenServer.call(
        server,
        {:authorize, request_id, binding, context, key, expected_revision}
      )
    else
      _ -> {:error, :reveal_unavailable}
    end
  end

  @doc "Claim one redemption capability from the recorded authorized origin process."
  def claim_delivery(request_id), do: claim_delivery(__MODULE__, request_id)

  @doc false
  def claim_delivery(server, request_id) do
    if valid_request_id?(request_id) do
      GenServer.call(server, {:claim_delivery, request_id})
    else
      {:error, :not_found}
    end
  end

  @doc "Atomically redeem one authorized grant with its origin-only capability."
  def redeem(request_id, console_session_id, capability),
    do: redeem(__MODULE__, request_id, console_session_id, capability)

  @doc false
  def redeem(server, request_id, console_session_id, capability) do
    with true <- valid_request_id?(request_id),
         {:ok, binding} <- session_binding(console_session_id),
         true <- valid_capability?(capability) do
      GenServer.call(server, {:redeem, request_id, binding, capability})
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Revoke every reveal grant bound to a raw Console session id."
  def revoke_console_session(console_session_id),
    do: revoke_console_session(__MODULE__, console_session_id)

  @doc false
  def revoke_console_session(server, console_session_id) do
    case session_binding(console_session_id) do
      {:ok, binding} -> GenServer.call(server, {:revoke, binding})
      {:error, :invalid_session} -> :ok
    end
  end

  @doc "Prepared grant lifetime; reveal approvals use the same pending-row TTL."
  def prepared_ttl_seconds, do: @prepared_ttl_seconds

  @doc "Maximum client-memory delivery window after approval."
  def authorized_ttl_seconds, do: @authorized_ttl_seconds

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, :monotonic_time_second)
    prepared_ttl = Keyword.get(opts, :prepared_ttl_seconds, @prepared_ttl_seconds)
    authorized_ttl = Keyword.get(opts, :authorized_ttl_seconds, @authorized_ttl_seconds)
    capacity = Keyword.get(opts, :capacity, @default_capacity)
    table = :ets.new(__MODULE__, [:set, :private])

    {:ok,
     %{
       clock: clock,
       prepared_ttl: prepared_ttl,
       authorized_ttl: authorized_ttl,
       capacity: capacity,
       table: table,
       monitors: %{}
     }}
  end

  @impl true
  def handle_call(
        {:prepare, request_id, binding, context, key, expected_revision, origin_pid},
        _from,
        state
      ) do
    now = now(state.clock)
    state = prune_expired(state, now)

    cond do
      :ets.member(state.table, request_id) ->
        {:reply, {:error, :duplicate}, state}

      :ets.info(state.table, :size) >= state.capacity ->
        {:reply, {:error, :capacity}, state}

      not live_process?(origin_pid) ->
        {:reply, {:error, :origin_disconnected}, state}

      true ->
        monitor_ref = Process.monitor(origin_pid)
        expires_at = now + state.prepared_ttl

        grant = %{
          status: :prepared,
          session_binding: binding,
          context: context,
          key: key,
          expected_revision: expected_revision,
          origin_pid: origin_pid,
          monitor_ref: monitor_ref,
          expires_at: expires_at,
          expiry_nonce: :crypto.strong_rand_bytes(16)
        }

        :ets.insert(state.table, {request_id, grant})
        schedule_expiry(request_id, grant, now)

        {:reply, :ok, %{state | monitors: Map.put(state.monitors, monitor_ref, request_id)}}
    end
  end

  def handle_call({:preflight, request_id, binding}, _from, state) do
    {reply, state} =
      with_grant(state, request_id, fn grant, state ->
        if grant.status == :prepared and grant.session_binding == binding and
             live_process?(grant.origin_pid) do
          {:ok, :ok, state}
        else
          {:error, {:error, :reveal_unavailable}, state}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call(
        {:authorize, request_id, binding, context, key, expected_revision},
        _from,
        state
      ) do
    {reply, state} =
      with_grant(state, request_id, fn grant, state ->
        if grant.status == :prepared and grant.session_binding == binding and
             grant.context == context and grant.key == key and
             grant.expected_revision == expected_revision and live_process?(grant.origin_pid) do
          now = now(state.clock)

          authorized = %{
            grant
            | status: :authorized,
              expires_at: now + state.authorized_ttl,
              expiry_nonce: :crypto.strong_rand_bytes(16)
          }

          authorized =
            Map.merge(authorized, %{delivery_released?: false, redemption_digest: nil})

          :ets.insert(state.table, {request_id, authorized})
          schedule_expiry(request_id, authorized, now)

          {:ok,
           {:ok,
            %{
              request_id: request_id,
              expires_in_seconds: state.authorized_ttl
            }}, state}
        else
          {:error, {:error, :reveal_unavailable}, state}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:claim_delivery, request_id}, {caller_pid, _tag}, state) do
    {reply, state} =
      with_grant(state, request_id, fn grant, state ->
        if grant.status == :authorized and grant.origin_pid == caller_pid and
             not Map.get(grant, :delivery_released?, false) and live_process?(caller_pid) do
          capability = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

          released = %{
            grant
            | delivery_released?: true,
              redemption_digest: redemption_digest(request_id, grant.session_binding, capability)
          }

          :ets.insert(state.table, {request_id, released})

          {:ok, {:ok, capability}, state}
        else
          {:error, {:error, :not_found}, state}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:redeem, request_id, binding, capability}, _from, state) do
    {reply, state} =
      with_grant(state, request_id, fn grant, state ->
        expected_digest = Map.get(grant, :redemption_digest) || @empty_digest
        actual_digest = redemption_digest(request_id, binding, capability)
        session_matches? = secure_equal(grant.session_binding, binding)
        capability_matches? = secure_equal(expected_digest, actual_digest)

        if grant.status == :authorized and Map.get(grant, :delivery_released?, false) and
             session_matches? and capability_matches? and live_process?(grant.origin_pid) do
          state = drop_grant(state, request_id, grant)

          {:ok,
           {:ok,
            %{
              context: grant.context,
              key: grant.key,
              expected_revision: grant.expected_revision
            }}, state}
        else
          {:error, {:error, :not_found}, state}
        end
      end)

    {:reply, reply, state}
  end

  def handle_call({:revoke, binding}, _from, state) do
    state =
      state.table
      |> :ets.tab2list()
      |> Enum.reduce(state, fn
        {request_id, %{session_binding: ^binding} = grant}, acc ->
          drop_grant(acc, request_id, grant)

        _, acc ->
          acc
      end)

    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, monitor_ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, monitor_ref) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {request_id, monitors} ->
        :ets.delete(state.table, request_id)
        {:noreply, %{state | monitors: monitors}}
    end
  end

  def handle_info({:expire, request_id, expiry_nonce}, state) do
    state =
      case :ets.lookup(state.table, request_id) do
        [{^request_id, %{expiry_nonce: ^expiry_nonce} = grant}] ->
          if grant.expires_at <= now(state.clock) do
            drop_grant(state, request_id, grant)
          else
            schedule_expiry(request_id, grant, now(state.clock))
            state
          end

        _ ->
          state
      end

    {:noreply, state}
  end

  defp with_grant(state, request_id, fun) do
    now = now(state.clock)

    case :ets.lookup(state.table, request_id) do
      [{^request_id, grant}] when grant.expires_at > now ->
        case fun.(grant, state) do
          {:ok, reply, next_state} -> {reply, next_state}
          {:error, reply, next_state} -> {reply, next_state}
        end

      [{^request_id, grant}] ->
        {{:error, :expired}, drop_grant(state, request_id, grant)}

      [] ->
        {{:error, :not_found}, state}
    end
  end

  defp prune_expired(state, now) do
    state.table
    |> :ets.tab2list()
    |> Enum.reduce(state, fn {request_id, grant}, acc ->
      if grant.expires_at <= now,
        do: drop_grant(acc, request_id, grant),
        else: acc
    end)
  end

  defp drop_grant(state, request_id, grant) do
    :ets.delete(state.table, request_id)
    Process.demonitor(grant.monitor_ref, [:flush])
    %{state | monitors: Map.delete(state.monitors, grant.monitor_ref)}
  end

  defp schedule_expiry(request_id, grant, now) do
    delay_ms = max(grant.expires_at - now, 0) * 1_000
    Process.send_after(self(), {:expire, request_id, grant.expiry_nonce}, delay_ms)
  end

  defp redemption_digest(request_id, binding, capability) do
    :crypto.hash(
      :sha256,
      @capability_domain <> request_id <> <<0>> <> binding <> <<0>> <> capability
    )
  end

  defp secure_equal(left, right)
       when is_binary(left) and is_binary(right) and byte_size(left) == byte_size(right),
       do: Plug.Crypto.secure_compare(left, right)

  defp secure_equal(_left, _right), do: false

  defp session_binding(console_session_id) do
    if valid_session_id?(console_session_id) do
      binding =
        :crypto.hash(:sha256, @binding_domain <> console_session_id)
        |> Base.url_encode64(padding: false)

      {:ok, binding}
    else
      {:error, :invalid_session}
    end
  end

  defp valid_request?(request_id, context, key, expected_revision, origin_pid) do
    valid_request_id?(request_id) and valid_metadata?(context, key, expected_revision) and
      is_pid(origin_pid)
  end

  defp valid_metadata?(context, key, expected_revision),
    do:
      valid_name?(context) and valid_name?(key) and is_binary(expected_revision) and
        Regex.match?(@revision_re, expected_revision)

  defp valid_request_id?(request_id),
    do: is_binary(request_id) and Regex.match?(@uuid_re, request_id)

  defp valid_capability?(capability),
    do: is_binary(capability) and Regex.match?(@capability_re, capability)

  defp valid_name?(value),
    do:
      is_binary(value) and byte_size(value) > 0 and byte_size(value) <= 128 and
        String.valid?(value)

  defp valid_session_id?(session_id),
    do: is_binary(session_id) and byte_size(session_id) >= 16 and byte_size(session_id) <= 128

  defp live_process?(pid), do: is_pid(pid) and not is_nil(Process.info(pid, :status))

  # Keep an atom in supervised production state so coverage recompilation cannot
  # leave a stale anonymous function in the long-lived process.
  defp now(:monotonic_time_second), do: System.monotonic_time(:second)
  defp now(clock) when is_function(clock, 0), do: clock.()
end
