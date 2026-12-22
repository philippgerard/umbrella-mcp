defmodule Mcp.Timeline do
  @moduledoc """
  DERIVED cross-context day view. The umbrella's contexts share one BEAM node,
  so this module federates what happened on a local day by calling each
  context's PUBLIC reads — health activity + the daily biometric row + confirmed
  symptoms, confirmed mood entries, food
  entries, bank transactions, logbook entries, zettel notes, CRM interactions,
  calendar events, and the persisted location/environment record. It owns NO
  data and NO database.

  Every source is fetched independently and defensively: a raising or erroring
  source is reported under `sources_skipped` (with its reason) and NEVER breaks
  the rest of the response. Rows are compact summaries — no `raw_payload` blobs.

  Granting `timeline:read` therefore exposes summaries of food, health, bank,
  logbook, zettel, crm, calendar, and environment data even when the per-context
  scopes are not granted.
  """

  @sources ~w(health mood food bank logbook zettel calendar crm vault environment)

  @max_range_days 31
  @default_day_limit 50
  @snippet_max 240

  def sources, do: @sources
  def max_range_days, do: @max_range_days

  def tz, do: Application.get_env(:mcp, :local_tz, "Etc/UTC")

  def today_local do
    DateTime.utc_now() |> DateTime.shift_zone!(tz()) |> DateTime.to_date()
  end

  @doc false
  def health_day(%Date{} = date, limit \\ @default_day_limit) do
    iso = Date.to_iso8601(date)

    case fetch("health", date, iso, clamp(limit, @default_day_limit, 200), %{}) do
      {:ok, rows} -> {:ok, rows}
      {:skip, reason} -> {:error, reason}
    end
  end

  @doc """
  Everything that happened on one local `%Date{}`:
  `%{"date", "sources" => %{health/food/bank/logbook/zettel/calendar/crm/environment => [...]},
  "sources_skipped" => [%{"source", "reason"}]}`. `per_source_limit` caps each
  source's rows (default #{@default_day_limit}).
  """
  def day(%Date{} = date, per_source_limit \\ @default_day_limit) do
    [day_map] = build_days(date, date, clamp(per_source_limit, @default_day_limit, 200))
    day_map
  end

  @doc """
  One `day/2` map per local day in [from, to] (inclusive `%Date{}` bounds, max
  #{@max_range_days} days): `%{"from", "to", "days" => [...]}`, oldest first.
  """
  def range(%Date{} = from, %Date{} = to, per_source_limit \\ 20) do
    cond do
      Date.compare(from, to) == :gt ->
        {:error, "from must be <= to"}

      Date.diff(to, from) + 1 > @max_range_days ->
        {:error, "range too large: max #{@max_range_days} days per call"}

      true ->
        days = build_days(from, to, clamp(per_source_limit, @default_day_limit, 200))
        {:ok, %{"from" => Date.to_iso8601(from), "to" => Date.to_iso8601(to), "days" => days}}
    end
  end

  defp build_days(from, to, limit) do
    by_source = %{
      "bank" => isolated(fn -> run_bank_range(from, to, limit) end),
      "calendar" => calendar_range(from, to, limit)
    }

    for date <- Date.range(from, to), do: build_day(date, limit, by_source)
  end

  defp build_day(date, limit, by_source) do
    iso = Date.to_iso8601(date)

    {sources, skipped} =
      Enum.reduce(@sources, {%{}, []}, fn source, {srcs, skips} ->
        case fetch(source, date, iso, limit, by_source) do
          {:ok, rows} ->
            {Map.put(srcs, source, rows), skips}

          {:partial, rows, reason} ->
            {Map.put(srcs, source, rows), [skip(source, reason) | skips]}

          {:skip, reason} ->
            {Map.put(srcs, source, []), [skip(source, reason) | skips]}
        end
      end)

    %{"date" => iso, "sources" => sources, "sources_skipped" => Enum.reverse(skipped)}
  end

  # ── per-source fetchers (each isolated: an exception skips ONLY that source) ──

  defp fetch("calendar", _date, iso, _limit, %{"calendar" => {:ok, by_day}}),
    do: Map.fetch!(by_day, iso)

  defp fetch(source, date, iso, limit, by_source) do
    case Map.fetch(by_source, source) do
      {:ok, {:ok, by_day}} -> {:ok, Map.get(by_day, iso, [])}
      {:ok, {:skip, _reason} = skip} -> skip
      :error -> isolated(fn -> run(source, date, iso, limit) end)
    end
  end

  defp isolated(read) do
    {:ok, read.()}
  rescue
    e -> {:skip, Exception.message(e)}
  catch
    :throw, {:skip, reason} -> {:skip, to_string(reason)}
    :throw, other -> {:skip, "throw: #{inspect(other)}"}
    :exit, reason -> {:skip, "exit: #{inspect(reason)}"}
  end

  defp run("health", _date, iso, limit) do
    events =
      Mcp.Health.get_activity_events(%{"from" => iso, "to" => iso, "limit" => limit})
      |> Enum.map(fn ev ->
        compact(%{
          "type" => "activity",
          "kind" => ev["activity_kind"],
          "started_at" => ev["started_at"],
          "ended_at" => ev["ended_at"],
          "active_kcal" => ev["active_kcal"],
          "intensity" => ev["intensity"],
          "source" => ev["source"]
        })
      end)

    biometric =
      Mcp.Health.get_biometric_daily(%{"from" => iso, "to" => iso, "limit" => 10})
      |> Enum.max_by(& &1["updated_at"], fn -> nil end)

    symptoms =
      Mcp.Health.get_symptoms(%{
        "from" => iso,
        "to" => iso,
        "review_status" => "confirmed",
        "limit" => limit
      })
      |> Enum.map(fn symptom ->
        compact(%{
          "type" => "symptom",
          "id" => symptom["id"],
          "symptom" => symptom["symptom"],
          "canonical_symptom" => symptom["canonical_symptom"],
          "normalization_status" => symptom["normalization_status"],
          "normalization_suggestion" => symptom["normalization_suggestion"],
          "state" => symptom["state"],
          "severity" => symptom["severity"],
          "body_area" => symptom["body_area"],
          "observed_at" => symptom["observed_at"],
          "evidence_kind" => symptom["evidence_kind"]
        })
      end)

    biometric_rows =
      case biometric do
        nil ->
          []

        b ->
          [
            compact(%{
              "type" => "biometric",
              "sleep_minutes" => b["sleep_minutes"],
              "sleep_efficiency" => b["sleep_efficiency"],
              "hrv_rmssd_ms" => b["hrv_rmssd_ms"],
              "rhr_bpm" => b["rhr_bpm"],
              "recovery_score" => b["recovery_score"],
              "strain" => b["strain"],
              "source" => b["source"]
            })
          ]
      end

    events ++ biometric_rows ++ symptoms
  end

  defp run("mood", _date, iso, limit) do
    Mcp.Mood.list(%{
      "from" => iso,
      "to" => iso,
      "review_status" => "confirmed",
      "limit" => limit
    })
    |> Enum.map(fn mood ->
      compact(%{
        "id" => mood["id"],
        "observed_at" => mood["observed_at"],
        "valence" => mood["valence"],
        "arousal" => mood["arousal"],
        "stress" => mood["stress"],
        "energy" => mood["energy"],
        "labels" => mood["labels"],
        "canonical_labels" => mood["canonical_labels"],
        "normalization_review_count" => mood["normalization_review_count"],
        "evidence_kind" => mood["evidence_kind"]
      })
    end)
  end

  defp run("food", _date, iso, limit) do
    Mcp.Food.list_entries(%{date: iso, limit: limit})
    |> Enum.map(fn e ->
      compact(%{
        "id" => e["id"],
        "time" => local_time(e["eaten_at"]),
        "label" => e["notes"] || e["meal_type"] || e["input_modality"],
        "kcal" => e["kcal"],
        "caffeine_mg" => e["caffeine_mg"]
      })
    end)
  end

  defp run("logbook", _date, iso, limit) do
    Mcp.Logbook.entries_between(iso, iso, limit)
    |> Enum.map(fn e ->
      compact(%{
        "agent" => e["agent"],
        "content" => snippet(e["content"]),
        "created_at" => e["created_at"],
        # "full" | "partial" when a later entry corrected this one; else absent.
        "corrected" => e["corrected"]
      })
    end)
  end

  defp run("zettel", date, _iso, limit) do
    {from_utc, to_utc} = utc_day_window(date)

    Mcp.Zettel.notes_created_between(from_utc, to_utc, limit)
    |> Enum.map(fn n ->
      compact(%{
        "id" => n["id"],
        "from" => n["from_agent"],
        "to" => n["to_agent"],
        "content" => snippet(n["content"]),
        "created_at" => n["created_at"]
      })
    end)
  end

  defp run("crm", _date, iso, limit) do
    Mcp.Crm.interactions_on(iso, limit)
    |> Enum.map(fn i ->
      compact(%{
        "contact" => i["contact"],
        "kind" => i["kind"],
        "summary" => snippet(i["summary"])
      })
    end)
  end

  # Documents INGESTED that day (filename/title/doctype/status — no content).
  defp run("vault", _date, iso, limit), do: Mcp.Documents.ingested_on(iso, limit)

  # One persisted daily record: inferred location segments plus compact weather,
  # air-quality, and pollen aggregates. The environment source is SQLite-only.
  defp run("environment", date, _iso, _limit) do
    case Mcp.Environment.Presenter.day(date) do
      nil -> []
      row -> [row]
    end
  end

  # Discovery errors can contain private collection URLs and provider response bodies.
  defp calendar_range(from, to, limit) do
    case isolated(fn -> run_calendar_range(from, to, limit) end) do
      {:ok, _by_day} = ok -> ok
      {:skip, "CalDAV is not configured" <> _} -> {:skip, "CalDAV is not configured"}
      {:skip, _reason} -> {:skip, "Calendar data is unavailable"}
    end
  end

  defp run_calendar_range(from, to, limit) do
    zone = tz()
    days = Date.range(from, to)
    windows = Enum.map(days, &calendar_window(&1, zone))

    case Mcp.Caldav.get_events_for_days(windows) do
      {:ok, reports} ->
        days_by_window = Map.new(Enum.zip(windows, days))

        by_day = Enum.reduce(reports, %{}, &add_calendar_report(&1, &2, days_by_window, zone))

        Map.new(days, fn day ->
          {batches, complete?} = Map.get(by_day, day, {[], true})

          rows =
            batches
            |> Enum.reverse()
            |> Enum.concat()
            |> Enum.sort_by(& &1["start"])
            |> Enum.take(limit)

          result =
            if complete?,
              do: {:ok, rows},
              else: {:partial, rows, "Calendar event data is incomplete"}

          {Date.to_iso8601(day), result}
        end)

      {:error, reason} ->
        throw({:skip, reason})
    end
  end

  # Project the event dates once per REPORT, even for a full month.
  defp add_calendar_report(report, acc, days_by_window, zone) do
    spans = Enum.map(report.events, &calendar_span(&1, zone))

    Enum.reduce(report.windows, acc, fn window, acc ->
      day = Map.fetch!(days_by_window, window)

      rows =
        for {first, last, row} <- spans,
            Date.compare(day, first) != :lt and Date.compare(day, last) != :gt,
            do: row

      Map.update(acc, day, {[rows], report.complete?}, fn {batches, complete?} ->
        {[rows | batches], complete? and report.complete?}
      end)
    end)
  end

  defp calendar_window(day, zone) do
    # DATE values are represented as UTC midnights by the CalDAV parser, while
    # timed values belong to local days. Cover both windows in the same REPORT.
    # Include the first instant for VEVENTs without DTEND (zero duration).
    next = Date.add(day, 1)
    start_dt = Enum.min([midnight(day, zone), midnight(day, "Etc/UTC")], DateTime)
    end_dt = Enum.max([midnight(next, zone), midnight(next, "Etc/UTC")], DateTime)
    {DateTime.add(start_dt, -1, :second), end_dt}
  end

  defp calendar_span(event, local_zone) do
    {:ok, start_dt, _} = DateTime.from_iso8601(event["start"])
    {:ok, end_dt, _} = DateTime.from_iso8601(event["end"])
    zone = if event["all_day"], do: "Etc/UTC", else: local_zone

    # DTEND is exclusive. Point events belong to their start day.
    last_instant =
      if DateTime.compare(end_dt, start_dt) == :gt,
        do: DateTime.add(end_dt, -1, :microsecond),
        else: start_dt

    first = DateTime.to_date(DateTime.shift_zone!(start_dt, zone))
    last = DateTime.to_date(DateTime.shift_zone!(last_instant, zone))
    {first, last, Map.take(event, ~w(summary start end all_day calendar location))}
  end

  defp midnight(date, zone) do
    case DateTime.new(date, ~T[00:00:00], zone) do
      {:ok, dt} -> dt
      {:ambiguous, first, _second} -> first
      {:gap, _before, after_gap} -> after_gap
    end
  end

  # One range read for the whole window, then per-day shaping in Elixir with
  # the SAME semantics the old per-day queries had: accounts in list_accounts
  # order (name asc), at most `limit` rows per account per day (applied inside
  # `Mcp.Bank.list_transactions_range/3`), and at most `limit` rows per day
  # overall — the limit stays PER DAY, never per range.
  defp run_bank_range(from, to, limit) do
    %{"accounts" => accounts} = Mcp.Bank.list_accounts()

    %{"transactions" => txns} =
      Mcp.Bank.list_transactions_range(Date.to_iso8601(from), Date.to_iso8601(to), limit)

    accounts_by_uid =
      accounts
      |> Enum.with_index()
      |> Map.new(fn {a, i} -> {a["uid"], {i, a["label"] || a["name"] || a["uid"]}} end)

    txns
    |> Enum.filter(&Map.has_key?(accounts_by_uid, &1["account_uid"]))
    |> Enum.group_by(& &1["booking_date"])
    |> Map.new(fn {date, rows} ->
      shaped =
        rows
        # stable sort: account order first, in-account query order preserved
        |> Enum.sort_by(&elem(accounts_by_uid[&1["account_uid"]], 0))
        |> Enum.take(limit)
        |> Enum.map(fn t ->
          {_i, account} = accounts_by_uid[t["account_uid"]]

          compact(%{
            "account" => account,
            "amount_cents" => t["amount_cents"],
            "currency" => t["currency"],
            "merchant" => t["merchant"],
            "remittance_info" => snippet(t["remittance_info"])
          })
        end)

      {date, shaped}
    end)
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  # The local day's [00:00, next-day 00:00) window as UTC "YYYY-MM-DD HH:MM:SS"
  # strings — the format SQLite's datetime('now') stores (zettel created_at).
  defp utc_day_window(date) do
    start_utc = DateTime.new!(date, ~T[00:00:00], tz()) |> DateTime.shift_zone!("Etc/UTC")

    end_utc =
      DateTime.new!(Date.add(date, 1), ~T[00:00:00], tz()) |> DateTime.shift_zone!("Etc/UTC")

    {sqlite_stamp(start_utc), sqlite_stamp(end_utc)}
  end

  defp sqlite_stamp(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")

  defp local_time(ms) when is_integer(ms) do
    with {:ok, dt} <- DateTime.from_unix(ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(dt, tz()) do
      Calendar.strftime(local, "%H:%M")
    else
      _ -> nil
    end
  end

  defp local_time(_), do: nil

  defp skip(source, reason), do: %{"source" => source, "reason" => snippet(reason)}

  defp snippet(nil), do: nil

  defp snippet(s) when is_binary(s) do
    s = String.trim(s)
    if String.length(s) > @snippet_max, do: String.slice(s, 0, @snippet_max) <> "…", else: s
  end

  defp snippet(other), do: other

  defp compact(map), do: :maps.filter(fn _k, v -> v != nil end, map)

  defp clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_, default, _max), do: default
end
