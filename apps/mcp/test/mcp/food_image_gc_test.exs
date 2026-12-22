defmodule Mcp.Food.ImageGcTest do
  @moduledoc "Image GC: orphaned + grace-expired photos deleted; referenced / fresh / non-sha kept."
  use ExUnit.Case, async: false

  alias Mcp.Repos.Food, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    store = Path.join(System.tmp_dir!(), "food_gc_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(store, "2026-06"))

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      File.rm_rf(store)
    end)

    {:ok, store: store}
  end

  defp sha(c), do: String.duplicate(c, 64)

  defp write(store, name) do
    p = Path.join([store, "2026-06", name])
    File.write!(p, "imgdata")
    p
  end

  defp age!(path, seconds_ago), do: File.touch!(path, System.os_time(:second) - seconds_ago)

  test "deletes orphaned grace-expired files; keeps referenced, fresh, and non-sha", %{
    store: store
  } do
    referenced = write(store, sha("a") <> ".jpg")
    age!(referenced, 5 * 3600)
    orphan_old = write(store, sha("b") <> ".jpg")
    age!(orphan_old, 5 * 3600)
    orphan_fresh = write(store, sha("c") <> ".jpg")
    non_sha = write(store, "notes.txt")
    age!(non_sha, 5 * 3600)

    # a logged entry owns sha "a"
    Repo.query!(
      "INSERT INTO food_entries (logged_at, eaten_at, local_date, input_modality, status, image_sha256) VALUES (0, 0, '2026-06-01', 'image', 'analyzed', ?)",
      [sha("a")]
    )

    assert {:ok, %{deleted: 1, scanned: 4}} = Mcp.Food.ImageGc.run(store)
    assert File.exists?(referenced)
    refute File.exists?(orphan_old)
    assert File.exists?(orphan_fresh)
    assert File.exists?(non_sha)
  end
end
