defmodule Mcp.Parqet do
  @moduledoc """
  Parqet context (ported from the earlier TypeScript server): a local
  system-of-record for portfolios / holdings / activities / quotes / recurring
  rent, plus per-object net-equity (debt→asset coupling). The local DB is
  authoritative; the Parqet Connect push layer (outbound OAuth +
  sync/rebuild/remote reads) lives in `Mcp.Parqet.{Oauth,Client,Sync}`.

  Schema and external_id semantics are preserved so the live SQLite file is
  adoptable in place. Mutating functions take string-keyed maps (matching the
  tool params); getters take positional ids.
  """
  alias Mcp.Repos.Parqet, as: Repo

  # Sign of a cash activity's effect on a cash holding's balance (equity.ts).
  @cash_sign %{
    "deposit" => 1,
    "transfer_in" => 1,
    "interest" => 1,
    "dividend" => 1,
    "sell" => 1,
    "withdrawal" => -1,
    "transfer_out" => -1,
    "fees_taxes" => -1,
    "buy" => -1
  }

  # ── ids / time ──────────────────────────────────────────────────────────────

  defp new_id, do: Ecto.UUID.generate()

  @doc """
  Deterministic, stable external id from identifying parts. Mirrors the earlier server's
  `externalId`: `pmcp_<kind>_<first 32 hex of sha256("kind|p1|p2|…")>`. Numbers
  render like JS `String(Number)` (integers without a decimal point) so the hash
  stays stable across re-derivation.
  """
  def external_id(kind, parts) when is_list(parts) do
    basis = parts |> Enum.map(&part_to_string/1) |> Enum.join("|")

    digest =
      :crypto.hash(:sha256, "#{kind}|#{basis}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 32)

    "pmcp_#{kind}_#{digest}"
  end

  defp part_to_string(nil), do: ""
  defp part_to_string(v) when is_binary(v), do: v
  defp part_to_string(v) when is_integer(v), do: Integer.to_string(v)

  defp part_to_string(v) when is_float(v) do
    # JS String(1.0) === "1": drop the decimal for integral floats.
    if v == Float.round(v) and abs(v) < 1.0e15,
      do: v |> trunc() |> Integer.to_string(),
      else: Float.to_string(v)
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  # ── result helpers ────────────────────────────────────────────────────────────

  defp rows_to_maps(%{rows: rows, columns: cols}),
    do: Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)

  defp one_map(result) do
    case rows_to_maps(result) do
      [m | _] -> m
      [] -> nil
    end
  end

  defp g(map, key, default \\ nil) do
    case Map.get(map, key, default) do
      nil -> default
      v -> v
    end
  end

  # ── Portfolios ────────────────────────────────────────────────────────────────

  def create_portfolio(name, base_currency) do
    now = now()
    id = new_id()
    ext = external_id("pf", [id])

    Repo.query!(
      "INSERT INTO portfolios (id, name, base_currency, external_id, archived, created_at, updated_at) VALUES (?, ?, ?, ?, 0, ?, ?)",
      [id, name, base_currency || "EUR", ext, now, now]
    )

    get_portfolio(id)
  end

  def get_portfolio(id), do: one_map(Repo.query!("SELECT * FROM portfolios WHERE id = ?", [id]))

  def list_portfolios(include_archived \\ false) do
    sql =
      if include_archived,
        do: "SELECT * FROM portfolios ORDER BY created_at",
        else: "SELECT * FROM portfolios WHERE archived = 0 ORDER BY created_at"

    rows_to_maps(Repo.query!(sql, []))
  end

  def archive_portfolio(id) do
    Repo.query!("UPDATE portfolios SET archived = 1, updated_at = ? WHERE id = ?", [now(), id])
    :ok
  end

  @doc "Rename a portfolio (used by rebuild's optional new_name)."
  def rename_portfolio(id, name) do
    Repo.query!("UPDATE portfolios SET name = ?, updated_at = ? WHERE id = ?", [name, now(), id])
    :ok
  end

  # ── Parqet view history (orphan worklist; push layer mints these) ──────────────

  def mark_parqet_view_deleted(parqet_id) do
    %{num_rows: n} =
      Repo.query!(
        "UPDATE parqet_views SET status='deleted', superseded_at=COALESCE(superseded_at, ?) WHERE parqet_portfolio_id=? AND status != 'deleted'",
        [now(), parqet_id]
      )

    n > 0
  end

  def list_stale_parqet_views do
    rows_to_maps(
      Repo.query!(
        "SELECT * FROM parqet_views WHERE status='superseded' ORDER BY superseded_at DESC",
        []
      )
    )
  end

  # ── Push mirror state (written by the Parqet Connect sync engine) ───────────────
  # The local store is authoritative; these track what has been mirrored UP to a
  # Parqet account portfolio so syncs stay incremental + idempotent.

  @doc "Remember (or clear) the Parqet account portfolio a local portfolio is mirrored to."
  def set_portfolio_parqet_id(id, parqet_id) do
    Repo.query!("UPDATE portfolios SET parqet_portfolio_id = ?, updated_at = ? WHERE id = ?", [
      parqet_id,
      now(),
      id
    ])

    :ok
  end

  @doc "Remember (or clear) the Parqet holding id a local non-security holding maps to."
  def set_holding_parqet_id(id, parqet_id) do
    Repo.query!("UPDATE holdings SET parqet_holding_id = ?, updated_at = ? WHERE id = ?", [
      parqet_id,
      now(),
      id
    ])

    :ok
  end

  @doc "Record a freshly-minted Parqet portfolio id so superseded ones stay traceable."
  def record_parqet_view(local_portfolio_id, parqet_id) do
    Repo.query!(
      """
      INSERT INTO parqet_views (local_portfolio_id, parqet_portfolio_id, status, created_at)
      VALUES (?, ?, 'active', ?)
      ON CONFLICT(parqet_portfolio_id) DO NOTHING
      """,
      [local_portfolio_id, parqet_id, now()]
    )

    :ok
  end

  @doc "Flag an active Parqet view superseded (a rebuild replaced it with a fresh portfolio)."
  def supersede_parqet_view(parqet_id) do
    Repo.query!(
      "UPDATE parqet_views SET status='superseded', superseded_at=? WHERE parqet_portfolio_id=? AND status='active'",
      [now(), parqet_id]
    )

    :ok
  end

  @doc "Activities not yet pushed to Parqet for a portfolio (oldest first)."
  def unpushed_activities(portfolio_id) do
    rows_to_maps(
      Repo.query!(
        "SELECT * FROM activities WHERE portfolio_id = ? AND voided = 0 AND parqet_pushed_at IS NULL ORDER BY datetime",
        [portfolio_id]
      )
    )
  end

  def mark_activity_pushed(id) do
    n = now()

    Repo.query!("UPDATE activities SET parqet_pushed_at = ?, updated_at = ? WHERE id = ?", [
      n,
      n,
      id
    ])

    :ok
  end

  @doc "Quotes not yet pushed to Parqet for a holding (oldest first)."
  def unpushed_quotes(holding_id) do
    rows_to_maps(
      Repo.query!(
        "SELECT * FROM quotes WHERE holding_id = ? AND voided = 0 AND parqet_pushed_at IS NULL ORDER BY datetime",
        [holding_id]
      )
    )
  end

  def mark_quote_pushed(id) do
    n = now()
    Repo.query!("UPDATE quotes SET parqet_pushed_at = ?, updated_at = ? WHERE id = ?", [n, n, id])
    :ok
  end

  @doc """
  Reset all mirror state for a portfolio (detach from its Parqet portfolio, clear
  per-holding ids, and un-push every activity/quote) so the next sync regenerates
  the whole view from scratch. Used by rebuild — the Connect API is create-only.
  """
  def reset_push_state(portfolio_id) do
    set_portfolio_parqet_id(portfolio_id, nil)

    Repo.query!("UPDATE activities SET parqet_pushed_at = NULL WHERE portfolio_id = ?", [
      portfolio_id
    ])

    for h <- list_holdings(portfolio_id) do
      set_holding_parqet_id(h["id"], nil)
      Repo.query!("UPDATE quotes SET parqet_pushed_at = NULL WHERE holding_id = ?", [h["id"]])
    end

    :ok
  end

  @doc "Append a sync/rebuild outcome to the sync_log (read back via recent_sync_log)."
  def log_sync(%{} = e) do
    Repo.query!(
      "INSERT INTO sync_log (portfolio_id, operation, status, detail, created_at) VALUES (?, ?, ?, ?, ?)",
      [
        g(e, "portfolio_id"),
        g(e, "operation"),
        g(e, "status"),
        g(e, "detail"),
        now()
      ]
    )

    :ok
  end

  # ── Holdings ──────────────────────────────────────────────────────────────────

  def create_holding(h) do
    now = now()
    id = new_id()
    kind = g(h, "kind")
    name = g(h, "name")

    key =
      case kind do
        "security" -> g(h, "isin") || g(h, "symbol") || id
        "commodity" -> "#{g(h, "metal")}-#{g(h, "commodity_purity")}-#{g(h, "commodity_unit")}"
        _ -> id
      end

    ext = external_id("hold", [g(h, "portfolio_id"), kind, key, name])

    metadata =
      case g(h, "metadata") do
        nil -> nil
        m when is_binary(m) -> m
        m -> Jason.encode!(m)
      end

    Repo.query!(
      """
      INSERT INTO holdings
        (id, portfolio_id, kind, name, isin, symbol, metal, commodity_amount, commodity_purity,
         commodity_unit, asset_product, currency, metadata, linked_holding_id, rate, principal,
         external_id, archived, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
      """,
      [
        id,
        g(h, "portfolio_id"),
        kind,
        name,
        g(h, "isin"),
        g(h, "symbol"),
        g(h, "metal"),
        g(h, "commodity_amount"),
        g(h, "commodity_purity"),
        g(h, "commodity_unit"),
        g(h, "asset_product"),
        g(h, "currency"),
        metadata,
        g(h, "linked_holding_id"),
        g(h, "rate"),
        g(h, "principal"),
        ext,
        now,
        now
      ]
    )

    get_holding(id)
  end

  def get_holding(id), do: one_map(Repo.query!("SELECT * FROM holdings WHERE id = ?", [id]))

  def list_holdings(portfolio_id) do
    rows_to_maps(
      Repo.query!(
        "SELECT * FROM holdings WHERE portfolio_id = ? AND archived = 0 ORDER BY created_at",
        [portfolio_id]
      )
    )
  end

  @holding_patch_cols ~w(name currency metadata commodity_amount commodity_purity commodity_unit asset_product linked_holding_id rate principal)

  @doc "Edit a holding's own metadata. external_id is NOT recomputed (the dedup key stays stable)."
  def update_holding(id, patch) do
    case get_holding(id) do
      nil ->
        nil

      existing ->
        merged = Enum.map(@holding_patch_cols, fn col -> Map.get(patch, col, existing[col]) end)

        Repo.query!(
          """
          UPDATE holdings SET name=?, currency=?, metadata=?, commodity_amount=?, commodity_purity=?,
            commodity_unit=?, asset_product=?, linked_holding_id=?, rate=?, principal=?, updated_at=?
          WHERE id=?
          """,
          merged ++ [now(), id]
        )

        get_holding(id)
    end
  end

  def archive_holding(id) do
    Repo.query!("UPDATE holdings SET archived = 1, updated_at = ? WHERE id = ?", [now(), id])
    :ok
  end

  def linked_liabilities(asset_holding_id) do
    rows_to_maps(
      Repo.query!(
        "SELECT * FROM holdings WHERE linked_holding_id = ? AND archived = 0 ORDER BY created_at",
        [asset_holding_id]
      )
    )
  end

  # ── Activities ────────────────────────────────────────────────────────────────

  def create_activity(a) do
    now = now()
    id = new_id()
    a = Map.put(a, "currency", g(a, "currency") || "EUR")
    isin = g(a, "isin")
    symbol = g(a, "symbol")
    holding_id = g(a, "holding_id")

    asset_id_type =
      cond do
        isin -> "isin"
        symbol -> "symbol"
        true -> "holding"
      end

    asset_key = isin || symbol || holding_id || ""

    ext =
      external_id("act", [
        g(a, "portfolio_id"),
        g(a, "type"),
        g(a, "datetime"),
        g(a, "shares", 1),
        g(a, "price", 0),
        g(a, "currency"),
        asset_key
      ])

    Repo.query!(
      """
      INSERT INTO activities
        (id, portfolio_id, holding_id, type, datetime, shares, price, fee, tax, currency, description,
         broker, asset_identifier_type, isin, symbol, external_id, voided, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
      ON CONFLICT(portfolio_id, external_id) DO NOTHING
      """,
      [
        id,
        g(a, "portfolio_id"),
        holding_id,
        g(a, "type"),
        g(a, "datetime"),
        g(a, "shares", 1),
        g(a, "price", 0),
        g(a, "fee", 0),
        g(a, "tax", 0),
        g(a, "currency"),
        g(a, "description"),
        g(a, "broker"),
        asset_id_type,
        isin,
        symbol,
        ext,
        now,
        now
      ]
    )

    one_map(
      Repo.query!("SELECT * FROM activities WHERE portfolio_id = ? AND external_id = ?", [
        g(a, "portfolio_id"),
        ext
      ])
    )
  end

  def get_activity(id), do: one_map(Repo.query!("SELECT * FROM activities WHERE id = ?", [id]))

  def list_activities(filter) do
    {where, params} =
      [
        {"portfolio_id = ?", g(filter, "portfolio_id")},
        {unless(g(filter, "include_voided", false), do: "voided = 0"), :skip},
        {if(g(filter, "holding_id"), do: "holding_id = ?"), g(filter, "holding_id")},
        {if(g(filter, "type"), do: "type = ?"), g(filter, "type")},
        {if(g(filter, "from"), do: "datetime >= ?"), g(filter, "from")},
        {if(g(filter, "to"), do: "datetime <= ?"), g(filter, "to")}
      ]
      |> Enum.reduce({[], []}, fn
        {nil, _}, acc -> acc
        {clause, :skip}, {w, p} -> {w ++ [clause], p}
        {clause, val}, {w, p} -> {w ++ [clause], p ++ [val]}
      end)

    rows_to_maps(
      Repo.query!(
        "SELECT * FROM activities WHERE #{Enum.join(where, " AND ")} ORDER BY datetime DESC",
        params
      )
    )
  end

  @activity_patch_cols ~w(type datetime shares price fee tax currency description broker)

  @doc "Edit a local activity. Resets pushed state (the row must be re-mirrored on the next rebuild)."
  def update_activity(id, patch) do
    case get_activity(id) do
      nil ->
        nil

      existing ->
        merged = Enum.map(@activity_patch_cols, fn col -> Map.get(patch, col, existing[col]) end)

        Repo.query!(
          """
          UPDATE activities SET type=?, datetime=?, shares=?, price=?, fee=?, tax=?, currency=?,
            description=?, broker=?, parqet_pushed_at=NULL, updated_at=? WHERE id=?
          """,
          merged ++ [now(), id]
        )

        get_activity(id)
    end
  end

  def void_activity(id) do
    %{num_rows: n} =
      Repo.query!("UPDATE activities SET voided = 1, updated_at = ? WHERE id = ?", [now(), id])

    n > 0
  end

  # ── Quotes / revaluation ──────────────────────────────────────────────────────

  @doc "Snap a quote datetime to start-of-day RFC3339 (the Parqet quotes regex requires a full timestamp)."
  def normalize_quote_datetime(input) when is_binary(input) do
    date = String.slice(input, 0, 10)

    if Regex.match?(~r/^\d{4}-\d{2}-\d{2}$/, date) and match?({:ok, _}, Date.from_iso8601(date)) do
      "#{date}T00:00:00Z"
    else
      raise ArgumentError, "Invalid quote date: \"#{input}\" (expected YYYY-MM-DD or RFC3339)."
    end
  end

  def create_quote(q) do
    now = now()
    id = new_id()
    holding_id = g(q, "holding_id")
    datetime = normalize_quote_datetime(g(q, "datetime"))
    ext = external_id("quote", [holding_id, datetime])

    Repo.query!(
      """
      INSERT INTO quotes (id, holding_id, datetime, price, currency, external_id, voided, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)
      ON CONFLICT(holding_id, external_id) DO UPDATE SET
        price=excluded.price, currency=excluded.currency, parqet_pushed_at=NULL, updated_at=excluded.updated_at
      """,
      [id, holding_id, datetime, g(q, "price"), g(q, "currency") || "EUR", ext, now, now]
    )

    one_map(
      Repo.query!("SELECT * FROM quotes WHERE holding_id = ? AND external_id = ?", [
        holding_id,
        ext
      ])
    )
  end

  def get_quote(id), do: one_map(Repo.query!("SELECT * FROM quotes WHERE id = ?", [id]))

  def void_quote(id) do
    %{num_rows: n} =
      Repo.query!("UPDATE quotes SET voided = 1, updated_at = ? WHERE id = ?", [now(), id])

    n > 0
  end

  def list_quotes(holding_id, include_voided \\ false) do
    sql =
      if include_voided,
        do: "SELECT * FROM quotes WHERE holding_id = ? ORDER BY datetime",
        else: "SELECT * FROM quotes WHERE holding_id = ? AND voided = 0 ORDER BY datetime"

    rows_to_maps(Repo.query!(sql, [holding_id]))
  end

  # ── Sync log (read-only; the push layer writes here) ───────────────────────────

  def recent_sync_log(portfolio_id \\ nil, limit \\ 20) do
    limit = if is_integer(limit) and limit > 0, do: limit, else: 20

    {sql, params} =
      if portfolio_id do
        {"SELECT * FROM sync_log WHERE portfolio_id = ? ORDER BY created_at DESC LIMIT ?",
         [portfolio_id, limit]}
      else
        {"SELECT * FROM sync_log ORDER BY created_at DESC LIMIT ?", [limit]}
      end

    rows_to_maps(Repo.query!(sql, params))
  end

  def counts do
    %{
      "portfolios" => count_one("SELECT COUNT(*) FROM portfolios WHERE archived=0"),
      "holdings" => count_one("SELECT COUNT(*) FROM holdings WHERE archived=0"),
      "activities" => count_one("SELECT COUNT(*) FROM activities WHERE voided=0")
    }
  end

  defp count_one(sql) do
    %{rows: [[c]]} = Repo.query!(sql, [])
    c
  end

  # ── Rent schedules ─────────────────────────────────────────────────────────────

  def create_rent_schedule(s) do
    now = now()
    id = new_id()

    Repo.query!(
      """
      INSERT INTO rent_schedules
        (id, portfolio_id, holding_id, amount, currency, day_of_month, start_date, end_date,
         income_type, description, status, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?)
      """,
      [
        id,
        g(s, "portfolio_id"),
        g(s, "holding_id"),
        g(s, "amount"),
        g(s, "currency") || "EUR",
        g(s, "day_of_month") || 1,
        g(s, "start_date"),
        g(s, "end_date"),
        g(s, "income_type") || "dividend",
        g(s, "description"),
        now,
        now
      ]
    )

    get_rent_schedule(id)
  end

  def get_rent_schedule(id),
    do: one_map(Repo.query!("SELECT * FROM rent_schedules WHERE id = ?", [id]))

  def list_rent_schedules(filter \\ %{}) do
    where = []

    where =
      if g(filter, "include_inactive", false), do: where, else: where ++ ["status = 'active'"]

    {where, params} =
      if g(filter, "holding_id"),
        do: {where ++ ["holding_id = ?"], [g(filter, "holding_id")]},
        else: {where, []}

    clause = if where == [], do: "", else: "WHERE " <> Enum.join(where, " AND ")

    rows_to_maps(
      Repo.query!("SELECT * FROM rent_schedules #{clause} ORDER BY created_at", params)
    )
  end

  @rent_patch_cols ~w(amount day_of_month end_date description income_type status)

  def update_rent_schedule(id, patch) do
    case get_rent_schedule(id) do
      nil ->
        nil

      existing ->
        merged = Enum.map(@rent_patch_cols, fn col -> Map.get(patch, col, existing[col]) end)

        Repo.query!(
          """
          UPDATE rent_schedules SET amount=?, day_of_month=?, end_date=?, description=?,
            income_type=?, status=?, updated_at=? WHERE id=?
          """,
          merged ++ [now(), id]
        )

        get_rent_schedule(id)
    end
  end

  def set_rent_last_period(id, period) do
    Repo.query!("UPDATE rent_schedules SET last_period = ?, updated_at = ? WHERE id = ?", [
      period,
      now(),
      id
    ])

    :ok
  end

  @doc """
  Idempotently post one rent income activity for a (holding, period). The
  external_id is keyed on holding + period only, so re-running never duplicates.
  """
  def materialize_rent(r) do
    portfolio_id = g(r, "portfolio_id")
    ext = external_id("rent", [g(r, "holding_id"), g(r, "period")])

    case one_map(
           Repo.query!("SELECT * FROM activities WHERE portfolio_id = ? AND external_id = ?", [
             portfolio_id,
             ext
           ])
         ) do
      nil ->
        now = now()
        id = new_id()

        Repo.query!(
          """
          INSERT INTO activities
            (id, portfolio_id, holding_id, type, datetime, shares, price, fee, tax, currency, description,
             broker, asset_identifier_type, isin, symbol, external_id, voided, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, 1, ?, 0, 0, ?, ?, NULL, NULL, NULL, NULL, ?, 0, ?, ?)
          """,
          [
            id,
            portfolio_id,
            g(r, "holding_id"),
            g(r, "type"),
            g(r, "due_iso"),
            g(r, "amount"),
            g(r, "currency"),
            g(r, "description"),
            ext,
            now,
            now
          ]
        )

        %{"created" => true, "activity" => get_activity(id)}

      existing ->
        %{"created" => false, "activity" => existing}
    end
  end

  # ── Rent materializer (rent.ts) ────────────────────────────────────────────────

  @doc """
  Enumerate every rent period from start through min(now, end), inclusive. A
  period's due date is `day_of_month` (≤28, no rollover). Never posts into the
  future, which is what makes open-ended schedules safe.
  """
  def due_periods(start_iso, end_iso, day_of_month, now_dt) do
    start_dt = parse_dt(start_iso)
    end_dt = if end_iso in [nil, ""], do: nil, else: parse_dt(end_iso)

    collect_periods(start_dt.year, start_dt.month, day_of_month, start_dt, end_dt, now_dt, [], 0)
  end

  # Accept either a full RFC3339 datetime or a bare "YYYY-MM-DD" (start_date/
  # end_date are entered as plain dates); a bare date snaps to start-of-day UTC.
  defp parse_dt(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> DateTime.new!(Date.from_iso8601!(String.slice(iso, 0, 10)), ~T[00:00:00], "Etc/UTC")
    end
  end

  # Hard cap iterations as a runaway guard (~83 years of months), matching the earlier server.
  defp collect_periods(_y, _m, _dom, _start, _end, _now, acc, 1000), do: Enum.reverse(acc)

  defp collect_periods(y, m, dom, start_dt, end_dt, now_dt, acc, i) do
    due = DateTime.new!(Date.new!(y, m, dom), ~T[00:00:00], "Etc/UTC")

    cond do
      DateTime.compare(due, now_dt) == :gt ->
        Enum.reverse(acc)

      end_dt && DateTime.compare(due, end_dt) == :gt ->
        Enum.reverse(acc)

      true ->
        acc =
          if DateTime.compare(due, start_dt) in [:gt, :eq] do
            period = "#{y}-#{String.pad_leading(Integer.to_string(m), 2, "0")}"
            [%{"period" => period, "due" => DateTime.to_iso8601(due)} | acc]
          else
            acc
          end

        {ny, nm} = if m >= 12, do: {y + 1, 1}, else: {y, m + 1}
        collect_periods(ny, nm, dom, start_dt, end_dt, now_dt, acc, i + 1)
    end
  end

  @doc "Post any not-yet-booked rent for one schedule. Idempotent."
  def materialize_schedule(s, now_dt) do
    if g(s, "status") != "active" do
      %{"posted" => 0, "periods" => []}
    else
      periods =
        due_periods(g(s, "start_date"), g(s, "end_date"), g(s, "day_of_month"), now_dt)

      posted =
        Enum.flat_map(periods, fn p ->
          res =
            materialize_rent(%{
              "portfolio_id" => g(s, "portfolio_id"),
              "holding_id" => g(s, "holding_id"),
              "period" => p["period"],
              "due_iso" => p["due"],
              "type" => g(s, "income_type"),
              "amount" => g(s, "amount"),
              "currency" => g(s, "currency"),
              "description" => g(s, "description") || "Rent"
            })

          if res["created"], do: [p["period"]], else: []
        end)

      if periods != [],
        do: set_rent_last_period(g(s, "id"), List.last(periods)["period"])

      %{"posted" => length(posted), "periods" => posted}
    end
  end

  @doc """
  Materialize all active schedules locally (this call does not push to Parqet). Returns
  per-run totals; safe to call repeatedly (idempotent catch-up).
  """
  def materialize_all_rent do
    now_dt = DateTime.utc_now()
    schedules = list_rent_schedules(%{"include_inactive" => false})

    {posted, affected} =
      Enum.reduce(schedules, {0, MapSet.new()}, fn s, {posted, affected} ->
        r = materialize_schedule(s, now_dt)

        if r["posted"] > 0,
          do: {posted + r["posted"], MapSet.put(affected, s["portfolio_id"])},
          else: {posted, affected}
      end)

    %{
      "schedules" => length(schedules),
      "posted" => posted,
      "affected_portfolios" => MapSet.to_list(affected)
    }
  end

  # ── Equity (equity.ts) ─────────────────────────────────────────────────────────

  @doc "Net cash balance of a cash holding from its (non-voided) activities."
  def cash_balance(h) do
    list_activities(%{"portfolio_id" => h["portfolio_id"], "holding_id" => h["id"]})
    |> Enum.reduce(0.0, fn a, sum ->
      sum + Map.get(@cash_sign, a["type"], 0) * num(a["shares"]) * num(a["price"])
    end)
  end

  @doc "A cash holding is a liability once it carries a debt link or recorded principal."
  def is_liability?(h),
    do: h["kind"] == "cash" and (h["linked_holding_id"] != nil or h["principal"] != nil)

  @doc "Current value: latest non-voided quote, else net of buy/sell activities, else nil."
  def asset_value(h) do
    case list_quotes(h["id"]) do
      [] ->
        acts = list_activities(%{"portfolio_id" => h["portfolio_id"], "holding_id" => h["id"]})

        if acts == [] do
          nil
        else
          Enum.reduce(acts, 0.0, fn a, sum ->
            cond do
              a["type"] == "buy" -> sum + num(a["shares"]) * num(a["price"])
              a["type"] == "sell" -> sum - num(a["shares"]) * num(a["price"])
              true -> sum
            end
          end)
        end

      quotes ->
        List.last(quotes)["price"]
    end
  end

  @doc "Enrich a holding row with derived, human-meaningful fields + guidance for LLM clients."
  def annotate_holding(h) do
    cond do
      is_liability?(h) ->
        Map.merge(h, %{
          "outstanding_balance" => -cash_balance(h),
          "_note" =>
            "`principal` is the ORIGINAL loan at origination; `outstanding_balance` is current debt (computed from activities). Use outstanding_balance — not principal — as today's debt. See holding_equity for net equity/LTV."
        })

      h["kind"] in ["real_estate", "custom", "commodity"] ->
        value = asset_value(h)
        valued_by_quote = list_quotes(h["id"]) != []
        h = Map.put(h, "market_value", value)

        note =
          cond do
            value == nil and h["kind"] == "commodity" ->
              "Not yet valued. Market value = amount x purity x spot; record it with revalue_holding (stays local-only)."

            value == nil ->
              "Not yet valued. Record a value with revalue_holding."

            not valued_by_quote ->
              "market_value is carried at ACQUISITION COST (net of buy/sell activities); there is no revaluation quote. Use revalue_holding to set a current appraisal."

            true ->
              nil
          end

        if note, do: Map.put(h, "_note", note), else: h

      true ->
        h
    end
  end

  @doc "Per-object net equity and LTV for ONE portfolio, from LOCAL holdings only."
  def compute_holding_equity(portfolio_id) do
    base_currency = (get_portfolio(portfolio_id) || %{})["base_currency"] || "EUR"
    holdings = list_holdings(portfolio_id)
    by_id = Map.new(holdings, fn h -> {h["id"], h} end)
    liabilities = Enum.filter(holdings, &is_liability?/1)

    object_ids =
      holdings
      |> Enum.filter(&(&1["kind"] in ["real_estate", "custom", "commodity"]))
      |> Enum.map(& &1["id"])
      |> MapSet.new()

    object_ids =
      Enum.reduce(liabilities, object_ids, fn l, acc ->
        link = l["linked_holding_id"]
        if link && Map.has_key?(by_id, link), do: MapSet.put(acc, link), else: acc
      end)

    debt_of = fn l ->
      %{
        "holding_id" => l["id"],
        "name" => l["name"],
        "outstanding" => -cash_balance(l),
        "rate" => l["rate"]
      }
    end

    objects =
      Enum.map(MapSet.to_list(object_ids), fn oid ->
        h = by_id[oid]
        value = asset_value(h)
        debts = liabilities |> Enum.filter(&(&1["linked_holding_id"] == oid)) |> Enum.map(debt_of)
        total_debt = Enum.reduce(debts, 0.0, &(&1["outstanding"] + &2))

        %{
          "holding_id" => h["id"],
          "name" => h["name"],
          "kind" => h["kind"],
          "asset_value" => value,
          "liabilities" => debts,
          "total_debt" => total_debt,
          "equity" => if(value == nil, do: nil, else: value - total_debt),
          "ltv" => if(value && value != 0, do: total_debt / value, else: nil)
        }
      end)

    unlinked =
      liabilities
      |> Enum.filter(fn l ->
        link = l["linked_holding_id"]
        is_nil(link) or not Map.has_key?(by_id, link)
      end)
      |> Enum.map(debt_of)

    cash_accounts =
      holdings
      |> Enum.filter(&(&1["kind"] == "cash" and not is_liability?(&1)))
      |> Enum.map(fn h ->
        currency = h["currency"] || base_currency

        %{
          "holding_id" => h["id"],
          "name" => h["name"],
          "currency" => currency,
          "balance" => cash_balance(h),
          "in_base_currency" => currency == base_currency
        }
      end)

    base_cash =
      cash_accounts
      |> Enum.filter(& &1["in_base_currency"])
      |> Enum.reduce(0.0, &(&1["balance"] + &2))

    total_assets = Enum.reduce(objects, 0.0, &((&1["asset_value"] || 0) + &2))

    total_debt =
      Enum.reduce(objects, 0.0, &(&1["total_debt"] + &2)) +
        Enum.reduce(unlinked, 0.0, &(&1["outstanding"] + &2))

    %{
      "portfolio_id" => portfolio_id,
      "objects" => objects,
      "unlinked_liabilities" => unlinked,
      "cash_accounts" => cash_accounts,
      "portfolio_net_equity" => total_assets - total_debt + base_cash
    }
  end

  defp num(nil), do: 0.0
  defp num(n) when is_number(n), do: n
end
