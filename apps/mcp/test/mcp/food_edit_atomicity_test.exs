defmodule Mcp.FoodEditAtomicityTest do
  use ExUnit.Case, async: false

  alias Mcp.Food
  alias Mcp.Food.{Edit, Entry, Memory}
  alias Mcp.Repos.Food, as: Repo

  @memory_write_event [:mcp, :food, :edit, :memory_write]
  @repo_query_event [:mcp, :repo, :query]

  @tag :tmp_dir
  test "overlapping edits serialize item and exact-memory state to the latest write", %{
    tmp_dir: tmp_dir
  } do
    instance = start_real_food_repo!(tmp_dir)
    previous = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(instance)
    on_exit(fn -> Repo.put_dynamic_repo(previous) end)

    entry =
      Repo.insert!(%Entry{
        logged_at: 0,
        eaten_at: 0,
        local_date: "2026-08-12",
        input_modality: "text",
        status: "needs_review"
      })

    Food.persist_pipeline_items(entry.id, [resolved_item()])
    Food.recalc_entry_totals(entry.id)
    item_id = one("SELECT id FROM food_items WHERE entry_id = ?", [entry.id])

    parent = self()
    first_ref = make_ref()

    first =
      Task.async(fn ->
        Repo.put_dynamic_repo(instance)

        receive do
          {:start, ^first_ref} ->
            Edit.update_item(complete_update(item_id, 200, 10, 20, 5))
        end
      end)

    first_handler = {__MODULE__, :first_memory, first_ref}

    :ok =
      :telemetry.attach(
        first_handler,
        @memory_write_event,
        fn _event, measurements, metadata, _config ->
          if self() == first.pid do
            :telemetry.detach(first_handler)

            send(
              parent,
              {:first_inside_memory_boundary, first_ref, self(), measurements, metadata}
            )

            receive do
              {:commit_first, ^first_ref} -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(first_handler) end)
    send(first.pid, {:start, first_ref})

    assert_receive {:first_inside_memory_boundary, ^first_ref, first_pid, %{}, %{}}, 1_000

    second_ref = make_ref()

    second =
      Task.async(fn ->
        Repo.put_dynamic_repo(instance)
        send(parent, {:second_ready, second_ref, self()})

        receive do
          {:start, ^second_ref} ->
            Edit.update_item(complete_update(item_id, 400, 20, 40, 10))
        end
      end)

    assert_receive {:second_ready, ^second_ref, second_pid}, 1_000
    second_handler = {__MODULE__, :second_preflight, second_ref}

    :ok =
      :telemetry.attach(
        second_handler,
        @repo_query_event,
        fn _event, _measurements, metadata, _config ->
          if self() == second_pid and metadata.repo == Repo and
               String.contains?(metadata.query, "SELECT * FROM food_items WHERE id = ?") do
            :telemetry.detach(second_handler)
            send(parent, {:second_read_while_first_open, second_ref, self()})

            receive do
              {:continue_second, ^second_ref} -> :ok
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(second_handler) end)
    send(second.pid, {:start, second_ref})

    assert_receive {:second_read_while_first_open, ^second_ref, ^second_pid}, 1_000

    send(first_pid, {:commit_first, first_ref})
    assert {:ok, %{"item" => %{"kcal" => 200.0}}} = Task.await(first, 2_000)

    send(second_pid, {:continue_second, second_ref})
    assert {:ok, %{"item" => %{"kcal" => 400.0}}} = Task.await(second, 2_000)

    assert [
             [400.0, 20.0, 40.0, 10.0, "manual", "high"]
           ] =
             rows(
               "SELECT kcal, protein_g, carbs_g, fat_g, nutrition_source, nutrition_confidence FROM food_items WHERE id = ?",
               [item_id]
             )

    assert %{
             "food_label" => "Shared oats",
             "kcal_per_100g" => 200.0,
             "protein_per_100g" => 10.0,
             "carbs_per_100g" => 20.0,
             "fat_per_100g" => 5.0,
             "typical_portion_g" => 200.0
           } = Memory.get("Shared oats")
  end

  defp complete_update(item_id, kcal, protein, carbs, fat) do
    %{
      "id" => item_id,
      "kcal" => kcal,
      "protein_g" => protein,
      "carbs_g" => carbs,
      "fat_g" => fat
    }
  end

  defp resolved_item do
    %{
      "food_label" => "Shared oats",
      "identity_source" => "llm",
      "identity_confidence" => "high",
      "identity_kind" => "generic",
      "portion_source" => "llm",
      "portion_confidence" => "high",
      "portion_g" => 200,
      "portion_desc" => "1 bowl",
      "nutrition_source" => "llm",
      "nutrition_source_ref" => "llm:model",
      "nutrition_confidence" => "low",
      "nutrients_per_100g" => %{
        "kcal_per_100g" => 68,
        "protein_per_100g" => 2.4,
        "carbs_per_100g" => 12,
        "fat_per_100g" => 1.4
      },
      "dish_role" => "main",
      "cuisine" => "other"
    }
  end

  defp one(sql, params), do: rows(sql, params) |> hd() |> hd()
  defp rows(sql, params), do: Repo.query!(sql, params).rows

  defp start_real_food_repo!(tmp_dir) do
    path = Path.join(tmp_dir, "food-edit-atomicity.db")
    initialize_wal_database!(path)
    name = Module.concat(__MODULE__, ConcurrentRepo)

    start_supervised!(
      Supervisor.child_spec(
        {Repo,
         [
           name: name,
           database: path,
           pool: DBConnection.ConnectionPool,
           pool_size: 2,
           telemetry_prefix: [:mcp, :repo],
           journal_mode: nil,
           busy_timeout: 5_000,
           migration_source: "ecto_schema_migrations",
           log: false
         ]},
        id: name
      )
    )

    migrate!(name)
    name
  end

  defp migrate!(name) do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)

    try do
      path = Application.app_dir(:mcp, "priv/repos/foodlog/migrations")
      Ecto.Migrator.run(Repo, path, :up, all: true, dynamic_repo: name, log: false)
    after
      Code.compiler_options(ignore_module_conflict: previous || false)
    end
  end

  defp initialize_wal_database!(path) do
    {:ok, database} = Exqlite.Sqlite3.open(path)

    try do
      :ok = Exqlite.Sqlite3.execute(database, "PRAGMA journal_mode=WAL")
    after
      :ok = Exqlite.Sqlite3.close(database)
    end
  end
end
