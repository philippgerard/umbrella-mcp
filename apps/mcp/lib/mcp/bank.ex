defmodule Mcp.Bank do
  @moduledoc """
  The Bank context (§10.2) — PSD2/Enable Banking, the highest-sensitivity data in
  the umbrella. This module is the LOCAL surface: reads over the synced AISP cache
  (sessions/accounts/transactions/balances) and local curation
  (categories/nudges). It performs NO Enable Banking calls — the EB client, the
  sensitive `auth_*` tools (through the §13.5 gate), the SCA callback, and the sync
  jobs land in a later slice. With an empty `bank.db` (nothing adopted/synced yet)
  every read returns empty — fail-closed and safe to deploy.
  """
  import Ecto.Query
  alias Mcp.Repos.Bank, as: Repo

  alias Mcp.Bank.{
    Account,
    BalanceHistory,
    Category,
    CategoryRule,
    Nudge,
    Session,
    Transaction,
    TransactionCategory
  }

  @doc "Whether the Enable Banking client is configured (always false until the auth slice)."
  def eb_configured? do
    present(Application.get_env(:mcp, :eb_app_id)) and
      (present(Application.get_env(:mcp, :eb_private_key_path)) or
         present(Application.get_env(:mcp, :eb_private_key_pem)))
  end

  @doc "Daemon-style health: cache counts + whether live banking is wired up."
  def health do
    %{
      "status" => "ok",
      "eb_configured" => eb_configured?(),
      "sessions" => Repo.aggregate(Session, :count, :session_id),
      "accounts" => Repo.aggregate(Account, :count, :uid),
      "transactions" => Repo.aggregate(Transaction, :count, :entry_reference),
      "note" =>
        if(eb_configured?(),
          do: "Live banking configured.",
          else: "Read-only over the local cache; Enable Banking auth/sync not yet configured."
        )
    }
  end

  # ── sessions ─────────────────────────────────────────────────────────────────

  def list_sessions do
    rows = from(s in Session, order_by: [desc: s.created_at]) |> Repo.all()
    %{"sessions" => Enum.map(rows, &session_view/1)}
  end

  defp session_view(s) do
    %{
      "session_id" => s.session_id,
      "aspsp_name" => s.aspsp_name,
      "aspsp_country" => s.aspsp_country,
      "psu_type" => s.psu_type,
      "status" => s.status,
      "created_at" => s.created_at,
      "valid_until" => s.valid_until
    }
  end

  # ── accounts ─────────────────────────────────────────────────────────────────

  def list_accounts do
    rows = from(a in Account, order_by: [asc: a.name]) |> Repo.all()
    %{"accounts" => Enum.map(rows, &account_view/1)}
  end

  defp account_view(a) do
    %{
      "uid" => a.uid,
      "session_id" => a.session_id,
      "iban" => a.iban,
      "name" => a.name,
      "label" => a.label,
      "currency" => a.currency,
      "cash_account_type" => a.cash_account_type,
      "product" => a.product
    }
  end

  @doc "Set a user-facing label (rename) on an account. Returns {:ok, view} | {:error, msg}."
  def set_account_label(uid, label) when is_binary(uid) do
    case Repo.get(Account, uid) do
      nil ->
        {:error, "No account with uid #{uid}."}

      acc ->
        acc
        |> Ecto.Changeset.change(label: blank_to_nil(label))
        |> Repo.update()
        |> case do
          {:ok, updated} -> {:ok, account_view(updated)}
          {:error, cs} -> {:error, inspect(cs.errors)}
        end
    end
  end

  # ── transactions ─────────────────────────────────────────────────────────────

  @doc """
  Cached transactions for an account, newest first. Opts (string keys): `from`/`to`
  (YYYY-MM-DD booking-date bounds), `limit` (default 50, max 500), `offset`. Never
  returns `raw_json` (large + sensitive).
  """
  def list_transactions(opts) when is_map(opts) do
    case opts["account_uid"] do
      uid when is_binary(uid) and uid != "" ->
        limit = clamp(opts["limit"], 50, 500)
        offset = max(int(opts["offset"]) || 0, 0)

        q =
          from(t in Transaction,
            where: t.account_uid == ^uid,
            order_by: [desc: t.booking_date],
            limit: ^limit,
            offset: ^offset
          )
          |> maybe_where_gte(:booking_date, opts["from"])
          |> maybe_where_lte(:booking_date, opts["to"])

        {:ok, %{"account_uid" => uid, "transactions" => q |> Repo.all() |> Enum.map(&txn_view/1)}}

      _ ->
        {:error, "account_uid is required (from list_accounts)."}
    end
  end

  @doc """
  Cached transactions across ALL accounts in one booking-date range query —
  the batched read behind the timeline (one query instead of one per day per
  account). Same row shaping as `list_transactions/1` (never `raw_json`) plus
  `account_uid`, and the same per-day cap semantics: `per_day_limit` (default
  50, max 500) caps rows PER ACCOUNT PER BOOKING DATE, never per range.
  `from`/`to` are required inclusive YYYY-MM-DD bounds; rows come back newest
  booking date first.
  """
  def list_transactions_range(from, to, per_day_limit \\ 50)
      when is_binary(from) and is_binary(to) do
    limit = clamp(per_day_limit, 50, 500)

    txns =
      from(t in Transaction,
        where: t.booking_date >= ^from and t.booking_date <= ^to,
        order_by: [desc: t.booking_date],
        # Defensive backstop against an unbounded window materializing the whole
        # table into memory. The sole caller (Mcp.Timeline) bounds to <=31 days,
        # so this is never reached in practice; the per-(account,day) cap below
        # does the real shaping.
        limit: 10_000
      )
      |> Repo.all()
      |> Enum.group_by(&{&1.booking_date, &1.account_uid})
      |> Enum.flat_map(fn {_key, rows} -> Enum.take(rows, limit) end)
      |> Enum.sort_by(& &1.booking_date, :desc)
      |> Enum.map(fn t -> t |> txn_view() |> Map.put("account_uid", t.account_uid) end)

    %{"from" => from, "to" => to, "transactions" => txns}
  end

  defp txn_view(t) do
    %{
      "entry_reference" => t.entry_reference,
      "booking_date" => t.booking_date,
      "value_date" => t.value_date,
      "amount_cents" => t.amount_cents,
      "currency" => t.currency,
      "status" => t.status,
      "counterparty" => t.creditor_name || t.debtor_name,
      "merchant" => t.merchant_canonical || t.creditor_name || t.debtor_name,
      "remittance_info" => t.remittance_info
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # ── balances ─────────────────────────────────────────────────────────────────

  @doc "The latest balance snapshot per balance_type for an account."
  def latest_balances(uid) when is_binary(uid) and uid != "" do
    rows =
      from(b in BalanceHistory,
        where: b.account_uid == ^uid,
        order_by: [desc: b.snapshot_at]
      )
      |> Repo.all()

    latest =
      rows
      |> Enum.group_by(& &1.balance_type)
      |> Enum.map(fn {type, list} ->
        b = hd(list)

        %{
          "balance_type" => type,
          "amount_cents" => b.amount_cents,
          "currency" => b.currency,
          "snapshot_at" => b.snapshot_at
        }
      end)

    {:ok, %{"account_uid" => uid, "balances" => latest}}
  end

  def latest_balances(_), do: {:error, "account_uid is required."}

  @doc """
  The latest total balance across ALL accounts, summed per currency — one number
  per currency, no transactions. Per account the most recent snapshot wins
  (preferring `closingBooked` when several balance types share that snapshot).
  Empty history degrades to zero accounts / empty totals.
  """
  def latest_total_balance do
    # Load only each account's newest-snapshot rows (subquery join on
    # max(snapshot_at) per account) — the history table grows per sync per
    # account per balance type and must never be fully materialized here.
    newest =
      from(b in BalanceHistory,
        group_by: b.account_uid,
        select: %{account_uid: b.account_uid, max_at: max(b.snapshot_at)}
      )

    latest_per_account =
      from(b in BalanceHistory,
        join: m in subquery(newest),
        on: m.account_uid == b.account_uid and b.snapshot_at == m.max_at,
        order_by: [asc: b.balance_type]
      )
      |> Repo.all()
      |> Enum.group_by(& &1.account_uid)
      |> Enum.map(fn {_uid, at_newest} ->
        Enum.find(at_newest, &(&1.balance_type == "closingBooked")) || hd(at_newest)
      end)

    totals =
      latest_per_account
      |> Enum.group_by(& &1.currency)
      |> Enum.map(fn {currency, rows} ->
        %{
          "currency" => currency,
          "amount_cents" => rows |> Enum.map(&(&1.amount_cents || 0)) |> Enum.sum()
        }
      end)
      |> Enum.sort_by(& &1["currency"])

    %{
      "accounts" => length(latest_per_account),
      "totals" => totals,
      "as_of" => latest_per_account |> Enum.map(& &1.snapshot_at) |> Enum.max(fn -> nil end)
    }
  end

  # ── categories (local curation) ──────────────────────────────────────────────

  def list_categories do
    rows = from(c in Category, order_by: [asc: c.name]) |> Repo.all()
    %{"categories" => Enum.map(rows, &%{"id" => &1.id, "name" => &1.name, "kind" => &1.kind})}
  end

  @doc "Create a category. `kind` ∈ expense|income|transfer; name is case-insensitively unique."
  def create_category(name, kind) do
    name = String.trim(to_string(name))

    cond do
      name == "" ->
        {:error, "name is required."}

      kind not in ["expense", "income", "transfer"] ->
        {:error, "kind must be expense, income, or transfer."}

      category_name_taken?(name) ->
        {:error, "A category named #{inspect(name)} already exists."}

      true ->
        row = Repo.insert!(%Category{name: name, kind: kind, created_at: now_iso()})
        {:ok, %{"id" => row.id, "name" => row.name, "kind" => row.kind}}
    end
  end

  @doc "Delete a category by id and (explicitly, in one transaction) its rules + assignments."
  def delete_category(id) do
    case int(id) do
      nil ->
        {:error, "id must be an integer."}

      cid ->
        case Repo.get(Category, cid) do
          nil ->
            {:error, "No category with id #{cid}."}

          cat ->
            {:ok, _} =
              Repo.transaction(fn ->
                Repo.delete_all(from(tc in TransactionCategory, where: tc.category_id == ^cid))
                Repo.delete_all(from(r in CategoryRule, where: r.category_id == ^cid))
                Repo.delete!(cat)
              end)

            {:ok, %{"deleted" => cid}}
        end
    end
  end

  defp category_name_taken?(name) do
    down = String.downcase(name)
    from(c in Category, where: fragment("lower(?)", c.name) == ^down) |> Repo.exists?()
  end

  # ── nudges ───────────────────────────────────────────────────────────────────

  def list_nudges do
    rows =
      from(n in Nudge, where: is_nil(n.acknowledged_at), order_by: [desc: n.created_at])
      |> Repo.all()

    %{
      "nudges" =>
        Enum.map(
          rows,
          &%{
            "id" => &1.id,
            "kind" => &1.kind,
            "created_at" => &1.created_at,
            "payload" => decode(&1.payload_json)
          }
        )
    }
  end

  def ack_nudge(id) do
    case int(id) do
      nil ->
        {:error, "id must be an integer."}

      nid ->
        case Repo.get(Nudge, nid) do
          nil ->
            {:error, "No nudge with id #{nid}."}

          n ->
            n |> Ecto.Changeset.change(acknowledged_at: now_iso()) |> Repo.update()
            {:ok, %{"acknowledged" => nid}}
        end
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────────

  defp maybe_where_gte(q, _field, v) when v in [nil, ""], do: q
  defp maybe_where_gte(q, :booking_date, v), do: from(t in q, where: t.booking_date >= ^v)

  defp maybe_where_lte(q, _field, v) when v in [nil, ""], do: q
  defp maybe_where_lte(q, :booking_date, v), do: from(t in q, where: t.booking_date <= ^v)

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

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp decode(nil), do: nil

  defp decode(j),
    do:
      (case Jason.decode(j) do
         {:ok, v} -> v
         _ -> j
       end)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(v), do: v
  defp present(v) when is_binary(v) and v != "", do: true
  defp present(_), do: false
end
