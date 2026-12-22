defmodule Mcp.Food.ImageGc do
  @moduledoc """
  Garbage-collect orphaned food photos from the image store: files whose sha256
  (the filename) is referenced by NO `food_entries` row and that are older than a
  grace window. This keeps direct food-photo intake failures from leaking files:
  a photo can be stored before entry creation or analysis queueing fails, and
  would otherwise sit on the volume forever.

  The grace window covers in-flight HTTP retries and background queue handoff.
  Independent of S3 — runs regardless of whether the archiver is configured.
  Oban cron, hourly.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 1800, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias Mcp.Repos.Food, as: Repo

  # Long enough for a direct intake retry or queue handoff to reference the file.
  @grace_ms 4 * 60 * 60 * 1000

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _stats} = run()
    :ok
  end

  @doc "Scan the image store and delete orphaned, grace-expired files. Returns counts."
  def run(store \\ Mcp.Food.Image.store_path()) do
    now = System.system_time(:millisecond)

    stats =
      case File.ls(store) do
        {:ok, month_dirs} ->
          Enum.reduce(month_dirs, %{scanned: 0, deleted: 0}, fn md, acc ->
            gc_dir(Path.join(store, md), now, acc)
          end)

        _ ->
          %{scanned: 0, deleted: 0}
      end

    {:ok, stats}
  end

  defp gc_dir(dir, now, acc) do
    case File.ls(dir) do
      {:ok, files} -> Enum.reduce(files, acc, &gc_file(Path.join(dir, &1), &1, now, &2))
      _ -> acc
    end
  end

  defp gc_file(full, name, now, acc) do
    acc = %{acc | scanned: acc.scanned + 1}
    sha = name |> String.split(".") |> hd()

    cond do
      String.length(sha) != 64 -> acc
      referenced?(sha) -> acc
      not old_enough?(full, now) -> acc
      true -> delete(full, acc)
    end
  end

  defp referenced?(sha) do
    %{rows: [[c]]} =
      Repo.query!("SELECT COUNT(*) FROM food_entries WHERE image_sha256 = ?", [sha])

    c > 0
  end

  defp old_enough?(full, now) do
    case File.stat(full, time: :posix) do
      {:ok, %{mtime: mtime}} -> now - mtime * 1000 > @grace_ms
      _ -> false
    end
  end

  defp delete(full, acc) do
    case File.rm(full) do
      :ok -> %{acc | deleted: acc.deleted + 1}
      _ -> acc
    end
  end
end
