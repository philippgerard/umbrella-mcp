defmodule Mcp.FoodMemoryTest do
  use ExUnit.Case, async: false

  alias Mcp.Food.{Lookup, Memory}
  alias Mcp.Repos.Food, as: Repo

  setup do
    food_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    llm_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Llm, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(food_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm_owner)
    end)

    :ok
  end

  test "normalization folds accents without merging distinct letters" do
    assert Memory.normalize_label("Grilled  Chicken-Breast!!") == "grilled chicken breast"
    assert Memory.normalize_label("Mañana oats") == "mañana oats"
    assert Memory.normalize_label("Maçana oats") == "maçana oats"

    refute Memory.normalize_label("Mañana oats") == Memory.normalize_label("Maçana oats")
  end

  test "NFC and NFD labels resolve the same confirmed memory" do
    nfc = "Crème brûlée"
    nfd = String.normalize(nfc, :nfd)

    assert Memory.normalize_label(nfc) == "crème brûlée"
    assert Memory.normalize_label(nfd) == "crème brûlée"
    assert :ok = Memory.put(memory(nfc, 220))

    assert %{
             "food_label" => ^nfc,
             "normalized_label" => "crème brûlée",
             "kcal_per_100g" => 220.0
           } = Memory.get(nfd)
  end

  test "lookup grants authority to the canonical Unicode memory identity" do
    nfc = "Crème brûlée"
    nfd = String.normalize(nfc, :nfd)

    assert :ok = Memory.put(memory(nfc, 220))
    assert {:ok, item} = Lookup.resolve_item(identified(nfd))

    assert item["food_label"] == nfc
    assert item["nutrition_source"] == "manual"
    assert item["nutrition_source_ref"] == "memory:crème brûlée"
    assert item["nutrients_per_100g"]["kcal_per_100g"] == 220.0
  end

  test "distinct formerly colliding accented labels round-trip independently" do
    assert :ok = Memory.put(memory("Mañana oats", 100))
    assert :ok = Memory.put(memory("Maçana oats", 200))

    assert %{"food_label" => "Mañana oats", "kcal_per_100g" => 100.0} =
             Memory.get("Mañana oats")

    assert %{"food_label" => "Maçana oats", "kcal_per_100g" => 200.0} =
             Memory.get("Maçana oats")
  end

  test "non-Latin labels retain identity and round-trip" do
    label = "東京 ラーメン 2026"

    assert Memory.normalize_label(label) == "東京 ラーメン 2026"
    assert :ok = Memory.put(memory(label, 88))

    assert %{"food_label" => ^label, "normalized_label" => ^label} = Memory.get(label)
  end

  test "semantic marks in non-Latin scripts do not collapse distinct labels" do
    assert Memory.normalize_label("दाल") != Memory.normalize_label("दिल")
    assert :ok = Memory.put(memory("दाल", 120))

    assert %{"food_label" => "दाल", "kcal_per_100g" => 120.0} = Memory.get("दाल")
    assert Memory.get("दिल") == nil
  end

  test "semantic Latin diacritics remain distinct exact identities" do
    assert Memory.normalize_label("bún") != Memory.normalize_label("bun")
    assert :ok = Memory.put(memory("bún", 109))

    assert %{"food_label" => "bún", "kcal_per_100g" => 109.0} = Memory.get("bún")
    assert Memory.get("bun") == nil
  end

  test "a matching legacy ASCII key is read through its stored original label" do
    insert_legacy!("ma ana oats", "Mañana oats", 123)

    assert %{
             "food_label" => "Mañana oats",
             "normalized_label" => "mañana oats",
             "kcal_per_100g" => 123.0
           } = Memory.get("Mañana oats")
  end

  test "a legacy collision cannot authorize a different requested label" do
    insert_legacy!("ma ana oats", "Mañana oats", 123)

    assert Memory.get("Maçana oats") == nil
    assert Memory.get("ma ana oats") == nil
  end

  test "lookup falls through instead of granting authority to a colliding legacy row" do
    previous_request = Application.get_env(:mcp, :llm_request)
    owner = self()

    Application.put_env(:mcp, :llm_request, fn module, _model, _messages, _opts ->
      send(owner, {:llm_request, module})
      {:error, "expected memory miss"}
    end)

    on_exit(fn -> restore_env(:llm_request, previous_request) end)
    insert_legacy!("ma ana oats", "Mañana oats", 123)

    assert {:error, error} = Lookup.resolve_item(identified("Maçana oats"))
    assert error =~ "expected memory miss"
    assert_received {:llm_request, Mcp.Llm.Providers.OpenRouter}
  end

  test "put refuses to overwrite a legacy row belonging to another canonical label" do
    insert_legacy!("ma ana oats", "Mañana oats", 123)

    assert {:error, :key_conflict} = Memory.put(memory("ma ana oats", 999))

    assert [["Mañana oats", 123.0]] =
             Repo.query!(
               "SELECT food_label, kcal_per_100g FROM food_memory WHERE normalized_label = ?",
               ["ma ana oats"]
             ).rows
  end

  test "put adopts a matching legacy identity under the new key without deleting history" do
    insert_legacy!("ma ana oats", "Mañana oats", 123)

    assert :ok = Memory.put(memory("Mañana oats", 222))

    assert [["ma ana oats", "Mañana oats", 123.0], ["mañana oats", "Mañana oats", 222.0]] =
             Repo.query!("""
             SELECT normalized_label, food_label, kcal_per_100g
             FROM food_memory
             WHERE normalized_label IN ('ma ana oats', 'mañana oats')
             ORDER BY normalized_label
             """).rows

    assert %{"normalized_label" => "mañana oats", "kcal_per_100g" => 222.0} =
             Memory.get("Mañana oats")
  end

  test "ordinary ASCII punctuation remains compatible" do
    assert :ok = Memory.put(memory("Mom's Lasagna", 180))

    assert %{"food_label" => "Mom's Lasagna", "kcal_per_100g" => 180.0} =
             Memory.get("MOM'S LASAGNA!")
  end

  defp insert_legacy!(normalized_label, food_label, kcal) do
    Repo.query!(
      """
      INSERT INTO food_memory (
        normalized_label, food_label, kcal_per_100g,
        hit_count, last_confirmed_at, created_at
      ) VALUES (?, ?, ?, 1, 0, 0)
      """,
      [normalized_label, food_label, kcal]
    )
  end

  defp memory(food_label, kcal) do
    %{
      "food_label" => food_label,
      "nutrition_source" => "manual",
      "nutrition_source_ref" => "manual",
      "per100g" => %{
        "kcal_per_100g" => kcal,
        "protein_per_100g" => 1,
        "carbs_per_100g" => 2,
        "fat_per_100g" => 3
      },
      "typical_portion_g" => 100,
      "typical_portion_desc" => "1 serving"
    }
  end

  defp identified(label) do
    %{
      "label" => label,
      "identity_kind" => "homemade",
      "identity_confidence" => "high",
      "portion_g" => 100,
      "portion_desc" => "100g",
      "portion_confidence" => "high",
      "suggested_search_terms" => [],
      "barcode_hint" => nil,
      "nutrition_label" => nil,
      "dish_role" => "snack",
      "cuisine" => "other"
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
