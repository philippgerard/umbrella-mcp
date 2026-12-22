defmodule Mcp.Security.InspectorGrants do
  @moduledoc """
  Server-side authority registry for active Inspector windows.

  The Console cookie carries the absolute deadline and credential identity so a
  LiveView can display it, but those signed fields are not sufficient authority:
  the exact tuple must also exist here under the rotated `console_session_id`.
  Revoking or rotating that id therefore invalidates copied old cookies despite
  the Console's otherwise stateless cookie session store.

  Entries are content-bound to their expiry messages. A timer from a replaced
  grant cannot delete its successor, and a node restart fails closed by dropping
  all grants.
  """
  use GenServer

  @type credential_row_id :: pos_integer()

  def start_link(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, opts)
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @doc "Register the exact authority tuple for a rotated Console session id."
  @spec grant(String.t(), integer(), String.t(), credential_row_id()) ::
          :ok | {:error, :invalid_grant}
  def grant(console_session_id, access_until, credential_id, credential_row_id),
    do:
      grant(
        __MODULE__,
        console_session_id,
        access_until,
        credential_id,
        credential_row_id
      )

  @doc false
  def grant(server, console_session_id, access_until, credential_id, credential_row_id) do
    if valid_tuple?(console_session_id, access_until, credential_id, credential_row_id) do
      GenServer.call(
        server,
        {:grant, console_session_id, access_until, credential_id, credential_row_id}
      )
    else
      {:error, :invalid_grant}
    end
  end

  @doc "Check the cookie tuple against live server-side authority without extending it."
  @spec valid?(String.t(), integer(), String.t(), credential_row_id(), integer()) :: boolean()
  def valid?(
        console_session_id,
        access_until,
        credential_id,
        credential_row_id,
        checked_at \\ System.system_time(:second)
      ),
      do:
        valid?(
          __MODULE__,
          console_session_id,
          access_until,
          credential_id,
          credential_row_id,
          checked_at
        )

  @doc false
  def valid?(
        server,
        console_session_id,
        access_until,
        credential_id,
        credential_row_id,
        checked_at
      ) do
    if valid_tuple?(console_session_id, access_until, credential_id, credential_row_id) and
         is_integer(checked_at) do
      GenServer.call(
        server,
        {:valid?, console_session_id, access_until, credential_id, credential_row_id, checked_at}
      )
    else
      false
    end
  end

  @doc "Revoke any Inspector authority held by this Console session id."
  @spec revoke(String.t()) :: :ok
  def revoke(console_session_id), do: revoke(__MODULE__, console_session_id)

  @doc false
  def revoke(server, console_session_id) do
    if valid_session_id?(console_session_id) do
      GenServer.call(server, {:revoke, console_session_id})
    else
      :ok
    end
  end

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, :system_time_second)
    table = :ets.new(__MODULE__, [:set, :private, read_concurrency: true])
    {:ok, %{clock: clock, table: table}}
  end

  @impl true
  def handle_call(
        {:grant, session_id, access_until, credential_id, credential_row_id},
        _from,
        state
      ) do
    grant = {access_until, credential_id, credential_row_id}
    :ets.insert(state.table, {session_id, grant})
    schedule_expiry(session_id, grant, now(state.clock))
    {:reply, :ok, state}
  end

  def handle_call(
        {:valid?, session_id, access_until, credential_id, credential_row_id, checked_at},
        _from,
        state
      ) do
    expected = {access_until, credential_id, credential_row_id}

    valid =
      case :ets.lookup(state.table, session_id) do
        [{^session_id, ^expected}] when access_until > checked_at ->
          true

        [{^session_id, ^expected}] ->
          :ets.delete(state.table, session_id)
          false

        _ ->
          false
      end

    {:reply, valid, state}
  end

  def handle_call({:revoke, session_id}, _from, state) do
    :ets.delete(state.table, session_id)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:expire, session_id, grant}, state) do
    case :ets.lookup(state.table, session_id) do
      [{^session_id, ^grant}] ->
        {access_until, _credential_id, _credential_row_id} = grant

        if access_until <= now(state.clock) do
          :ets.delete(state.table, session_id)
        else
          schedule_expiry(session_id, grant, now(state.clock))
        end

      _ ->
        :ok
    end

    {:noreply, state}
  end

  defp schedule_expiry(session_id, {access_until, _credential_id, _row_id} = grant, now) do
    delay_ms = max(access_until - now, 0) * 1_000
    Process.send_after(self(), {:expire, session_id, grant}, delay_ms)
  end

  defp valid_tuple?(session_id, access_until, credential_id, credential_row_id) do
    valid_session_id?(session_id) and is_integer(access_until) and is_binary(credential_id) and
      byte_size(credential_id) > 0 and byte_size(credential_id) <= 1_024 and
      is_integer(credential_row_id) and credential_row_id > 0
  end

  defp valid_session_id?(session_id),
    do: is_binary(session_id) and byte_size(session_id) >= 16 and byte_size(session_id) <= 128

  # Store an atom, not an anonymous function, in the supervised production
  # process so umbrella coverage recompilation cannot leave a stale local fun.
  defp now(:system_time_second), do: System.system_time(:second)
  defp now(clock) when is_function(clock, 0), do: clock.()
end
