defmodule Mcp.Bank.Curation do
  @moduledoc """
  Local curation (§10.2): category rules, merchant aliases, and the deterministic
  matching engine that applies them. NO Enable Banking calls — pure local SQLite.

  **Regex is DISABLED in this build.** User-supplied regexes are a ReDoS vector and
  the design mandates the `re2` linear-time engine; until that NIF is verified to
  build on arm64 (a release gate, §10.2), `add_*` rejects `match_type: "regex"` and
  the matcher treats any pre-existing regex row as a non-match (never `:re`/PCRE).
  `contains` and `exact` are fully supported.

  Manual category assignments (`source: "manual"`) are pinned — the rule engine
  never overwrites them, so they survive re-sync and re-categorization.
  """
  import Ecto.Query
  alias Mcp.Repos.Bank, as: Repo
  alias Mcp.Bank.{Category, CategoryRule, MerchantAlias, Transaction, TransactionCategory}

  @match_types ~w(contains exact)
  @match_fields ~w(counterparty remittance any)

  # ── category rules ───────────────────────────────────────────────────────────

  def list_category_rules do
    rows = from(r in CategoryRule, order_by: [asc: r.priority, asc: r.id]) |> Repo.all()
    %{"rules" => Enum.map(rows, &rule_view/1)}
  end

  def add_category_rule(p) when is_map(p) do
    with :ok <- validate_match_type(p["match_type"]),
         :ok <- validate_in(p["match_field"], @match_fields, "match_field"),
         :ok <- validate_pattern(p["pattern"]),
         {:ok, cid} <- require_category(p["category_id"]),
         :ok <- validate_direction(p["direction"]) do
      row =
        Repo.insert!(%CategoryRule{
          category_id: cid,
          priority: int(p["priority"]) || 100,
          match_field: p["match_field"],
          match_type: p["match_type"],
          pattern: p["pattern"],
          direction: nil_if_blank(p["direction"]),
          min_cents: int(p["min_cents"]),
          max_cents: int(p["max_cents"]),
          account_uid: nil_if_blank(p["account_uid"]),
          enabled: 1,
          created_at: now_iso()
        })

      %{"applied" => applied} = recategorize(%{})
      {:ok, %{"rule" => rule_view(row), "recategorized" => applied}}
    end
  end

  def delete_category_rule(id) do
    case int(id) do
      nil ->
        {:error, "id must be an integer."}

      rid ->
        case Repo.get(CategoryRule, rid) do
          nil ->
            {:error, "No rule with id #{rid}."}

          rule ->
            Repo.transaction(fn ->
              Repo.delete_all(from(tc in TransactionCategory, where: tc.rule_id == ^rid))
              Repo.delete!(rule)
            end)

            %{"applied" => applied} = recategorize(%{})
            {:ok, %{"deleted" => rid, "recategorized" => applied}}
        end
    end
  end

  # ── manual category override ─────────────────────────────────────────────────

  @doc "Pin (source=manual) or clear (category_id=nil) a transaction's category."
  def set_transaction_category(account_uid, entry_reference, category_id) do
    cond do
      not txn_exists?(account_uid, entry_reference) ->
        {:error, "No such transaction (#{account_uid}, #{entry_reference})."}

      is_nil(category_id) ->
        Repo.delete_all(
          from(tc in TransactionCategory,
            where: tc.account_uid == ^account_uid and tc.entry_reference == ^entry_reference
          )
        )

        {:ok, %{"cleared" => true}}

      true ->
        case require_category(category_id) do
          {:ok, cid} ->
            upsert_assignment(account_uid, entry_reference, cid, "manual", nil)

            {:ok,
             %{
               "account_uid" => account_uid,
               "entry_reference" => entry_reference,
               "category_id" => cid,
               "source" => "manual"
             }}

          err ->
            err
        end
    end
  end

  # ── the categorize engine ────────────────────────────────────────────────────

  @doc "Re-apply enabled rules to all non-manual transactions (optionally one account)."
  def recategorize(opts) when is_map(opts) do
    account = nil_if_blank(opts["account_uid"])
    rules = enabled_rules()
    manual = manual_keys()

    txns =
      from(t in Transaction)
      |> maybe_account(account)
      |> Repo.all()

    {applied, cleared} =
      Enum.reduce(txns, {0, 0}, fn t, {a, c} ->
        key = {t.account_uid, t.entry_reference}

        cond do
          MapSet.member?(manual, key) ->
            {a, c}

          rule = first_matching_rule(rules, t) ->
            upsert_assignment(t.account_uid, t.entry_reference, rule.category_id, "rule", rule.id)
            {a + 1, c}

          true ->
            n = clear_rule_assignment(t.account_uid, t.entry_reference)
            {a, c + n}
        end
      end)

    %{"applied" => applied, "cleared" => cleared}
  end

  # ── merchant aliases + normalization ─────────────────────────────────────────

  def list_merchant_aliases do
    rows = from(a in MerchantAlias, order_by: [asc: a.priority, asc: a.id]) |> Repo.all()
    %{"aliases" => Enum.map(rows, &alias_view/1)}
  end

  def add_merchant_alias(p) when is_map(p) do
    with :ok <- validate_match_type(p["match_type"]),
         :ok <- validate_pattern(p["pattern"]),
         :ok <- validate_alias_contains(p["match_type"], p["pattern"]),
         {:ok, canonical} <- require_nonblank(p["canonical"], "canonical") do
      row =
        Repo.insert!(%MerchantAlias{
          match_type: p["match_type"],
          pattern: p["pattern"],
          canonical: canonical,
          priority: int(p["priority"]) || 100,
          enabled: 1,
          created_at: now_iso()
        })

      %{"updated" => updated} = normalize_merchants(%{})
      {:ok, %{"alias" => alias_view(row), "normalized" => updated}}
    end
  end

  def delete_merchant_alias(id) do
    case int(id) do
      nil ->
        {:error, "id must be an integer."}

      aid ->
        case Repo.get(MerchantAlias, aid) do
          nil ->
            {:error, "No alias with id #{aid}."}

          a ->
            Repo.delete!(a)
            %{"updated" => updated} = normalize_merchants(%{})
            {:ok, %{"deleted" => aid, "normalized" => updated}}
        end
    end
  end

  @doc "Recompute merchant_canonical for transactions (optionally one account)."
  def normalize_merchants(opts) when is_map(opts) do
    account = nil_if_blank(opts["account_uid"])
    aliases = enabled_aliases()

    txns = from(t in Transaction) |> maybe_account(account) |> Repo.all()

    updated =
      Enum.reduce(txns, 0, fn t, acc ->
        raw = t.creditor_name || t.debtor_name
        canonical = canonical_for(raw, aliases)

        if canonical != t.merchant_canonical do
          from(x in Transaction,
            where: x.account_uid == ^t.account_uid and x.entry_reference == ^t.entry_reference
          )
          |> Repo.update_all(set: [merchant_canonical: canonical])

          acc + 1
        else
          acc
        end
      end)

    %{"updated" => updated}
  end

  @doc "Top raw counterparty spellings by transaction count (alias suggestion source)."
  def suggest_merchant_aliases(opts) when is_map(opts) do
    limit = clamp(opts["limit"], 30, 100)

    rows =
      from(t in Transaction,
        where: not is_nil(t.creditor_name) or not is_nil(t.debtor_name),
        group_by: coalesce(t.creditor_name, t.debtor_name),
        select: %{raw: coalesce(t.creditor_name, t.debtor_name), count: count(t.entry_reference)},
        order_by: [desc: count(t.entry_reference)],
        limit: ^limit
      )
      |> Repo.all()

    %{
      "suggestions" =>
        Enum.map(
          rows,
          &%{
            "raw" => &1.raw,
            "count" => &1.count,
            "current_canonical" => canonical_for(&1.raw, enabled_aliases())
          }
        )
    }
  end

  # ── matching predicates (contains/exact; regex disabled) ─────────────────────

  defp first_matching_rule(rules, txn), do: Enum.find(rules, &rule_matches?(&1, txn))

  defp rule_matches?(rule, t) do
    direction_ok?(rule, t) and amount_ok?(rule, t) and account_ok?(rule, t) and
      field_matches?(rule, t)
  end

  defp direction_ok?(%{direction: nil}, _t), do: true
  defp direction_ok?(%{direction: "in"}, t), do: t.amount_cents > 0
  defp direction_ok?(%{direction: "out"}, t), do: t.amount_cents < 0
  defp direction_ok?(_, _), do: true

  defp amount_ok?(rule, t) do
    abs_c = abs(t.amount_cents)

    (is_nil(rule.min_cents) or abs_c >= rule.min_cents) and
      (is_nil(rule.max_cents) or abs_c <= rule.max_cents)
  end

  defp account_ok?(%{account_uid: nil}, _t), do: true
  defp account_ok?(%{account_uid: uid}, t), do: uid == t.account_uid

  defp field_matches?(rule, t) do
    haystacks =
      case rule.match_field do
        "counterparty" -> [t.creditor_name || t.debtor_name]
        "remittance" -> [t.remittance_info]
        _any -> [t.creditor_name || t.debtor_name, t.remittance_info]
      end

    Enum.any?(haystacks, &text_matches?(rule.match_type, rule.pattern, &1))
  end

  defp text_matches?(_type, _pattern, nil), do: false
  defp text_matches?("contains", pattern, hay), do: String.contains?(down(hay), down(pattern))
  defp text_matches?("exact", pattern, hay), do: down(hay) == down(pattern)
  # regex is disabled in this build (re2 gate) — never matches, never crashes.
  defp text_matches?(_other, _pattern, _hay), do: false

  defp canonical_for(nil, _aliases), do: nil

  defp canonical_for(raw, aliases) do
    case Enum.find(aliases, &alias_matches?(&1, raw)) do
      nil -> base_normalize(raw)
      a -> a.canonical
    end
  end

  defp alias_matches?(a, raw), do: text_matches?(a.match_type, a.pattern, raw)

  # Conservative base normalization: NFC + lowercase + whitespace collapse.
  defp base_normalize(raw) do
    raw
    |> String.normalize(:nfc)
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  # ── persistence helpers ──────────────────────────────────────────────────────

  defp enabled_rules do
    from(r in CategoryRule, where: r.enabled == 1, order_by: [asc: r.priority, asc: r.id])
    |> Repo.all()
  end

  defp enabled_aliases do
    from(a in MerchantAlias, where: a.enabled == 1, order_by: [asc: a.priority, asc: a.id])
    |> Repo.all()
  end

  defp manual_keys do
    from(tc in TransactionCategory,
      where: tc.source == "manual",
      select: {tc.account_uid, tc.entry_reference}
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp upsert_assignment(account_uid, entry_reference, category_id, source, rule_id) do
    Repo.insert!(
      %TransactionCategory{
        account_uid: account_uid,
        entry_reference: entry_reference,
        category_id: category_id,
        source: source,
        rule_id: rule_id,
        assigned_at: now_iso()
      },
      on_conflict: {:replace, [:category_id, :source, :rule_id, :assigned_at]},
      conflict_target: [:account_uid, :entry_reference]
    )
  end

  defp clear_rule_assignment(account_uid, entry_reference) do
    {n, _} =
      from(tc in TransactionCategory,
        where:
          tc.account_uid == ^account_uid and tc.entry_reference == ^entry_reference and
            tc.source == "rule"
      )
      |> Repo.delete_all()

    n
  end

  defp txn_exists?(account_uid, entry_reference) do
    from(t in Transaction,
      where: t.account_uid == ^account_uid and t.entry_reference == ^entry_reference
    )
    |> Repo.exists?()
  end

  defp maybe_account(q, nil), do: q
  defp maybe_account(q, uid), do: from(t in q, where: t.account_uid == ^uid)

  # ── views ────────────────────────────────────────────────────────────────────

  defp rule_view(r) do
    %{
      "id" => r.id,
      "category_id" => r.category_id,
      "priority" => r.priority,
      "match_field" => r.match_field,
      "match_type" => r.match_type,
      "pattern" => r.pattern,
      "direction" => r.direction,
      "min_cents" => r.min_cents,
      "max_cents" => r.max_cents,
      "account_uid" => r.account_uid,
      "enabled" => r.enabled == 1
    }
  end

  defp alias_view(a) do
    %{
      "id" => a.id,
      "match_type" => a.match_type,
      "pattern" => a.pattern,
      "canonical" => a.canonical,
      "priority" => a.priority,
      "enabled" => a.enabled == 1
    }
  end

  # ── validation ───────────────────────────────────────────────────────────────

  defp validate_match_type(t) when t in @match_types, do: :ok

  defp validate_match_type("regex"),
    do:
      {:error,
       "Regex matching is not enabled in this build (pending a verified re2 build, ReDoS-safe). Use match_type contains or exact."}

  defp validate_match_type(_), do: {:error, "match_type must be contains or exact."}

  defp validate_in(v, allowed, field) do
    if v in allowed,
      do: :ok,
      else: {:error, "#{field} must be one of: #{Enum.join(allowed, ", ")}."}
  end

  defp validate_pattern(p) when is_binary(p) and p != "" do
    if String.length(p) > 200, do: {:error, "pattern too long (max 200)."}, else: :ok
  end

  defp validate_pattern(_), do: {:error, "pattern is required."}

  # contains with <4 chars is too broad (matches everything) — as in the earlier TypeScript server.
  defp validate_alias_contains("contains", p) when byte_size(p) < 4,
    do: {:error, "a contains alias needs at least 4 characters."}

  defp validate_alias_contains(_t, _p), do: :ok

  defp validate_direction(d) when d in [nil, "", "in", "out"], do: :ok
  defp validate_direction(_), do: {:error, "direction must be in, out, or omitted."}

  defp require_category(id) do
    case int(id) do
      nil ->
        {:error, "category_id is required (an integer from list_categories)."}

      cid ->
        if Repo.get(Category, cid), do: {:ok, cid}, else: {:error, "No category with id #{cid}."}
    end
  end

  defp require_nonblank(v, field) when is_binary(v) do
    t = String.trim(v)
    if t == "", do: {:error, "#{field} is required."}, else: {:ok, t}
  end

  defp require_nonblank(_, field), do: {:error, "#{field} is required."}

  # ── small helpers ────────────────────────────────────────────────────────────

  defp clamp(n, default, max) do
    case int(n) do
      i when is_integer(i) and i > 0 -> min(i, max)
      _ -> default
    end
  end

  defp int(n) when is_integer(n), do: n

  defp int(n) when is_binary(n),
    do:
      (case Integer.parse(n) do
         {i, _} -> i
         :error -> nil
       end)

  defp int(_), do: nil
  defp down(s), do: s |> to_string() |> String.downcase()
  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp nil_if_blank(v) when v in [nil, ""], do: nil
  defp nil_if_blank(v), do: v
end
