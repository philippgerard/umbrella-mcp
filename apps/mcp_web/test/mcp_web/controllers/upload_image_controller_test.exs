defmodule McpWeb.UploadImageControllerTest do
  @moduledoc """
  The token-gated `/food-photo` surface creates one durable entry and one queued
  analysis across retries of the same image. The former storage-only route stays
  retired.
  """
  use McpWeb.ConnCase, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  # NB: do not alias Mcp.Food.Image as `Image` — it would shadow the `Image`
  # library used below to build a real test JPEG.
  alias Mcp.Food.{Entry, LogFoodWorker}
  alias Mcp.Repos.Food, as: FoodRepo

  @token "test-upload-token"

  setup do
    food_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(FoodRepo, shared: true)
    store = Path.join(System.tmp_dir!(), "food_upload_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(store)
    prev_token = Application.get_env(:mcp, :image_upload_token)
    prev_store = Application.get_env(:mcp, :image_store_path)
    prev_enqueue = Application.get_env(:mcp, :food_analysis_enqueue)
    Application.put_env(:mcp, :image_upload_token, @token)
    Application.put_env(:mcp, :image_store_path, store)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(food_owner)
      restore(:image_upload_token, prev_token)
      restore(:image_store_path, prev_store)
      restore(:food_analysis_enqueue, prev_enqueue)
      File.rm_rf(store)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, val), do: Application.put_env(:mcp, key, val)

  # A real, decodable JPEG of random noise (over the 4KB min-size gate).
  defp jpeg(side \\ 120) do
    raw = :crypto.strong_rand_bytes(side * side * 3)
    {:ok, vimg} = Vix.Vips.Image.new_from_binary(raw, side, side, 3, :VIPS_FORMAT_UCHAR)
    {:ok, jpg} = Image.write(vimg, :memory, suffix: ".jpg", quality: 90)
    jpg
  end

  defp upload(bytes \\ jpeg()) do
    path = Path.join(System.tmp_dir!(), "up_#{System.unique_integer([:positive])}.jpg")
    File.write!(path, bytes)
    %Plug.Upload{path: path, filename: "food.jpg", content_type: "image/jpeg"}
  end

  test "POST /upload-image is retired" do
    conn = post(build_conn(), "/upload-image", %{"image" => upload()})
    assert conn.status == 404
  end

  test "accepts a food photo, stores one entry, and queues analysis" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/food-photo", %{"image" => upload()})

    body = json_response(conn, 202)

    assert body["accepted"] == true
    assert is_integer(body["entry_id"])
    assert body["analysis"]["state"] == "queued"
    assert body["image"]["mime"] == "image/jpeg"
    refute Map.has_key?(body, "image_ref")

    assert %Entry{input_modality: "image", status: "unanalyzed"} =
             entry =
             FoodRepo.get(Entry, body["entry_id"])

    assert entry.image_sha256 == body["image"]["sha256"]

    assert_enqueued(worker: LogFoodWorker, args: %{"entry_id" => body["entry_id"]})
  end

  test "repeating the same food photo reuses the entry and queued job" do
    bytes = jpeg()

    first =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/food-photo", %{"image" => upload(bytes)})
      |> json_response(202)

    second =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/food-photo", %{"image" => upload(bytes)})
      |> json_response(202)

    assert first["entry_id"] == second["entry_id"]
    assert FoodRepo.aggregate(Entry, :count, :id) == 1
    assert 1 == Enum.count(all_enqueued(worker: LogFoodWorker))
  end

  test "a queue outage is retryable without creating another entry" do
    bytes = jpeg()
    Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id -> {:error, :offline} end)

    failed =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/food-photo", %{"image" => upload(bytes)})
      |> json_response(503)

    assert failed["accepted"] == false
    assert failed["analysis"]["state"] == "failed"

    Application.put_env(:mcp, :food_analysis_enqueue, fn _entry_id -> :ok end)

    retried =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/food-photo", %{"image" => upload(bytes)})
      |> json_response(202)

    assert retried["entry_id"] == failed["entry_id"]
    assert retried["analysis"]["state"] == "queued"
    assert FoodRepo.aggregate(Entry, :count, :id) == 1
  end

  test "missing or wrong bearer token is 401" do
    assert build_conn() |> post("/food-photo", %{"image" => upload()}) |> json_response(401)

    assert build_conn()
           |> put_req_header("authorization", "Bearer nope")
           |> post("/food-photo", %{"image" => upload()})
           |> json_response(401)
  end

  test "503 when no upload token is configured server-side" do
    Application.delete_env(:mcp, :image_upload_token)

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{@token}")
           |> post("/food-photo", %{"image" => upload()})
           |> json_response(503)
  end

  test "400 when no image field is present" do
    assert build_conn()
           |> put_req_header("authorization", "Bearer #{@token}")
           |> post("/food-photo", %{})
           |> json_response(400)
  end
end
