defmodule Mcp.Crm.DirectorySnapshot do
  @moduledoc """
  Short-lived, strict CardDAV snapshot shared by the private CRM workspace.

  The process stores at most 5,001 contacts from a fully successful
  `list_contacts_complete/1` result for five minutes by default. Errors and
  partial/invalid results are never cached. One supervised worker performs a
  cache miss while concurrent callers wait for that result; the GenServer
  remains responsive so invalidation never waits behind provider I/O. A
  configurable wall-clock deadline (60 seconds by default) terminates a stuck
  provider worker, fails every waiter with the same privacy-safe unavailable
  result, and leaves the next call free to retry. The public contact result
  contains bounded identity/contact-point fields, including the server-side UID
  join key, but no href, ETag, or other raw target data. A private target
  multimap shares the same TTL and generation and resolves only one unique safe
  href for an uncapped source.

  Successful CardDAV writes synchronously invalidate the snapshot. A
  privacy-safe digest of the active CardDAV configuration also prevents a
  snapshot fetched with old credentials from being reused after Settings are
  applied. CRM projections decide which bounded fields may enter LiveView state;
  the UID and private target map never become browser input or rendered copy.
  """
  use GenServer

  @default_ttl_ms 300_000
  @default_fetch_timeout_ms 60_000
  @capacity 5_001
  @max_identity_text 512
  @max_target_href_bytes 4_096
  @max_points_per_kind 32
  @task_supervisor __MODULE__.TaskSupervisor
  @unavailable "contact_directory_unavailable"

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc "Return the strict snapshot, optionally bypassing a still-fresh cache."
  @spec fetch(keyword()) :: {:ok, [map()], boolean()} | {:error, String.t()}
  def fetch(opts \\ []) when is_list(opts) do
    GenServer.call(__MODULE__, {:fetch, Keyword.get(opts, :force, false) == true}, :infinity)
  catch
    :exit, _ -> {:error, @unavailable}
  end

  @doc "Resolve one unique private CardDAV target from the strict snapshot."
  @spec resolve_contact_href(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def resolve_contact_href(uid, opts \\ [])

  def resolve_contact_href(uid, opts) when is_binary(uid) and is_list(opts) do
    with {:ok, uid} <- required_uid(uid) do
      GenServer.call(
        __MODULE__,
        {:resolve_contact_href, uid, Keyword.get(opts, :force, false) == true},
        :infinity
      )
    else
      _ -> target_unavailable()
    end
  catch
    :exit, _ -> unavailable()
  end

  def resolve_contact_href(_uid, _opts), do: target_unavailable()

  @doc "Synchronously discard the strict snapshot without waiting for provider I/O."
  @spec invalidate() :: :ok
  def invalidate do
    GenServer.call(__MODULE__, :invalidate)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(:ok), do: {:ok, empty_state(0)}

  @impl true
  def handle_call(:invalidate, _from, state) do
    {:reply, :ok, reset_generation(state)}
  end

  def handle_call({:fetch, force?}, from, state) do
    handle_snapshot_request(:fetch, force?, from, state)
  end

  def handle_call({:resolve_contact_href, uid, force?}, from, state) do
    handle_snapshot_request({:resolve_contact_href, uid}, force?, from, state)
  end

  defp handle_snapshot_request(request, force?, from, state) do
    source = Application.get_env(:mcp, :crm_workspace_contacts_module, Mcp.Contacts)
    key = configuration_key(source)
    state = if mismatched_key?(state, key), do: reset_generation(state), else: state

    cond do
      state.inflight != nil ->
        waiter = %{from: from, request: request}
        {:noreply, put_in(state.inflight.waiters, [waiter | state.inflight.waiters])}

      not force? and fresh?(state, key, ttl_ms()) ->
        {:reply, reply_from_state(request, state), state}

      true ->
        start_fetch(source, key, %{from: from, request: request}, state)
    end
  end

  @impl true
  def handle_info({ref, result}, %{inflight: %{ref: ref} = inflight} = state)
      when is_reference(ref) do
    cancel_fetch_timer(inflight)
    Process.demonitor(ref, [:flush])

    valid_generation? =
      inflight.generation == state.generation and
        inflight.key == configuration_key(inflight.source)

    normalized = if valid_generation?, do: normalize_result(result), else: unavailable()

    Enum.each(inflight.waiters, fn waiter ->
      GenServer.reply(waiter.from, reply_from_result(waiter.request, normalized))
    end)

    ttl = ttl_ms()

    next_state =
      case normalized do
        {:ok, contacts, source_truncated?, targets_by_uid, invalid_target_uids} when ttl > 0 ->
          %{
            state
            | contacts: contacts,
              source_truncated?: source_truncated?,
              targets_by_uid: targets_by_uid,
              invalid_target_uids: invalid_target_uids,
              key: inflight.key,
              inserted_at: now_ms(),
              inflight: nil
          }

        _ ->
          clear_cache(state)
      end

    {:noreply, next_state}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{inflight: %{ref: ref} = inflight} = state
      ) do
    cancel_fetch_timer(inflight)
    Enum.each(inflight.waiters, &GenServer.reply(&1.from, unavailable()))
    {:noreply, clear_cache(state)}
  end

  def handle_info(
        {:fetch_timeout, ref, generation},
        %{inflight: %{ref: ref, generation: generation} = inflight} = state
      ) do
    Process.demonitor(ref, [:flush])
    Process.exit(inflight.pid, :kill)
    Enum.each(inflight.waiters, &GenServer.reply(&1.from, unavailable()))
    {:noreply, clear_cache(state)}
  end

  def handle_info({_ref, _result}, state), do: {:noreply, state}
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}
  def handle_info({:fetch_timeout, _ref, _generation}, state), do: {:noreply, state}

  defp start_fetch(source, key, waiter, state) do
    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        strict_fetch(source)
      end)

    timer_ref =
      Process.send_after(
        self(),
        {:fetch_timeout, task.ref, state.generation},
        fetch_timeout_ms()
      )

    inflight = %{
      ref: task.ref,
      pid: task.pid,
      timer_ref: timer_ref,
      source: source,
      key: key,
      generation: state.generation,
      waiters: [waiter]
    }

    {:noreply, %{state | inflight: inflight}}
  catch
    _, _ -> {:reply, unavailable(), clear_cache(state)}
  end

  defp strict_fetch(source) do
    case source.list_contacts_complete(%{limit: @capacity}) do
      {:ok, contacts} when is_list(contacts) ->
        source_truncated? = length(contacts) >= @capacity

        contacts = Enum.take(contacts, @capacity)

        with {:ok, projected} <- project_contacts(contacts) do
          {targets_by_uid, invalid_target_uids} = private_targets(contacts)
          {:ok, projected, source_truncated?, targets_by_uid, invalid_target_uids}
        end

      _ ->
        unavailable()
    end
  rescue
    _ -> unavailable()
  catch
    _, _ -> unavailable()
  end

  defp normalize_result({:ok, contacts, source_truncated?, targets_by_uid, invalid_target_uids})
       when is_list(contacts) and is_boolean(source_truncated?) and is_map(targets_by_uid) and
              is_struct(invalid_target_uids, MapSet) do
    {:ok, Enum.take(contacts, @capacity), source_truncated?, targets_by_uid, invalid_target_uids}
  end

  defp normalize_result(_result), do: unavailable()

  defp project_contacts(contacts) do
    Enum.reduce_while(contacts, {:ok, []}, fn contact, {:ok, projected} ->
      case project_contact(contact) do
        {:ok, contact} -> {:cont, {:ok, [contact | projected]}}
        :error -> {:halt, unavailable()}
      end
    end)
    |> case do
      {:ok, projected} -> {:ok, Enum.reverse(projected)}
      error -> error
    end
  end

  defp project_contact(contact) when is_map(contact) do
    with {:ok, uid} <- required_uid(field(contact, "uid")) do
      {emails, emails_incomplete?} = bounded_locator_list(field(contact, "emails"))
      {phones, phones_incomplete?} = bounded_locator_list(field(contact, "phones"))
      {impps, impps_incomplete?} = bounded_endpoint_list(field(contact, "impps"))

      {social_profiles, social_profiles_incomplete?} =
        bounded_endpoint_list(field(contact, "social_profiles"))

      {:ok,
       %{
         "uid" => uid,
         "name" => bounded_optional_text(field(contact, "name")),
         "given_name" => bounded_optional_text(field(contact, "given_name")),
         "family_name" => bounded_optional_text(field(contact, "family_name")),
         "org" => bounded_optional_text(field(contact, "org")),
         "birthday" => bounded_optional_text(field(contact, "birthday")),
         "addressbook" => bounded_optional_text(field(contact, "addressbook")),
         "emails" => emails,
         "emails_incomplete" => emails_incomplete?,
         "phones" => phones,
         "phones_incomplete" => phones_incomplete?,
         "impps" => impps,
         "impps_incomplete" => impps_incomplete?,
         "social_profiles" => social_profiles,
         "social_profiles_incomplete" => social_profiles_incomplete?
       }}
    else
      _ -> :error
    end
  end

  defp project_contact(_contact), do: :error

  defp private_targets(contacts) do
    Enum.reduce(contacts, {%{}, MapSet.new()}, fn contact, {targets_by_uid, invalid_uids} ->
      uid = field(contact, "uid")
      href = field(contact, "href")

      case {required_uid(uid), private_target_href(href)} do
        {{:ok, uid}, {:ok, href}} ->
          {Map.update(targets_by_uid, uid, [href], &[href | &1]), invalid_uids}

        {{:ok, uid}, :missing} ->
          {targets_by_uid, MapSet.put(invalid_uids, uid)}

        {{:ok, uid}, :error} ->
          {targets_by_uid, MapSet.put(invalid_uids, uid)}

        _ ->
          {targets_by_uid, invalid_uids}
      end
    end)
    |> then(fn {targets_by_uid, invalid_uids} ->
      targets_by_uid =
        Map.new(targets_by_uid, fn {uid, hrefs} -> {uid, hrefs |> Enum.uniq() |> Enum.sort()} end)

      {targets_by_uid, invalid_uids}
    end)
  end

  defp private_target_href(nil), do: :missing

  defp private_target_href(value) when is_binary(value) do
    cond do
      value == "" -> :error
      byte_size(value) > @max_target_href_bytes -> :error
      not String.valid?(value) -> :error
      value != String.trim(value) -> :error
      Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) -> :error
      not safe_target_uri?(value) -> :error
      true -> {:ok, value}
    end
  end

  defp private_target_href(_value), do: :error

  defp safe_target_uri?(value) do
    case URI.parse(value) do
      %URI{scheme: scheme, host: host, fragment: nil}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      %URI{scheme: nil, host: nil, path: path, fragment: nil} when is_binary(path) ->
        String.starts_with?(path, "/")

      _uri ->
        false
    end
  end

  defp required_uid(value) when is_binary(value) do
    if String.valid?(value) do
      uid = String.trim(value)

      cond do
        uid == "" -> :error
        String.length(uid) > @max_identity_text -> :error
        Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) -> :error
        true -> {:ok, uid}
      end
    else
      :error
    end
  end

  defp required_uid(_value), do: :error

  defp bounded_locator_list(nil), do: {[], false}

  defp bounded_locator_list(values) when is_list(values) do
    source_incomplete? = length(values) > @max_points_per_kind

    {values, incomplete?} =
      values
      |> Enum.take(@max_points_per_kind)
      |> Enum.reduce({[], source_incomplete?}, fn value, {projected, incomplete?} ->
        case bounded_locator(value) do
          nil -> {projected, true}
          locator -> {[locator | projected], incomplete?}
        end
      end)

    {values |> Enum.reverse() |> Enum.uniq(), incomplete?}
  end

  defp bounded_locator_list(_values), do: {[], true}

  defp bounded_endpoint_list(nil), do: {[], false}

  defp bounded_endpoint_list(values) when is_list(values) do
    source_incomplete? = length(values) > @max_points_per_kind

    {endpoints, incomplete?} =
      values
      |> Enum.take(@max_points_per_kind)
      |> Enum.reduce({[], source_incomplete?}, fn
        endpoint, {projected_endpoints, incomplete?} when is_map(endpoint) ->
          {projected, endpoint_incomplete?} =
            Enum.reduce(~w(service username uri), {%{}, false}, fn key,
                                                                   {projected, incomplete?} ->
              case field(endpoint, key) do
                nil ->
                  {projected, incomplete?}

                value ->
                  case bounded_locator(value) do
                    nil -> {projected, true}
                    locator -> {Map.put(projected, key, locator), incomplete?}
                  end
              end
            end)

          if map_size(projected) == 0 do
            {projected_endpoints, true}
          else
            {[projected | projected_endpoints], incomplete? or endpoint_incomplete?}
          end

        _value, {projected_endpoints, _incomplete?} ->
          {projected_endpoints, true}
      end)

    {endpoints |> Enum.reverse() |> Enum.uniq(), incomplete?}
  end

  defp bounded_endpoint_list(_values), do: {[], true}

  defp bounded_locator(value) when is_binary(value) do
    if String.valid?(value) do
      locator = String.trim(value)

      cond do
        locator == "" -> nil
        String.length(locator) > @max_identity_text -> nil
        Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) -> nil
        true -> locator
      end
    else
      nil
    end
  end

  defp bounded_locator(_value), do: nil

  defp bounded_optional_text(value) when is_binary(value) do
    if String.valid?(value) do
      if Regex.match?(~r/[\p{Cc}\p{Cf}]/u, value) do
        nil
      else
        value
        |> String.trim()
        |> case do
          "" -> nil
          text -> String.slice(text, 0, @max_identity_text)
        end
      end
    else
      nil
    end
  end

  defp bounded_optional_text(_value), do: nil

  defp field(map, key) do
    Map.get(map, key) ||
      Enum.find_value(map, fn
        {map_key, value} when is_atom(map_key) ->
          if Atom.to_string(map_key) == key, do: value

        _ ->
          nil
      end)
  end

  defp reset_generation(state) do
    if inflight = state.inflight do
      cancel_fetch_timer(inflight)
      Process.demonitor(inflight.ref, [:flush])
      Process.exit(inflight.pid, :kill)
      Enum.each(inflight.waiters, &GenServer.reply(&1.from, unavailable()))
    end

    empty_state(state.generation + 1)
  end

  defp clear_cache(state) do
    %{
      state
      | contacts: nil,
        source_truncated?: false,
        targets_by_uid: %{},
        invalid_target_uids: MapSet.new(),
        key: nil,
        inserted_at: nil,
        inflight: nil
    }
  end

  defp mismatched_key?(%{key: key}, current) when not is_nil(key), do: key != current

  defp mismatched_key?(%{inflight: %{key: key}}, current), do: key != current
  defp mismatched_key?(_state, _current), do: false

  defp configuration_key(source) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({
        source,
        Application.get_env(:mcp, :carddav_base_url),
        Application.get_env(:mcp, :carddav_username),
        Application.get_env(:mcp, :carddav_password)
      })
    )
  end

  defp fresh?(%{contacts: contacts, key: key, inserted_at: inserted_at}, key, ttl)
       when is_list(contacts) and is_integer(inserted_at) and ttl > 0 do
    now_ms() - inserted_at <= ttl
  end

  defp fresh?(_state, _key, _ttl), do: false

  defp ttl_ms do
    case Application.get_env(:mcp, :crm_directory_snapshot_ttl_ms, @default_ttl_ms) do
      ttl when is_integer(ttl) and ttl > 0 -> ttl
      _ -> 0
    end
  end

  defp fetch_timeout_ms do
    case Application.get_env(
           :mcp,
           :crm_directory_snapshot_fetch_timeout_ms,
           @default_fetch_timeout_ms
         ) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @default_fetch_timeout_ms
    end
  end

  defp cancel_fetch_timer(%{timer_ref: timer_ref}) when is_reference(timer_ref) do
    Process.cancel_timer(timer_ref)
    :ok
  end

  defp cancel_fetch_timer(_inflight), do: :ok

  defp reply_from_result(:fetch, {:ok, contacts, source_truncated?, _targets, _invalid_uids}),
    do: {:ok, contacts, source_truncated?}

  defp reply_from_result(
         {:resolve_contact_href, uid},
         {:ok, _contacts, source_truncated?, targets_by_uid, invalid_target_uids}
       ) do
    resolve_target(uid, source_truncated?, targets_by_uid, invalid_target_uids)
  end

  defp reply_from_result(_request, {:error, _reason} = error), do: error

  defp reply_from_state(:fetch, state),
    do: {:ok, state.contacts, state.source_truncated?}

  defp reply_from_state({:resolve_contact_href, uid}, state) do
    resolve_target(uid, state.source_truncated?, state.targets_by_uid, state.invalid_target_uids)
  end

  defp resolve_target(_uid, true, _targets_by_uid, _invalid_target_uids),
    do: bounded()

  defp resolve_target(uid, false, targets_by_uid, invalid_target_uids) do
    case {MapSet.member?(invalid_target_uids, uid), Map.get(targets_by_uid, uid, [])} do
      {false, [href]} -> {:ok, href}
      _ -> target_unavailable()
    end
  end

  defp unavailable, do: {:error, @unavailable}
  defp bounded, do: {:error, "contact_directory_bounded"}
  defp target_unavailable, do: {:error, "contact_target_unavailable"}
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp empty_state(generation) do
    %{
      contacts: nil,
      source_truncated?: false,
      targets_by_uid: %{},
      invalid_target_uids: MapSet.new(),
      key: nil,
      inserted_at: nil,
      generation: generation,
      inflight: nil
    }
  end
end
