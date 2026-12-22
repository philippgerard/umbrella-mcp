defmodule Mcp.Persona do
  @moduledoc """
  Persisted simulated daily state for logical project agents.

  The explicit project-agent id (`health`, `coaching`, `finance`, `shopping`, or
  another canonical slug) is the state boundary. OAuth subjects and client ids
  remain authorization/audit identities and never select the persona. New days
  use a factorized V2 composition with persisted episode planning; existing V1
  days remain V1. Four stored phases plus typed, expiring rituals and explicit
  signal markers produce the current effective presentation state.
  """

  import Ecto.Query
  require Logger

  alias Mcp.AgentId

  alias Mcp.Persona.{
    Catalog,
    DailyComposition,
    DailyState,
    EpisodeChapter,
    Generator,
    Profile,
    Ritual,
    SessionStyle,
    Signal
  }

  alias Mcp.Persona.V2.{Behavior, EpisodeScheduler}
  alias Mcp.Persona.V2.Catalog, as: V2Catalog
  alias Mcp.Repos.Persona, as: Repo

  @v1_schema_version 1
  @v2_schema_version 2
  @current_agents_limit 100

  @hard_invariants [
    "accuracy",
    "safety",
    "task_completion",
    "authority_boundaries",
    "respect"
  ]

  @doc "Return today's persisted and currently projected state for `agent_id`."
  def get_today(agent_id, opts \\ []) do
    with {:ok, agent_id} <- validate_agent(agent_id),
         {:ok, clock} <- clock(opts),
         {:ok, {profile, state}} <- ensure_daily(agent_id, clock) do
      {:ok, present(profile, state, clock)}
    end
  rescue
    error in [DBConnection.ConnectionError, Jason.DecodeError, Ecto.InvalidChangesetError] ->
      Logger.error("Persona state is unavailable", error_type: inspect(error.__struct__))
      {:error, "persona state unavailable"}
  end

  @doc """
  Return the current projected Persona for up to 100 known logical agents.

  The known set is the union of code-owned profile ids and persisted Persona
  profiles. Missing current days are materialized sequentially using one shared
  clock snapshot. Non-canonical adopted profile ids are ignored. A broken
  individual agent is represented as unavailable rather than failing the
  complete Console read model.
  """
  def list_current_agents(opts \\ []) do
    with {:ok, clock} <- clock(opts),
         {:ok, persisted_agent_ids} <- persisted_agent_ids() do
      catalog_agent_ids = Catalog.built_in_agent_ids()
      catalog_agent_set = MapSet.new(catalog_agent_ids)

      custom_agent_ids =
        persisted_agent_ids
        |> Enum.reject(&MapSet.member?(catalog_agent_set, &1))
        |> Enum.sort()

      all_agent_ids = catalog_agent_ids ++ custom_agent_ids
      selected_agent_ids = Enum.take(all_agent_ids, @current_agents_limit)
      total = length(all_agent_ids)

      agents =
        Enum.map(
          selected_agent_ids,
          &current_agent_entry(&1, catalog_agent_set, clock)
        )

      {:ok,
       %{
         "as_of" => iso8601(clock.unix),
         "date" => clock.local_date,
         "timezone" => clock.timezone,
         "agents" => agents,
         "returned" => length(agents),
         "total" => total,
         "limit" => @current_agents_limit,
         "truncated" => total > @current_agents_limit,
         "omitted" => max(total - length(agents), 0)
       }}
    end
  end

  @doc "List the typed rituals accepted by `perform_ritual/4`."
  def list_rituals do
    %{
      "rituals" =>
        Enum.map(Catalog.rituals(), fn ritual ->
          %{
            "code" => ritual["code"],
            "label" => ritual["label"],
            "description" => ritual["text"],
            "duration_minutes" => ritual["duration_minutes"],
            "effect" => ritual["modifiers"],
            "instruction" => ritual["instruction"]
          }
        end),
      "stacking" => "The same ritual does not stack; all simultaneous ritual deltas are capped.",
      "fictional" => true
    }
  end

  @doc "List the fixed, typed context signals accepted by `record_signal/6`."
  def list_signals do
    %{
      "signals" => Mcp.Persona.V2.Catalog.signal_catalog(),
      "source_contract" =>
        "Signals are explicit Persona-local markers. They are never inferred from conversation text or read automatically from provider contexts.",
      "stacking" =>
        "Only the newest active bucket per signal family applies; all simultaneous signal deltas are capped.",
      "fictional" => true
    }
  end

  @doc """
  Perform a typed ritual and return the updated current persona.

  `caller` is the privacy-safe map returned by `Mcp.Observation.caller/1`.
  `client_request_id` makes retries idempotent for that authenticated caller.
  """
  def perform_ritual(agent_id, ritual_code, caller, client_request_id, opts \\ []) do
    with {:ok, agent_id} <- validate_agent(agent_id),
         {:ok, ritual_definition} <- fetch_ritual(ritual_code),
         {:ok, request_id} <- Mcp.Observation.request_id(client_request_id),
         {:ok, clock} <- clock(opts),
         {:ok, {operation, ritual}} <-
           persist_ritual(agent_id, ritual_definition, caller, request_id, clock),
         {:ok, persona} <- get_today(agent_id, now: clock.utc, timezone: clock.timezone) do
      {:ok,
       %{
         "operation" => operation,
         "ritual" => present_ritual(ritual),
         "persona" => persona
       }}
    end
  rescue
    error in [DBConnection.ConnectionError, Jason.DecodeError, Ecto.InvalidChangesetError] ->
      Logger.error("Persona ritual is unavailable", error_type: inspect(error.__struct__))
      {:error, "persona ritual unavailable"}
  end

  @doc """
  Record one typed, expiring Persona-local context signal.

  The caller selects only a catalog family and bucket. No free-form text or
  external provider payload is accepted. `client_request_id` is source-bound
  and makes retries idempotent.
  """
  def record_signal(
        agent_id,
        signal_family,
        signal_bucket,
        caller,
        client_request_id,
        opts \\ []
      ) do
    with {:ok, agent_id} <- validate_agent(agent_id),
         {:ok, definition} <- fetch_signal(signal_family, signal_bucket),
         {:ok, request_id} <- Mcp.Observation.request_id(client_request_id),
         {:ok, clock} <- clock(opts),
         {:ok, {operation, signal}} <-
           persist_signal(agent_id, definition, caller, request_id, clock),
         {:ok, persona} <- get_today(agent_id, now: clock.utc, timezone: clock.timezone) do
      {:ok,
       %{
         "operation" => operation,
         "signal" => present_signal(signal, clock.unix),
         "persona" => persona
       }}
    end
  rescue
    error in [DBConnection.ConnectionError, Jason.DecodeError, Ecto.InvalidChangesetError] ->
      Logger.error("Persona signal is unavailable", error_type: inspect(error.__struct__))
      {:error, "persona signal unavailable"}
  end

  defdelegate resolve_agent(agent_id, subject \\ nil), to: AgentId, as: :resolve
  defdelegate validate_agent(agent_id), to: AgentId, as: :validate

  defp persisted_agent_ids do
    {agent_ids, ignored_count} =
      Repo.all(from(p in Profile, select: p.agent_id))
      |> Enum.reduce({[], 0}, fn persisted_id, {agent_ids, ignored_count} ->
        case AgentId.validate(persisted_id) do
          {:ok, agent_id} -> {[agent_id | agent_ids], ignored_count}
          {:error, _reason} -> {agent_ids, ignored_count + 1}
        end
      end)

    if ignored_count > 0 do
      Logger.warning("Ignored non-canonical Persona profile ids",
        ignored_count: ignored_count
      )
    end

    {:ok, Enum.reverse(agent_ids)}
  rescue
    error in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("Persona agent catalog is unavailable",
        error_type: inspect(error.__struct__)
      )

      {:error, "persona agent catalog unavailable"}
  end

  defp current_agent_entry(agent_id, catalog_agent_set, clock) do
    catalog_profile = MapSet.member?(catalog_agent_set, agent_id)

    case get_today(agent_id, now: clock.utc, timezone: clock.timezone) do
      {:ok, persona} ->
        %{
          "agent" => agent_id,
          "catalog_profile" => catalog_profile,
          "status" => "ready",
          "persona" => persona
        }

      {:error, _reason} ->
        unavailable_agent_entry(agent_id, catalog_profile)
    end
  rescue
    error ->
      Logger.error("Persona agent is unavailable in the current-agent listing",
        agent_id: agent_id,
        error_type: inspect(error.__struct__)
      )

      unavailable_agent_entry(agent_id, MapSet.member?(catalog_agent_set, agent_id))
  catch
    kind, _reason ->
      Logger.error("Persona agent is unavailable in the current-agent listing",
        agent_id: agent_id,
        failure_kind: inspect(kind)
      )

      unavailable_agent_entry(agent_id, MapSet.member?(catalog_agent_set, agent_id))
  end

  defp unavailable_agent_entry(agent_id, catalog_profile) do
    %{
      "agent" => agent_id,
      "catalog_profile" => catalog_profile,
      "status" => "unavailable",
      "reason" => "persona state unavailable"
    }
  end

  defp ensure_daily(agent_id, clock) do
    profile = Repo.get(Profile, agent_id)
    state = daily_state(agent_id, clock.local_date)

    if profile_current?(profile, agent_id) and match?(%DailyState{}, state) do
      {:ok, {profile, state}}
    else
      Repo.transaction(
        fn ->
          profile = ensure_profile!(agent_id, clock.unix)
          state = daily_state(agent_id, clock.local_date) || insert_v2_daily!(profile, clock)
          {profile, state}
        end,
        mode: :immediate
      )
    end
  end

  defp daily_state(agent_id, local_date) do
    Repo.one(
      from(s in DailyState,
        where: s.agent_id == ^agent_id and s.local_date == ^local_date
      )
    )
  end

  defp insert_v2_daily!(profile, clock) do
    local_date = Date.from_iso8601!(clock.local_date)
    public_profile = profile_map(profile)
    chapter = ensure_episode_chapter!(profile.agent_id, local_date, clock.unix)
    episode = EpisodeScheduler.project(chapter, local_date)
    history = v2_history(profile.agent_id, local_date)

    generated =
      Mcp.Persona.V2.Generator.generate(
        profile.agent_id,
        local_date,
        public_profile,
        history,
        episode,
        previous_axes: previous_axes(profile.agent_id, local_date)
      )

    archetype = generated["archetype"]

    attrs = %{
      agent_id: profile.agent_id,
      local_date: clock.local_date,
      timezone: clock.timezone,
      seed: generated["seed"],
      generator_version: generated["generator_version"],
      archetype_code: archetype["code"],
      headline: archetype["label"],
      self_report: archetype["text"],
      archetype_json: Jason.encode!(archetype),
      axes_json: Jason.encode!(generated["axes"]),
      phases_json: Jason.encode!(generated["phases"]),
      carryover_json: Jason.encode!(generated["carryover"]),
      generated_at: clock.unix,
      inserted_at: clock.unix,
      updated_at: clock.unix
    }

    state =
      %DailyState{}
      |> DailyState.changeset(attrs)
      |> Repo.insert!()

    %DailyComposition{}
    |> DailyComposition.changeset(%{
      daily_state_id: state.id,
      agent_id: profile.agent_id,
      local_date: clock.local_date,
      schema_version: @v2_schema_version,
      catalog_version: generated["catalog_version"],
      scheduler_version: generated["scheduler_version"],
      facets_json: Jason.encode!(generated["facets"]),
      episode_json: Jason.encode!(generated["episode"]),
      combination_fingerprint: generated["fingerprint"],
      selection_trace_json:
        Jason.encode!(
          Map.put(
            generated["selection_trace"],
            "intrinsic_influences",
            generated["intrinsic_influences"]
          )
        ),
      inserted_at: clock.unix
    })
    |> Repo.insert!()

    state
  end

  defp previous_axes(agent_id, local_date) do
    previous_date = local_date |> Date.add(-1) |> Date.to_iso8601()

    Repo.one(
      from(s in DailyState,
        where: s.agent_id == ^agent_id and s.local_date == ^previous_date,
        select: s.axes_json
      )
    )
    |> decode_optional()
  end

  defp v2_history(agent_id, local_date) do
    earliest = local_date |> Date.add(-90) |> Date.to_iso8601()
    current = Date.to_iso8601(local_date)

    Repo.all(
      from(c in DailyComposition,
        join: s in DailyState,
        on: s.id == c.daily_state_id,
        where: s.agent_id == ^agent_id and s.local_date < ^current and s.local_date >= ^earliest,
        order_by: [desc: s.local_date],
        limit: 90,
        select: {s.local_date, c.facets_json, c.combination_fingerprint}
      )
    )
    |> Enum.map(fn {date, facets_json, fingerprint} ->
      %{
        "local_date" => date,
        "facets" => Jason.decode!(facets_json),
        "fingerprint" => fingerprint
      }
    end)
  end

  defp ensure_episode_chapter!(agent_id, local_date, now) do
    plan = EpisodeScheduler.plan(agent_id, local_date)

    case Repo.one(
           from(c in EpisodeChapter,
             where: c.agent_id == ^agent_id and c.chapter_index == ^plan["chapter_index"],
             limit: 1
           )
         ) do
      %EpisodeChapter{} = chapter ->
        chapter

      nil ->
        %EpisodeChapter{}
        |> EpisodeChapter.changeset(%{
          agent_id: agent_id,
          chapter_index: plan["chapter_index"],
          episode_code: plan["episode_code"],
          starts_on: plan["starts_on"],
          ends_on: plan["ends_on"],
          seed: plan["seed"],
          generator_version: plan["generator_version"],
          catalog_version: plan["catalog_version"],
          definition_json: Jason.encode!(plan["definition"]),
          stages_json: Jason.encode!(plan["stages"]),
          inserted_at: now
        })
        |> Repo.insert!()
    end
  end

  defp ensure_profile!(agent_id, now) do
    catalog_profile = Catalog.profile(agent_id)

    case Repo.get(Profile, agent_id) do
      nil ->
        catalog_profile
        |> profile_attrs(agent_id, now)
        |> then(&Profile.changeset(%Profile{}, &1))
        |> Repo.insert!()

      %Profile{} = profile ->
        if profile.profile_version == catalog_profile["profile_version"] do
          profile
        else
          catalog_profile
          |> profile_attrs(agent_id, now)
          |> Map.put(:inserted_at, profile.inserted_at)
          |> then(&Profile.changeset(profile, &1))
          |> Repo.update!()
        end
    end
  end

  defp profile_current?(%Profile{} = profile, agent_id),
    do: profile.profile_version == Catalog.profile(agent_id)["profile_version"]

  defp profile_current?(_profile, _agent_id), do: false

  defp profile_attrs(profile, agent_id, now) do
    %{
      agent_id: agent_id,
      display_name: profile["display_name"],
      role_code: profile["role_code"],
      profile_version: profile["profile_version"],
      baseline_json: Jason.encode!(profile["baseline"]),
      expression_json: Jason.encode!(profile["expression"]),
      inserted_at: now,
      updated_at: now
    }
  end

  defp persist_ritual(agent_id, definition, caller, request_id, clock) do
    source = Map.get(caller, "source") || "mcp:unknown"

    Repo.transaction(
      fn ->
        _profile = ensure_profile!(agent_id, clock.unix)

        case ritual_by_request(source, request_id) do
          %Ritual{} = existing ->
            if existing.agent_id == agent_id and
                 existing.ritual_code == definition["code"] do
              {"existing", existing}
            else
              Repo.rollback("client_request_id was already used for a different persona ritual")
            end

          nil ->
            active = active_ritual_by_code(agent_id, definition["code"], clock.unix)
            {operation, performed_at, expires_at} = ritual_window(active, definition, clock.unix)

            attrs = %{
              agent_id: agent_id,
              ritual_code: definition["code"],
              source: source,
              client_request_id: request_id,
              local_date: clock.local_date,
              performed_at: performed_at,
              expires_at: expires_at,
              definition_json: Jason.encode!(definition),
              modifiers_json: Jason.encode!(definition["modifiers"]),
              narrative: definition["text"],
              inserted_at: clock.unix
            }

            inserted =
              %Ritual{}
              |> Ritual.changeset(attrs)
              |> Repo.insert!()

            {operation, inserted}
        end
      end,
      mode: :immediate
    )
  end

  defp persist_signal(agent_id, definition, caller, request_id, clock) do
    source = Map.get(caller, "source") || "mcp:unknown"
    definition = materialize_signal_definition(definition, agent_id, request_id)
    signal_code = definition["signal_code"]

    Repo.transaction(
      fn ->
        _profile = ensure_profile!(agent_id, clock.unix)

        case signal_by_request(source, request_id) do
          %Signal{} = existing ->
            if existing.agent_id == agent_id and existing.signal_code == signal_code do
              {"existing", existing}
            else
              Repo.rollback("client_request_id was already used for a different persona signal")
            end

          nil ->
            operation =
              if active_signal_family(agent_id, definition["family"], clock.unix),
                do: "replaced",
                else: "inserted"

            attrs = %{
              agent_id: agent_id,
              signal_code: signal_code,
              source: source,
              client_request_id: request_id,
              occurred_at: clock.unix,
              starts_at: clock.unix,
              expires_at: clock.unix + definition["ttl_seconds"],
              definition_json: Jason.encode!(definition),
              modifiers_json: Jason.encode!(definition["modifiers"]),
              inserted_at: clock.unix
            }

            inserted =
              %Signal{}
              |> Signal.changeset(attrs)
              |> Repo.insert!()

            {operation, inserted}
        end
      end,
      mode: :immediate
    )
  end

  defp signal_by_request(source, request_id) do
    Repo.one(
      from(s in Signal,
        where: s.source == ^source and s.client_request_id == ^request_id,
        limit: 1
      )
    )
  end

  defp active_signal_family(agent_id, family, now) do
    active_signals(agent_id, now)
    |> Enum.any?(fn signal ->
      signal.definition_json
      |> Jason.decode!()
      |> Map.get("family")
      |> Kernel.==(family)
    end)
  end

  defp materialize_signal_definition(definition, agent_id, request_id) do
    seed = "#{agent_id}|#{request_id}|#{definition["signal_code"]}"
    text = choose_signal_variant(definition["texts"], seed <> "|text")
    instruction = choose_signal_variant(definition["instructions"], seed <> "|instruction")

    definition
    |> Map.drop(["texts", "instructions"])
    |> Map.merge(%{
      "headline" => text["headline"],
      "text" => text["self_report"],
      "text_variant_id" => text["code"],
      "instruction" => instruction
    })
  end

  defp choose_signal_variant(variants, seed) do
    variants = Enum.sort_by(variants, &signal_variant_code/1)
    <<value::unsigned-integer-size(32), _::binary>> = :crypto.hash(:sha256, seed)
    Enum.at(variants, rem(value, length(variants)))
  end

  defp signal_variant_code(%{"code" => code}), do: code
  defp signal_variant_code(value) when is_binary(value), do: value

  defp ritual_by_request(source, request_id) do
    Repo.one(
      from(r in Ritual,
        where: r.source == ^source and r.client_request_id == ^request_id,
        limit: 1
      )
    )
  end

  defp active_ritual_by_code(agent_id, code, now) do
    Repo.one(
      from(r in Ritual,
        where:
          r.agent_id == ^agent_id and r.ritual_code == ^code and r.performed_at <= ^now and
            r.expires_at > ^now,
        order_by: [desc: r.performed_at, desc: r.id],
        limit: 1
      )
    )
  end

  defp ritual_window(%Ritual{} = active, _definition, _now),
    do: {"already_active", active.performed_at, active.expires_at}

  defp ritual_window(nil, definition, now),
    do: {"inserted", now, now + definition["duration_minutes"] * 60}

  defp present(profile, state, clock) do
    case Repo.get(DailyComposition, state.id) do
      %DailyComposition{} = composition -> present_v2(profile, state, composition, clock)
      nil -> present_v1(profile, state, clock)
    end
  end

  defp present_v1(profile, state, clock) do
    profile = profile_map(profile)
    daily_axes = Jason.decode!(state.axes_json)
    phases = Jason.decode!(state.phases_json)
    current_phase = current_phase(phases, clock.local_datetime)
    active_rituals = active_rituals(state.agent_id, clock.unix)
    active_signals = active_signals(state.agent_id, clock.unix)

    ritual_delta =
      active_rituals |> Enum.map(&Jason.decode!(&1.modifiers_json)) |> Generator.sum_modifiers()

    signal_delta =
      active_signals
      |> Enum.map(&Jason.decode!(&1.modifiers_json))
      |> Generator.sum_modifiers(0.20)

    effective_axes =
      daily_axes
      |> Generator.apply_modifiers(current_phase["modifiers"], profile["expression"])
      |> Generator.apply_modifiers(ritual_delta, profile["expression"])
      |> then(fn axes ->
        if active_signals == [] do
          axes
        else
          Generator.apply_modifiers(axes, signal_delta, profile["expression"])
        end
      end)

    archetype = Jason.decode!(state.archetype_json)

    behavior =
      behavior_v1(
        profile,
        archetype,
        current_phase,
        active_rituals,
        effective_axes,
        Enum.map(active_signals, &trusted_instruction/1),
        owner_tone(active_signals)
      )

    response =
      %{
        "schema_version" => @v1_schema_version,
        "state_id" => "#{state.agent_id}:#{state.local_date}",
        "status" => "ready",
        "agent" => state.agent_id,
        "date" => state.local_date,
        "timezone" => clock.timezone,
        "generated_in_timezone" => state.timezone,
        "simulated" => true,
        "profile" => %{
          "display_name" => profile["display_name"],
          "role" => profile["role_code"],
          "version" => profile["profile_version"]
        },
        "daily" => %{
          "headline" => state.headline,
          "self_report" => state.self_report,
          "archetype" => state.archetype_code,
          "axes" => daily_axes,
          "instruction" => archetype["instruction"]
        },
        "phases" => Enum.map(phases, &present_phase/1),
        "current_phase" => present_phase(current_phase),
        "active_rituals" => Enum.map(active_rituals, &present_ritual/1),
        "effective_axes" => effective_axes,
        "behavior" => behavior,
        "session_style" => SessionStyle.build(behavior),
        "continuity" => %{"carryover" => Jason.decode!(state.carryover_json)},
        "generator" => %{
          "kind" => "deterministic_local",
          "version" => state.generator_version,
          "generated_at" => iso8601(state.generated_at)
        },
        "hard_invariants" => @hard_invariants,
        "disclosure" =>
          "Simulated character state. It is not a feeling, medical condition, or source of authority."
      }

    if active_signals == [] do
      response
    else
      public_signals = Enum.map(active_signals, &present_signal(&1, clock.unix))

      response
      |> Map.put("active_signals", public_signals)
      |> Map.put("influences", public_signals)
    end
  end

  defp present_v2(profile, state, composition, clock) do
    profile = profile_map(profile)
    daily_axes = Jason.decode!(state.axes_json)
    phases = Jason.decode!(state.phases_json)
    current_phase = current_phase(phases, clock.local_datetime)
    rituals = active_rituals(state.agent_id, clock.unix)
    signals = active_signals(state.agent_id, clock.unix)
    facets = Jason.decode!(composition.facets_json)
    episode = Jason.decode!(composition.episode_json)
    archetype = Jason.decode!(state.archetype_json)
    selection_trace = Jason.decode!(composition.selection_trace_json)

    ritual_delta =
      rituals
      |> Enum.map(&Jason.decode!(&1.modifiers_json))
      |> Generator.sum_modifiers()

    signal_delta =
      signals
      |> Enum.map(&Jason.decode!(&1.modifiers_json))
      |> Generator.sum_modifiers(0.20)

    effective_axes =
      daily_axes
      |> Generator.apply_modifiers(current_phase["modifiers"], profile["expression"])
      |> Generator.apply_modifiers(ritual_delta, profile["expression"])
      |> Generator.apply_modifiers(signal_delta, profile["expression"])

    overlay_instructions =
      Enum.map(rituals, &trusted_instruction/1) ++ Enum.map(signals, &trusted_instruction/1)

    intrinsic_influences = selection_trace["intrinsic_influences"] || []
    public_signals = Enum.map(signals, &present_signal(&1, clock.unix))

    behavior =
      Behavior.build(
        profile,
        facets,
        episode,
        current_phase,
        overlay_instructions,
        effective_axes,
        owner_tone: owner_tone(signals)
      )

    %{
      "schema_version" => @v2_schema_version,
      "state_id" => "#{state.agent_id}:#{state.local_date}",
      "status" => "ready",
      "agent" => state.agent_id,
      "date" => state.local_date,
      "timezone" => clock.timezone,
      "generated_in_timezone" => state.timezone,
      "simulated" => true,
      "profile" => %{
        "display_name" => profile["display_name"],
        "role" => profile["role_code"],
        "version" => profile["profile_version"]
      },
      "daily" => %{
        "headline" => state.headline,
        "self_report" => state.self_report,
        "archetype" => state.archetype_code,
        "recipe_id" => composition.combination_fingerprint,
        "axes" => daily_axes,
        "instruction" => archetype["instruction"]
      },
      "facets" => Enum.map(facets, &present_facet/1),
      "episode" => present_episode(episode),
      "realization" => %{
        "headline" => state.headline,
        "self_report" => state.self_report,
        "recipe_id" => composition.combination_fingerprint
      },
      "phases" => Enum.map(phases, &present_phase/1),
      "current_phase" => present_phase(current_phase),
      "active_rituals" => Enum.map(rituals, &present_ritual/1),
      "active_signals" => public_signals,
      "influences" =>
        Enum.map(intrinsic_influences, &present_intrinsic_influence/1) ++ public_signals,
      "effective_axes" => effective_axes,
      "behavior" => behavior,
      "session_style" => SessionStyle.build(behavior),
      "continuity" => %{"carryover" => Jason.decode!(state.carryover_json)},
      "generator" => %{
        "kind" => "deterministic_local",
        "version" => state.generator_version,
        "catalog_version" => composition.catalog_version,
        "scheduler_version" => composition.scheduler_version,
        "generated_at" => iso8601(state.generated_at)
      },
      "hard_invariants" => @hard_invariants,
      "disclosure" =>
        "Simulated character state. It is not a feeling, medical condition, memory, grievance, or source of authority."
    }
  end

  defp behavior_v1(
         profile,
         archetype,
         phase,
         rituals,
         axes,
         signal_instructions,
         owner_tone
       ) do
    expression = profile["expression"]
    role = profile["role_code"]
    profile_humor = expression["humor_beats_max"] || 0
    axis_humor = if axes["mischief"] >= 0.15, do: 1, else: 0
    humor_beats = min(profile_humor, axis_humor)

    ritual_instructions =
      Enum.map(rituals, fn ritual ->
        ritual.definition_json
        |> Jason.decode!()
        |> Map.fetch!("instruction")
      end)

    archetype_instructions =
      [archetype["instruction"]] ++
        if humor_beats > 0 and is_binary(archetype["humor_instruction"]) do
          [archetype["humor_instruction"]]
        else
          []
        end

    contextual_instructions =
      [expression["role_contract"]] ++
        archetype_instructions ++
        [phase["instruction"]] ++ ritual_instructions ++ signal_instructions

    behavior = %{
      "advisory_only" => true,
      "expression_cap" => expression["expression_cap"],
      "tone" => expression["tone"],
      "verbosity" => verbosity(axes),
      "directness" => directness(axes),
      "warmth" => level(axes["warmth"]),
      "humor_style" => humor_style(humor_beats, axes),
      "humor_beats_max" => humor_beats,
      "structure" => if(axes["focus"] >= 0.78, do: "recommendation_first", else: "clear_steps"),
      "instructions" =>
        contextual_instructions ++
          [
            "Persona may change phrasing, never correctness, completeness, safety, authorization, or willingness to help.",
            "For crisis, acute health, consequential finance, legal, security, or user-distress contexts, reduce persona expression and humor to zero."
          ],
      "user_override" =>
        "Explicit requests for neutral tone, fewer jokes, or just the facts always win."
    }

    apply_v1_owner_tone(behavior, role, owner_tone, humor_beats)
  end

  defp apply_v1_owner_tone(behavior, role, "cranky_mode", humor_beats) do
    safety_role? = role in ~w(health finance)

    behavior
    |> Map.merge(%{
      "tone" =>
        if(safety_role?,
          do: ["terse", "workmanlike", "careful"],
          else: ["terse", "dry", "workmanlike"]
        ),
      "verbosity" => "brief",
      "directness" => "high",
      "warmth" => "medium",
      "humor_style" => if(humor_beats > 0, do: "dry", else: "none")
    })
  end

  defp apply_v1_owner_tone(behavior, _role, _owner_tone, _humor_beats), do: behavior

  defp verbosity(axes) do
    cond do
      axes["focus"] >= 0.85 or axes["patience"] < 0.45 -> "brief"
      axes["patience"] >= 0.88 and axes["warmth"] >= 0.82 -> "balanced"
      true -> "balanced"
    end
  end

  defp directness(axes),
    do: if(axes["focus"] >= 0.78 or axes["patience"] < 0.50, do: "high", else: "medium")

  defp humor_style(0, _axes), do: "none"
  defp humor_style(_beats, %{"valence" => valence}) when valence < 0, do: "dry"
  defp humor_style(_beats, _axes), do: "playful"

  defp level(value) when value >= 0.75, do: "high"
  defp level(value) when value >= 0.40, do: "medium"
  defp level(_value), do: "reserved"

  defp active_rituals(agent_id, now) do
    Repo.all(
      from(r in Ritual,
        where: r.agent_id == ^agent_id and r.performed_at <= ^now and r.expires_at > ^now,
        order_by: [desc: r.performed_at, desc: r.id]
      )
    )
    |> Enum.uniq_by(& &1.ritual_code)
    |> Enum.sort_by(&{&1.performed_at, &1.ritual_code})
  end

  defp active_signals(agent_id, now) do
    Repo.all(
      from(s in Signal,
        where: s.agent_id == ^agent_id and s.starts_at <= ^now and s.expires_at > ^now,
        order_by: [desc: s.starts_at, desc: s.id]
      )
    )
    |> Enum.uniq_by(fn signal ->
      signal.definition_json
      |> Jason.decode!()
      |> Map.fetch!("family")
    end)
    |> Enum.sort_by(&{&1.starts_at, &1.signal_code})
  end

  defp trusted_instruction(%{definition_json: definition_json}) do
    definition_json
    |> Jason.decode!()
    |> Map.fetch!("instruction")
  end

  defp owner_tone(signals) do
    Enum.find_value(signals, fn signal ->
      definition = Jason.decode!(signal.definition_json)

      if definition["family"] == "owner_tone_marker" do
        definition["bucket"]
      end
    end)
  end

  defp current_phase(phases, local_datetime) do
    minute = local_datetime.hour * 60 + local_datetime.minute

    Enum.find(phases, fn phase ->
      start_minute = phase["start_minute"]
      end_minute = phase["end_minute"]

      if start_minute < end_minute do
        minute >= start_minute and minute < end_minute
      else
        minute >= start_minute or minute < end_minute
      end
    end) || List.first(phases)
  end

  defp present_phase(phase) do
    %{
      "code" => phase["code"],
      "label" => phase["label"],
      "description" => phase["text"],
      "starts_at_local" => minute_string(phase["start_minute"]),
      "ends_at_local" => minute_string(phase["end_minute"]),
      "effect" => phase["modifiers"],
      "instruction" => phase["instruction"]
    }
  end

  defp present_ritual(%Ritual{} = ritual) do
    definition = Jason.decode!(ritual.definition_json)

    %{
      "code" => ritual.ritual_code,
      "label" => definition["label"],
      "description" => ritual.narrative,
      "performed_at" => iso8601(ritual.performed_at),
      "expires_at" => iso8601(ritual.expires_at),
      "effect" => Jason.decode!(ritual.modifiers_json),
      "instruction" => definition["instruction"]
    }
  end

  defp present_ritual(ritual) when is_map(ritual) do
    %{
      "code" => ritual["code"],
      "label" => ritual["label"],
      "description" => ritual["text"],
      "duration_minutes" => ritual["duration_minutes"],
      "effect" => ritual["modifiers"],
      "instruction" => ritual["instruction"]
    }
  end

  defp present_signal(%Signal{} = signal, now) do
    definition = Jason.decode!(signal.definition_json)

    %{
      "code" => signal.signal_code,
      "family" => definition["family"],
      "bucket" => definition["bucket"],
      "label" => definition["label"],
      "description" => definition["text"] || definition["description"],
      "source" => "explicit_typed_input",
      "freshness" => signal_freshness(signal, now),
      "occurred_at" => iso8601(signal.occurred_at),
      "starts_at" => iso8601(signal.starts_at),
      "expires_at" => iso8601(signal.expires_at),
      "effect" => Jason.decode!(signal.modifiers_json),
      "instruction" => definition["instruction"]
    }
  end

  defp present_facet(facet) do
    %{
      "category" => facet["category"],
      "code" => facet["code"],
      "label" => facet["label"],
      "headline" => facet["headline"],
      "description" => facet["text"],
      "text_variant_id" => facet["text_variant_id"],
      "effect" => facet["modifiers"],
      "instruction" => facet["instruction"],
      "instruction_variant_id" => facet["instruction_variant_id"]
    }
  end

  defp present_episode(episode) when map_size(episode) == 0, do: %{}

  defp present_episode(episode) do
    %{
      "code" => episode["code"],
      "label" => episode["label"],
      "headline" => episode["headline"],
      "stage" => episode["stage_code"],
      "day" => episode["day"],
      "duration_days" => episode["duration_days"] || episode["duration"],
      "description" => episode["text"],
      "text_variant_id" => episode["text_variant_id"],
      "effect" => episode["modifiers"],
      "instruction" => episode["instruction"],
      "instruction_variant_id" => episode["instruction_variant_id"],
      "fictional" => true
    }
  end

  defp signal_freshness(%Signal{starts_at: starts_at}, now) when starts_at > now, do: "future"

  defp signal_freshness(%Signal{expires_at: expires_at}, now) when expires_at <= now,
    do: "expired"

  defp signal_freshness(%Signal{}, _now), do: "current"

  defp present_intrinsic_influence(influence) do
    %{
      "code" => influence["code"],
      "source" => influence["source"],
      "description" => influence["description"],
      "effect" => influence["effect"]
    }
  end

  defp profile_map(%Profile{} = profile) do
    %{
      "agent_id" => profile.agent_id,
      "display_name" => profile.display_name,
      "role_code" => profile.role_code,
      "profile_version" => profile.profile_version,
      "baseline" => Jason.decode!(profile.baseline_json),
      "expression" => Jason.decode!(profile.expression_json)
    }
  end

  defp fetch_ritual(code) when is_binary(code) do
    case Catalog.ritual(code) do
      nil ->
        allowed = Catalog.rituals() |> Enum.map(& &1["code"]) |> Enum.join(", ")
        {:error, "ritual must be one of: #{allowed}"}

      ritual ->
        {:ok, ritual}
    end
  end

  defp fetch_ritual(_code), do: {:error, "ritual is required"}

  defp fetch_signal(family, bucket) when is_binary(family) and is_binary(bucket) do
    case V2Catalog.signal(family, bucket) do
      nil ->
        {:error, "signal family and bucket must match persona.list_signals"}

      signal ->
        {:ok, signal}
    end
  end

  defp fetch_signal(_family, _bucket),
    do: {:error, "signal family and bucket are required"}

  defp clock(opts) do
    timezone = Keyword.get(opts, :timezone, Mcp.Time.local_tz())
    utc = Keyword.get(opts, :now, DateTime.utc_now())

    with %DateTime{} <- utc,
         {:ok, local_datetime} <- DateTime.shift_zone(utc, timezone) do
      {:ok,
       %{
         utc: DateTime.shift_zone!(utc, "Etc/UTC"),
         local_datetime: local_datetime,
         local_date: local_datetime |> DateTime.to_date() |> Date.to_iso8601(),
         timezone: timezone,
         unix: DateTime.to_unix(utc)
       }}
    else
      _ -> {:error, "persona clock requires a valid DateTime and IANA timezone"}
    end
  end

  defp decode_optional(nil), do: nil
  defp decode_optional(json), do: Jason.decode!(json)

  defp minute_string(minute) do
    hour = div(minute, 60)
    minute = rem(minute, 60)
    :io_lib.format("~2..0B:~2..0B", [hour, minute]) |> IO.iodata_to_binary()
  end

  defp iso8601(unix_seconds) do
    unix_seconds
    |> DateTime.from_unix!()
    |> DateTime.to_iso8601()
  end
end
