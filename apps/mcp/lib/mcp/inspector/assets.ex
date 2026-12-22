defmodule Mcp.Inspector.Assets do
  @moduledoc """
  Read-only logical asset inventory for the owner Inspector.

  Files are always resolved from their owning database row. No public function
  accepts a filesystem path or S3 key, and listing never scans a directory or
  bucket. Expensive reads, decrypts, remote fetches, and hashes happen only in
  `content/2` or `verify/2`.
  """

  alias Mcp.Inspector.{Asset, Connection}
  alias Mcp.Repos.{Documents, Food}

  @page_size 50
  @max_food_bytes 25 * 1024 * 1024
  @max_document_bytes 50 * 1024 * 1024
  @default_timeout_ms 2_000
  @max_timeout_ms 10_000

  @type page :: %{assets: [Asset.t()], next_cursor: String.t() | nil}

  @doc "List one logical asset context (`documents` or `food`), newest id first."
  @spec list(String.t() | atom(), map() | keyword()) :: {:ok, page()} | {:error, atom()}
  def list(context, opts \\ %{})

  def list(context, opts) when context in ["documents", :documents] do
    started = System.monotonic_time()

    result =
      with {:ok, cursor} <- cursor(:documents, opts),
           {where, args} <- cursor_query("WHERE", cursor),
           {:ok, query_result} <-
             readonly_query(
               Documents,
               """
               SELECT id, filename, content_type, byte_size, sha256, rel_path,
                      title, doc_date, status, deleted_at, inserted_at
               FROM documents
               #{where}
               ORDER BY id DESC
               LIMIT ?
               """,
               args
             ) do
        page(query_result.rows, &document_asset/1, :documents)
      end

    emit(:list, :document, outcome(result), started)
    result
  end

  def list(context, opts) when context in ["food", :food] do
    started = System.monotonic_time()

    result =
      with {:ok, cursor} <- cursor(:food, opts),
           {cursor_sql, args} <- cursor_query("AND", cursor),
           {:ok, query_result} <-
             readonly_query(
               Food,
               """
               SELECT id, local_date, input_modality, meal_type, image_storage,
                      image_local_path, image_key, image_mime, image_bytes, image_sha256
               FROM food_entries
               WHERE image_storage IN ('local', 'archived')
               #{cursor_sql}
               ORDER BY id DESC
               LIMIT ?
               """,
               args
             ) do
        page(query_result.rows, &food_asset/1, :food)
      end

    emit(:list, :food_photo, outcome(result), started)
    result
  end

  def list(_, _), do: {:error, :unknown_context}

  @doc "Resolve a logical asset by type and database record id."
  @spec get(String.t() | atom(), integer() | String.t()) ::
          {:ok, Asset.t()} | {:error, atom()}
  def get(kind, id) do
    with {:ok, id} <- integer_id(id) do
      get_id(kind, id)
    end
  end

  @doc "Read verified bytes and pinned response metadata for a logical asset."
  @spec content(String.t() | atom(), integer() | String.t()) ::
          {:ok, Asset.t(), binary()} | {:error, atom() | String.t()}
  def content(kind, id) do
    started = System.monotonic_time()

    result =
      with {:ok, asset, bytes} <- read(kind, id),
           :ok <- exact_size(bytes, asset.byte_size),
           :ok <- exact_sha(bytes, asset.sha256) do
        {:ok, %{asset | state: :verified}, bytes}
      end

    emit(:content, kind_name(kind), outcome(result), started)
    result
  end

  @doc "Verify the referenced bytes without returning them to the caller."
  @spec verify(String.t() | atom(), integer() | String.t()) ::
          {:ok, Asset.t()} | {:error, atom() | String.t()}
  def verify(kind, id) do
    started = System.monotonic_time()

    result =
      case content_without_telemetry(kind, id) do
        {:ok, asset, _bytes} -> {:ok, %{asset | state: :verified}}
        {:error, reason} -> {:error, reason}
      end

    emit(:verify, kind_name(kind), outcome(result), started)
    result
  end

  defp content_without_telemetry(kind, id) do
    with {:ok, asset, bytes} <- read(kind, id),
         :ok <- exact_size(bytes, asset.byte_size),
         :ok <- exact_sha(bytes, asset.sha256) do
      {:ok, asset, bytes}
    end
  end

  defp read(kind, id) when kind in [:document, "document"] do
    with {:ok, id} <- integer_id(id),
         {:ok, row} <- document_row(id),
         asset = document_asset(row),
         :ok <- integrity_metadata(asset),
         :ok <- within_limit(asset.byte_size, @max_document_bytes),
         {:ok, bytes} <- read_document(row) do
      {:ok, asset, bytes}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  end

  defp read(kind, id) when kind in [:food_photo, "food_photo", :food, "food"] do
    with {:ok, id} <- integer_id(id),
         {:ok, row} <- food_row(id),
         asset = food_asset(row),
         :ok <- integrity_metadata(asset),
         :ok <- within_limit(asset.byte_size, @max_food_bytes),
         {:ok, bytes} <- read_food(row) do
      {:ok, asset, bytes}
    end
  end

  defp read(_, _), do: {:error, :unknown_kind}

  defp get_id(kind, id) when kind in [:document, "document"] do
    with {:ok, row} <- document_row(id), do: {:ok, document_asset(row)}
  end

  defp get_id(kind, id) when kind in [:food_photo, "food_photo", :food, "food"] do
    with {:ok, row} <- food_row(id), do: {:ok, food_asset(row)}
  end

  defp get_id(_, _), do: {:error, :unknown_kind}

  defp food_row(id) do
    with {:ok, result} <-
           readonly_query(
             Food,
             """
             SELECT id, local_date, input_modality, meal_type, image_storage,
                    image_local_path, image_key, image_mime, image_bytes, image_sha256
             FROM food_entries
             WHERE id = ? AND image_storage IN ('local', 'archived')
             """,
             [id]
           ) do
      case result.rows do
        [row] -> {:ok, row}
        _ -> {:error, :not_found}
      end
    end
  end

  defp read_food([
         _id,
         _date,
         _modality,
         _meal,
         "local",
         rel,
         _key,
         _mime,
         _bytes,
         _sha
       ])
       when is_binary(rel) do
    with {:ok, path, stat} <- local_food_file(rel),
         {:ok, body} <- bounded_file_read(path, @max_food_bytes, stat) do
      {:ok, body}
    end
  end

  defp read_food([
         _id,
         _date,
         _modality,
         _meal,
         "archived",
         _rel,
         key,
         _mime,
         bytes,
         _sha
       ])
       when is_binary(key) do
    with :ok <- safe_archive_key(key),
         true <- storage().configured?(),
         {:ok, body} <- storage_get(key, max_food_bytes(bytes)) do
      {:ok, body}
    else
      false -> {:error, :unavailable}
      {:error, :too_large} -> {:error, :size_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_food(_), do: {:error, :unavailable}

  defp document_asset([
         id,
         filename,
         content_type,
         byte_size,
         sha256,
         rel_path,
         title,
         doc_date,
         status,
         deleted_at,
         inserted_at
       ]) do
    %Asset{
      kind: :document,
      id: "document:#{id}",
      context: "documents",
      record_id: id,
      title: present(title) || filename,
      filename: filename,
      content_type: pinned_document_mime(content_type),
      byte_size: byte_size,
      sha256: sha256,
      storage: :encrypted,
      state: document_state(rel_path, byte_size, sha256),
      date: doc_date || inserted_at,
      detail: document_detail(status, deleted_at),
      disposition: disposition(pinned_document_mime(content_type))
    }
  end

  defp food_asset([
         id,
         local_date,
         modality,
         meal_type,
         storage,
         rel_path,
         key,
         mime,
         bytes,
         sha256
       ]) do
    %Asset{
      kind: :food_photo,
      id: "food_photo:#{id}",
      context: "food",
      record_id: id,
      title: "#{local_date} · #{meal_type || modality || "meal"}",
      filename: "food-#{id}.jpg",
      content_type: if(mime == "image/jpeg", do: mime, else: "image/jpeg"),
      byte_size: bytes,
      sha256: sha256,
      storage: storage_atom(storage),
      state: food_state(storage, rel_path, key, bytes, sha256),
      date: local_date,
      detail: "food entry ##{id}",
      disposition: :inline
    }
  end

  defp document_state(rel, expected, sha256)
       when is_integer(expected) and expected >= 0 and is_binary(sha256) do
    with :ok <- safe_relative(rel),
         true <- valid_sha256?(sha256),
         {:ok, stat} <- File.stat(Mcp.Documents.Store.local_path(rel)) do
      if stat.size != expected + 33, do: :mismatch, else: :present
    else
      {:error, :enoent} -> :missing
      _ -> :unavailable
    end
  end

  defp document_state(_rel, _expected, _sha256), do: :unavailable

  defp food_state("archived", _rel, key, expected, sha256)
       when is_integer(expected) and expected >= 0 and is_binary(sha256) do
    with :ok <- safe_archive_key(key),
         true <- valid_sha256?(sha256) do
      :unverified
    else
      _ -> :unavailable
    end
  end

  defp food_state("local", rel, _key, expected, sha256)
       when is_integer(expected) and expected >= 0 and is_binary(sha256) do
    with {:ok, _path, stat} <- local_food_file(rel),
         true <- valid_sha256?(sha256),
         true <- stat.type == :regular do
      if stat.size != expected, do: :mismatch, else: :present
    else
      {:error, :enoent} -> :missing
      _ -> :unavailable
    end
  end

  defp food_state(_, _, _, _, _), do: :unavailable

  defp page(rows, mapper, context) do
    {shown, more} = Enum.split(rows, @page_size)
    assets = Enum.map(shown, mapper)

    next_cursor =
      if more == [], do: nil, else: shown |> List.last() |> hd() |> encode_cursor(context)

    {:ok, %{assets: assets, next_cursor: next_cursor}}
  end

  defp cursor(context, opts) do
    case cursor_option(opts) do
      nil -> {:ok, nil}
      "" -> {:ok, nil}
      token when is_binary(token) and byte_size(token) <= 4_096 -> decode_cursor(context, token)
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor_option(opts) when is_list(opts), do: Keyword.get(opts, :cursor)

  defp cursor_option(opts) when is_map(opts),
    do: Map.get(opts, :cursor) || Map.get(opts, "cursor")

  defp cursor_option(_), do: :invalid

  defp encode_cursor(id, context) do
    Jason.encode!(%{"v" => 1, "context" => Atom.to_string(context), "after_id" => id})
    |> Plug.Crypto.MessageVerifier.sign(cursor_secret())
  end

  defp decode_cursor(context, token) do
    with {:ok, json} <- Plug.Crypto.MessageVerifier.verify(token, cursor_secret()),
         {:ok, %{"v" => 1, "context" => encoded_context, "after_id" => id}} <-
           Jason.decode(json),
         true <- encoded_context == Atom.to_string(context),
         true <- is_integer(id) and id > 0 do
      {:ok, id}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor_secret do
    case Application.get_env(:mcp, :documents_cipher_key) do
      key when is_binary(key) and byte_size(key) == 32 ->
        :crypto.mac(:hmac, :sha256, key, "mcp-inspector-assets-cursor-v1")

      _ ->
        raise "Inspector asset cursor secret is unavailable"
    end
  end

  defp cursor_query(_prefix, nil), do: {"", [@page_size + 1]}
  defp cursor_query(prefix, id), do: {"#{prefix} id < ?", [id, @page_size + 1]}

  defp integer_id(id) when is_integer(id) and id > 0, do: {:ok, id}

  defp integer_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, :invalid_id}
    end
  end

  defp integer_id(_), do: {:error, :invalid_id}

  defp exact_size(_bytes, nil), do: {:error, :unavailable}
  defp exact_size(bytes, expected) when byte_size(bytes) == expected, do: :ok
  defp exact_size(_bytes, _expected), do: {:error, :size_mismatch}

  defp exact_sha(_bytes, nil), do: {:error, :unavailable}

  defp exact_sha(bytes, expected) when is_binary(expected) do
    got = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    if secure_equal(got, String.downcase(expected)), do: :ok, else: {:error, :hash_mismatch}
  end

  defp exact_sha(_bytes, _expected), do: {:error, :hash_mismatch}

  defp within_limit(size, limit) when is_integer(size) and size >= 0 and size <= limit, do: :ok
  defp within_limit(_size, _limit), do: {:error, :too_large}

  defp bounded_file_read(path, limit, expected_stat) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        with :ok <- same_open_file(io, expected_stat) do
          case IO.binread(io, limit + 1) do
            data when is_binary(data) and byte_size(data) <= limit -> {:ok, data}
            data when is_binary(data) -> {:error, :too_large}
            {:error, _reason} -> {:error, :unavailable}
            :eof -> {:ok, <<>>}
          end
        end
      after
        File.close(io)
      end
    else
      {:error, :enoent} -> {:error, :missing}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp local_food_file(rel) do
    with :ok <- safe_relative(rel) do
      walk_local_file(Path.expand(Mcp.Food.Image.store_path()), Path.split(rel))
    end
  end

  defp walk_local_file(_parent, []), do: {:error, :invalid_locator}

  defp walk_local_file(parent, [segment | rest]) do
    path = Path.join(parent, segment)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        {:error, :invalid_locator}

      {:ok, %File.Stat{type: :directory}} when rest != [] ->
        walk_local_file(path, rest)

      {:ok, %File.Stat{type: :regular} = stat} when rest == [] ->
        {:ok, path, stat}

      {:ok, _stat} ->
        {:error, :unavailable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp same_open_file(io, expected) do
    with {:ok, info} <- :file.read_file_info(io),
         opened = File.Stat.from_record(info),
         true <- opened.type == :regular,
         true <- opened.major_device == expected.major_device,
         true <- opened.minor_device == expected.minor_device,
         true <- opened.inode == expected.inode do
      :ok
    else
      _ -> {:error, :invalid_locator}
    end
  end

  defp document_row(id) do
    with {:ok, result} <-
           readonly_query(
             Documents,
             """
             SELECT id, filename, content_type, byte_size, sha256, rel_path,
                    title, doc_date, status, deleted_at, inserted_at
             FROM documents WHERE id = ?
             """,
             [id]
           ) do
      case result.rows do
        [row] -> {:ok, row}
        _ -> {:error, :not_found}
      end
    end
  end

  defp read_document([_id, _filename, _mime, expected_size, sha256, rel | _rest])
       when is_integer(expected_size) and expected_size >= 0 and is_binary(rel) and
              is_binary(sha256) do
    case Mcp.Documents.Store.read_bounded(
           rel,
           sha256,
           expected_size,
           @max_document_bytes
         ) do
      {:error, :decrypt_failed} -> {:error, :unavailable}
      {:error, :invalid_blob} -> {:error, :unavailable}
      result -> result
    end
  end

  defp read_document(_), do: {:error, :unavailable}

  defp readonly_query(repo, sql, args) do
    with database when is_binary(database) and database != "" <-
           Application.get_env(:mcp, repo, []) |> Keyword.get(:database) do
      Connection.run(database, &Connection.query(&1, sql, args))
    else
      _ -> {:error, :unavailable}
    end
  end

  defp secure_equal(a, b) when byte_size(a) == byte_size(b), do: Plug.Crypto.secure_compare(a, b)
  defp secure_equal(_, _), do: false

  defp safe_relative(rel) when is_binary(rel) and rel != "" do
    if Path.type(rel) == :relative and ".." not in Path.split(rel),
      do: :ok,
      else: {:error, :invalid_locator}
  end

  defp safe_relative(_), do: {:error, :invalid_locator}

  defp safe_archive_key("images/" <> rest), do: safe_relative(rest)
  defp safe_archive_key(_), do: {:error, :invalid_locator}

  defp max_food_bytes(expected) when is_integer(expected) and expected > 0,
    do: min(expected, @max_food_bytes)

  defp max_food_bytes(_), do: @max_food_bytes

  defp storage_get(key, max_bytes) do
    module = storage()

    if function_exported?(module, :get_object, 3) do
      module.get_object(key, max_bytes, timeout: inspector_timeout_ms())
    else
      module.get_object(key, max_bytes)
    end
  end

  defp inspector_timeout_ms do
    case Application.get_env(:mcp, :inspector_asset_timeout_ms, @default_timeout_ms) do
      timeout when is_integer(timeout) -> timeout |> max(250) |> min(@max_timeout_ms)
      _ -> @default_timeout_ms
    end
  end

  defp integrity_metadata(%Asset{byte_size: size, sha256: sha256})
       when is_integer(size) and size >= 0 and is_binary(sha256) do
    if valid_sha256?(sha256), do: :ok, else: {:error, :unavailable}
  end

  defp integrity_metadata(_asset), do: {:error, :unavailable}

  defp valid_sha256?(sha256), do: Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, sha256)

  defp storage, do: Application.get_env(:mcp, :food_storage, Mcp.Food.Storage)
  defp storage_atom("local"), do: :local
  defp storage_atom("archived"), do: :archived

  defp disposition(type)
       when type in ["application/pdf", "image/png", "image/jpeg", "image/avif"],
       do: :inline

  defp disposition(_), do: :attachment

  defp pinned_document_mime(type)
       when type in [
              "application/pdf",
              "image/png",
              "image/jpeg",
              "image/avif",
              "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
              "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            ],
       do: type

  defp pinned_document_mime(_), do: "application/octet-stream"

  defp document_detail(status, nil), do: status || "stored"
  defp document_detail(status, _deleted), do: "#{status || "stored"} · deleted"

  defp present(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp present(_), do: nil

  defp kind_name(kind) when kind in [:document, "document"], do: :document
  defp kind_name(kind) when kind in [:food_photo, "food_photo", :food, "food"], do: :food_photo
  defp kind_name(_), do: :unknown

  defp outcome({:ok, _, _}), do: :ok
  defp outcome({:ok, _}), do: :ok
  defp outcome({:error, reason}) when reason in [:missing, :not_found], do: :missing
  defp outcome({:error, reason}) when reason in [:size_mismatch, :hash_mismatch], do: :mismatch
  defp outcome(_), do: :error

  defp emit(operation, kind, outcome, started) do
    :telemetry.execute(
      [:mcp, :inspector, :asset],
      %{duration: System.monotonic_time() - started},
      %{operation: operation, kind: kind, outcome: outcome}
    )
  end
end
