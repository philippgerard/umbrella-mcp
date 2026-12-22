defmodule Mcp.Health.Replay.ProductionGuard do
  @moduledoc false

  @required_work_options ~w(rw noexec nosuid nodev)
  @minimum_work_bytes 8 * 1024 * 1024 * 1024

  @doc false
  @spec verify(String.t(), String.t(), keyword()) :: :ok | {:error, map()}
  def verify(source_dir, work_dir, opts \\ [])

  def verify(source_dir, work_dir, opts)
      when is_binary(source_dir) and is_binary(work_dir) and is_list(opts) do
    with {:ok, mountinfo} <- read_mountinfo(opts),
         {:ok, mounts} <- parse_mountinfo(mountinfo),
         :ok <- read_only_source_mount(mounts, source_dir),
         :ok <- private_work_mount(mounts, work_dir),
         :ok <- network_isolated(opts),
         :ok <- swap_disabled(opts),
         :ok <- candidate_revision_bound(opts) do
      :ok
    end
  rescue
    _ -> error("production_guard_failed")
  end

  def verify(_source_dir, _work_dir, _opts), do: error("invalid_production_guard")

  @doc false
  @spec parse_mountinfo(String.t()) :: {:ok, [map()]} | {:error, map()}
  def parse_mountinfo(contents) when is_binary(contents) do
    mounts =
      contents
      |> String.split("\n", trim: true)
      |> Enum.map(&parse_mountinfo_line/1)

    if mounts != [] and Enum.all?(mounts, &is_map/1),
      do: {:ok, mounts},
      else: error("invalid_mountinfo")
  end

  def parse_mountinfo(_contents), do: error("invalid_mountinfo")

  defp parse_mountinfo_line(line) do
    with [prefix, suffix] <- String.split(line, " - ", parts: 2),
         [_id, _parent, _device, _root, mount_point, mount_options | _optional] <-
           String.split(prefix),
         [filesystem, _source, super_options | _rest] <- String.split(suffix) do
      %{
        path: decode_mount_path(mount_point),
        filesystem: filesystem,
        options: option_set(mount_options),
        super_options: option_set(super_options)
      }
    else
      _ -> :invalid
    end
  end

  defp read_mountinfo(opts) do
    case Keyword.fetch(opts, :mountinfo) do
      {:ok, contents} when is_binary(contents) -> {:ok, contents}
      {:ok, _invalid} -> error("mountinfo_unavailable")
      :error -> read_file("/proc/self/mountinfo", "mountinfo_unavailable")
    end
  end

  defp read_only_source_mount(mounts, source_dir) do
    case exact_mount(mounts, source_dir) do
      %{options: options} ->
        # Bind mounts can report a writable backing superblock while the
        # effective mount itself is read-only. Only the per-mount flags express
        # whether this container can write through this mountpoint.
        if MapSet.member?(options, "ro") and not MapSet.member?(options, "rw"),
          do: :ok,
          else: error("source_mount_not_read_only")

      nil ->
        error("source_mount_not_found")
    end
  end

  defp private_work_mount(mounts, work_dir) do
    case exact_mount(mounts, work_dir) do
      %{filesystem: "tmpfs", options: options, super_options: super_options} ->
        cond do
          not Enum.all?(@required_work_options, &MapSet.member?(options, &1)) ->
            error("work_mount_not_private")

          work_mount_bytes(super_options) < @minimum_work_bytes ->
            error("work_mount_capacity_insufficient")

          true ->
            :ok
        end

      _ ->
        error("work_mount_not_private")
    end
  end

  defp network_isolated(opts) do
    interfaces =
      case Keyword.fetch(opts, :interfaces) do
        {:ok, names} when is_list(names) -> {:ok, names}
        {:ok, _invalid} -> error("network_state_unavailable")
        :error -> File.ls("/sys/class/net")
      end

    case interfaces do
      {:ok, names} ->
        if Enum.sort(names) == ["lo"], do: :ok, else: error("network_not_isolated")

      _ ->
        error("network_state_unavailable")
    end
  end

  defp swap_disabled(opts) do
    swaps =
      case Keyword.fetch(opts, :swaps) do
        {:ok, contents} when is_binary(contents) -> {:ok, contents}
        {:ok, _invalid} -> error("swap_state_unavailable")
        :error -> read_file("/proc/swaps", "swap_state_unavailable")
      end

    case swaps do
      {:ok, contents} ->
        case String.split(contents, "\n", trim: true) do
          [header | entries] ->
            if valid_swaps_header?(header) do
              if entries == [], do: :ok, else: error("swap_enabled")
            else
              error("swap_state_unavailable")
            end

          _ ->
            error("swap_state_unavailable")
        end

      {:error, _} = error ->
        error
    end
  end

  defp exact_mount(mounts, path) do
    expanded = Path.expand(path)
    Enum.find(mounts, &(&1.path == expanded))
  end

  defp option_set(options), do: options |> String.split(",", trim: true) |> MapSet.new()

  defp work_mount_bytes(super_options) do
    super_options
    |> Enum.find_value(0, fn
      "size=" <> value -> parse_mount_bytes(value)
      _option -> nil
    end)
  end

  defp parse_mount_bytes(value) do
    case Regex.run(~r/\A(\d+)([kKmMgG]?)\z/, value) do
      [_, digits, unit] ->
        case Integer.parse(digits) do
          {size, ""} -> size * mount_unit_multiplier(String.downcase(unit))
          _invalid -> 0
        end

      _invalid ->
        0
    end
  end

  defp mount_unit_multiplier(""), do: 1
  defp mount_unit_multiplier("k"), do: 1024
  defp mount_unit_multiplier("m"), do: 1024 * 1024
  defp mount_unit_multiplier("g"), do: 1024 * 1024 * 1024

  defp valid_swaps_header?(header) do
    case String.split(header) do
      ["Filename", "Type", "Size", "Used", "Priority"] -> true
      _ -> false
    end
  end

  defp candidate_revision_bound(opts) do
    with {:ok, revision} <- revision(opts),
         {:ok, expected} <- expected_revision(opts),
         true <- revision == String.slice(expected, 0, 8) do
      :ok
    else
      false -> error("candidate_revision_mismatch")
      {:error, _} = error -> error
    end
  end

  defp revision(opts) do
    value =
      case Keyword.fetch(opts, :revision) do
        {:ok, revision} -> {:ok, revision}
        :error -> read_file("/app/gitsha", "candidate_revision_unbound")
      end

    normalize_revision(value, [8], "candidate_revision_unbound")
  end

  defp expected_revision(opts) do
    value =
      case Keyword.fetch(opts, :expected_revision) do
        {:ok, revision} -> {:ok, revision}
        :error -> {:ok, System.get_env("MCP_HEALTH_REPLAY_EXPECTED_REVISION")}
      end

    normalize_revision(value, [8, 40, 64], "candidate_revision_unbound")
  end

  defp normalize_revision({:ok, value}, lengths, code) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    if byte_size(normalized) in lengths and String.match?(normalized, ~r/\A[0-9a-f]+\z/),
      do: {:ok, normalized},
      else: error(code)
  end

  defp normalize_revision(_value, _lengths, code), do: error(code)

  defp decode_mount_path(path) do
    path
    |> String.replace("\\040", " ")
    |> String.replace("\\011", "\t")
    |> String.replace("\\012", "\n")
    |> String.replace("\\134", "\\")
  end

  defp read_file(path, code) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, _reason} -> error(code)
    end
  end

  defp error(code), do: {:error, %{"code" => code}}
end
