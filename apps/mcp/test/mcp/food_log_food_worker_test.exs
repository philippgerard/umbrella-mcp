defmodule Mcp.FoodLogFoodWorkerTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import Ecto.Query

  alias Mcp.Food
  alias Mcp.Food.{Entry, Item, LogFoodWorker}
  alias Mcp.Repos.Food, as: Repo

  setup do
    owners =
      for repo <- [Repo, Mcp.Repos.Llm, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    store = Path.join(System.tmp_dir!(), "food-worker-#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)

    previous = %{
      image_store_path: Application.get_env(:mcp, :image_store_path),
      llm_request: Application.get_env(:mcp, :llm_request),
      food_analysis_enqueue: Application.get_env(:mcp, :food_analysis_enqueue),
      sync_failures_record: Application.get_env(:mcp, :sync_failures_record)
    }

    Application.put_env(:mcp, :image_store_path, store)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> restore_env(key, value) end)
      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
      File.rm_rf(store)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)

  defp stub_llm(fun), do: Application.put_env(:mcp, :llm_request, fun)

  defp model_json(json),
    do: {:ok, %{text: Jason.encode!(json), usage: %{}, model: "stub/model"}}

  defp item_payload do
    %{
      "label" => "Cooked rice",
      "identity_kind" => "generic",
      "identity_confidence" => "high",
      "portion_g" => 200,
      "portion_desc" => "1 cup",
      "portion_confidence" => "high",
      "suggested_search_terms" => ["rice"],
      "dish_role" => "main",
      "cuisine" => "other"
    }
  end

  defp stub_successful_analysis do
    stub_llm(fn _provider, _model, _messages, opts ->
      case opts[:task] do
        "identify" ->
          model_json(%{"items" => [item_payload()]})

        "verify" ->
          model_json(%{
            "verdicts" => [
              %{
                "consistent" => true,
                "reason" => "same cooked food",
                "corrected_per_100g" => nil
              }
            ]
          })
      end
    end)
  end

  defp insert_ciqual_rice! do
    Repo.query!(
      "INSERT INTO ciqual_foods (alim_code, food_label, food_group, kcal_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g, ingested_at) VALUES (?,?,?,?,?,?,?,0)",
      [9104, "Rice, white, cooked", "cereal products", 130.0, 2.7, 28.0, 0.3]
    )
  end

  defp noisy_jpeg(side \\ 120) do
    raw = :crypto.strong_rand_bytes(side * side * 3)
    {:ok, image} = Vix.Vips.Image.new_from_binary(raw, side, side, 3, :VIPS_FORMAT_UCHAR)
    {:ok, jpeg} = Image.write(image, :memory, suffix: ".jpg", quality: 90)
    jpeg
  end

  defp image_args(extra \\ %{}) do
    Map.merge(
      %{
        "image_base64" => Base.encode64(noisy_jpeg()),
        "image_mime" => "image/jpeg",
        "client_request_id" => "photo-#{System.unique_integer([:positive])}"
      },
      extra
    )
  end

  defp job(entry_id, attempt \\ 1) do
    %Oban.Job{
      id: entry_id,
      args: %{"entry_id" => entry_id},
      attempt: attempt,
      max_attempts: 3
    }
  end

  test "photo logging returns a durable queued receipt without running the LLM inline" do
    parent = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(parent, :llm_called)
      model_json(%{"items" => [item_payload()]})
    end)

    assert {:ok, response} = Food.log_food(image_args())
    entry_id = response["entry"]["id"]

    assert response["entry"]["status"] == "unanalyzed"
    assert response["entry"]["analysis"]["state"] == "queued"
    assert response["items"] == []
    refute_received :llm_called
    assert_enqueued(worker: LogFoodWorker, args: %{"entry_id" => entry_id})
  end

  test "distinct explicit ids can intentionally log the same inline photo twice" do
    args = image_args()

    assert {:ok, first} =
             Food.log_food(Map.put(args, "client_request_id", "repeat-photo-1"))

    assert {:ok, second} =
             Food.log_food(Map.put(args, "client_request_id", "repeat-photo-2"))

    refute first["entry"]["id"] == second["entry"]["id"]
    assert Repo.aggregate(Entry, :count, :id) == 2
  end

  test "concurrent retries with one client_request_id reserve one entry" do
    args = image_args(%{"client_request_id" => "concurrent-photo"})

    results =
      1..2
      |> Task.async_stream(fn _ -> Food.log_food(args) end,
        max_concurrency: 2,
        ordered: false,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, first}, {:ok, second}] = results
    assert first["entry"]["id"] == second["entry"]["id"]
    assert Repo.aggregate(Entry, :count, :id) == 1
  end

  test "a successful worker finalizes once and exposes macros through get_entry" do
    insert_ciqual_rice!()
    stub_successful_analysis()

    assert {:ok, response} = Food.log_food(image_args())
    entry_id = response["entry"]["id"]

    assert :ok = LogFoodWorker.perform(job(entry_id))
    assert {:ok, entry} = Food.get_entry(entry_id)
    assert entry["status"] == "needs_review"
    assert entry["analysis"]["state"] == "complete"
    assert entry["kcal"] > 0
    assert [%{"food_label" => "Cooked rice"}] = entry["items"]

    # Simulates a deploy/crash after the Food transaction committed but before
    # Oban acknowledged the job. Retrying must not duplicate items or totals.
    assert :ok = LogFoodWorker.perform(job(entry_id, 2))
    assert Repo.one(from(i in Item, where: i.entry_id == ^entry_id, select: count(i.id))) == 1
  end

  test "concurrent executions of the same attempt run one paid analysis" do
    insert_ciqual_rice!()
    parent = self()

    stub_llm(fn _provider, _model, _messages, opts ->
      case opts[:task] do
        "identify" ->
          send(parent, {:llm_started, self()})

          receive do
            :continue_analysis -> model_json(%{"items" => [item_payload()]})
          end

        "verify" ->
          model_json(%{
            "verdicts" => [
              %{
                "consistent" => true,
                "reason" => "same cooked food",
                "corrected_per_100g" => nil
              }
            ]
          })
      end
    end)

    assert {:ok, response} = Food.log_food(image_args())
    entry_id = response["entry"]["id"]

    first = Task.async(fn -> LogFoodWorker.perform(job(entry_id)) end)
    assert_receive {:llm_started, worker_pid}

    second = Task.async(fn -> LogFoodWorker.perform(job(entry_id)) end)
    assert Task.await(second) == :ok

    send(worker_pid, :continue_analysis)
    assert Task.await(first) == :ok
    refute_receive {:llm_started, _other_pid}

    assert Repo.one(from(i in Item, where: i.entry_id == ^entry_id, select: count(i.id))) == 1
  end

  test "a temporary 402 retries the same entry and succeeds after refill" do
    insert_ciqual_rice!()

    stub_llm(fn _provider, _model, _messages, _opts ->
      {:error, "OpenRouter 402: Insufficient credits"}
    end)

    assert {:ok, response} = Food.log_food(image_args())
    entry_id = response["entry"]["id"]

    assert {:error, _reason} = LogFoodWorker.perform(job(entry_id, 1))
    assert {:ok, pending} = Food.get_entry(entry_id)
    assert pending["status"] == "unanalyzed"
    assert pending["analysis"]["state"] == "retrying"
    refute pending["status_reason"] =~ "Insufficient credits"

    stub_successful_analysis()
    assert :ok = LogFoodWorker.perform(job(entry_id, 2))
    assert {:ok, complete} = Food.get_entry(entry_id)
    assert complete["status"] == "needs_review"
    assert complete["analysis"]["state"] == "complete"
  end

  test "the final temporary-credit failure becomes explicit and terminal" do
    stub_llm(fn _provider, _model, _messages, _opts ->
      {:error, "OpenRouter 402: Insufficient credits"}
    end)

    assert {:ok, response} = Food.log_food(image_args())
    entry_id = response["entry"]["id"]

    assert :ok = LogFoodWorker.perform(job(entry_id, 3))
    assert {:ok, failed} = Food.get_entry(entry_id)
    assert failed["status"] == "failed"
    assert failed["analysis"]["state"] == "failed"
    assert failed["status_reason"] =~ "credits"
    refute failed["status_reason"] =~ "Insufficient credits"
  end

  test "an unexpected internal exception fails safely without provider-style retries" do
    parent = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(parent, {:failure_recorded, attrs})
      :ok
    end)

    stub_llm(fn _provider, _model, _messages, _opts ->
      raise ArgumentError, "Bearer private-token"
    end)

    assert {:ok, response} = Food.log_food(image_args())
    entry_id = response["entry"]["id"]

    assert :ok = LogFoodWorker.perform(job(entry_id, 1))
    assert {:ok, failed} = Food.get_entry(entry_id)
    assert failed["status"] == "failed"
    assert failed["status_reason"] == "food analysis encountered an internal error"

    assert_receive {:failure_recorded, attrs}
    assert attrs.outcome == "failed"
    assert [%{kind: "ArgumentError", message: message}] = attrs.errors
    refute message =~ "private-token"
  end

  test "queue failure never falls back to the long inline pipeline and a repeat repairs it" do
    parent = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(parent, :llm_called)
      model_json(%{"items" => [item_payload()]})
    end)

    Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id -> {:error, :queue_down} end)
    args = image_args(%{"client_request_id" => "queue-recovery"})

    assert {:ok, failed_response} = Food.log_food(args)
    entry_id = failed_response["entry"]["id"]
    assert failed_response["entry"]["analysis"]["state"] == "failed"
    refute_received :llm_called

    Application.delete_env(:mcp, :food_analysis_enqueue)
    assert {:ok, repaired_response} = Food.log_food(args)
    assert repaired_response["entry"]["id"] == entry_id
    assert repaired_response["entry"]["analysis"]["state"] == "queued"
    assert_enqueued(worker: LogFoodWorker, args: %{"entry_id" => entry_id})
  end

  test "a raised queue failure is recorded without leaking exception text" do
    parent = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(parent, {:queue_failure_recorded, attrs})
      :ok
    end)

    Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id ->
      raise "Bearer private-queue-detail"
    end)

    stub_llm(fn _provider, _model, _messages, _opts ->
      flunk("queue failure must not fall back to inline analysis")
    end)

    assert {:ok, response} = Food.log_food(image_args())
    assert response["entry"]["analysis"]["state"] == "failed"

    assert_receive {:queue_failure_recorded, attrs}
    assert attrs.summary == "food analysis could not be queued"
    assert [%{phase: "queue", message: "analysis queue unavailable"}] = attrs.errors
    refute inspect(attrs) =~ "private-queue-detail"
  end
end
