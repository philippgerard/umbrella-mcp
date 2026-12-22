defmodule Mcp.Documents do
  @moduledoc """
  The documents vault — the paperless-ngx replacement. Original files (PDFs,
  scans, Office documents) are stored encrypted-at-rest on the data volume
  (`Mcp.Documents.Store`); this context owns the metadata in its own SQLite DB
  (documents.db): identity (sha256, filename, type, size), extracted metadata
  (title, doc_date, correspondent, doctype, language, summary — filled by the
  OCR/classify pipeline), tags, lifecycle status, and metadata FTS.

  Ingest is dedup-by-content: the sha256 of the plaintext is unique, so
  re-uploading known bytes returns the existing document (`duplicate`), and
  re-uploading a soft-deleted document resurrects it (`restored`) rather than
  silently pointing at a hidden row. Deletion is soft (`deleted_at`) so an
  archival mistake is reversible; `purge/1` (Console-only) removes row + file.

  All writes are LOCAL-TIER (no approval gate): nothing here leaves the box at
  write time. The OCR pipeline's outbound calls carry their own controls.
  """
  alias Mcp.Documents.Store
  alias Mcp.Repos.Documents, as: Repo

  @max_bytes 50 * 1024 * 1024
  @statuses ~w(received processing ready failed)
  @uuid_re ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  def max_bytes, do: @max_bytes
  def statuses, do: @statuses

  # ── ingest ──────────────────────────────────────────────────────────────────

  @doc """
  Store a document. `params`: `bytes` (raw binary, required), `filename`
  (required), `content_type` (declared hint — the magic-byte sniff decides),
  `source` (console|mcp|email, default console), optional `title`, `tags`.

  Dedup by content: known bytes return the existing document with
  `"duplicate" => true`; a soft-deleted twin is resurrected (`"restored" =>
  true`) instead of staying invisible.
  """
  @spec ingest(map()) :: {:ok, map()} | {:error, String.t()}
  def ingest(params) do
    with {:ok, bytes} <- require_bytes(params[:bytes]),
         {:ok, filename} <- sanitize_filename(params[:filename]),
         {:ok, mime} <- sniff(bytes, filename, params[:content_type]),
         {:ok, tags} <- normalize_tags(params[:tags] || []) do
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      source = params[:source] || "console"
      title = trimmed(params[:title])

      case existing_by_sha(sha) do
        {:active, doc} ->
          {:ok, Map.put(doc, "duplicate", true)}

        {:deleted, doc} ->
          resurrect(doc["id"])
          {:ok, doc} = get(doc["id"])
          broadcast(doc["id"])
          {:ok, Map.put(doc, "restored", true)}

        :none ->
          saved = Store.put(bytes)

          public_uuid = Ecto.UUID.generate()

          %{rows: [[id]]} =
            Repo.query!(
              """
              INSERT INTO documents (sha256, public_uuid, filename, content_type, byte_size, ingest_source, rel_path, title)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING id
              """,
              [sha, public_uuid, filename, mime, byte_size(bytes), source, saved.rel_path, title]
            )

          put_tags(id, tags)
          record_event(id, "ingest", "ok", "#{source} · #{mime} · #{byte_size(bytes)} bytes", nil)
          emit_ingested(id)
          enqueue_pipeline(id)
          broadcast(id)
          get(id)
      end
    end
  end

  defp existing_by_sha(sha) do
    case Repo.query!("SELECT id, deleted_at FROM documents WHERE sha256 = ?", [sha]) do
      %{rows: [[id, nil]]} ->
        {:ok, doc} = get(id)
        {:active, doc}

      %{rows: [[id, _deleted]]} ->
        {:ok, doc} = get(id)
        {:deleted, doc}

      _ ->
        :none
    end
  end

  defp resurrect(id) do
    Repo.query!(
      "UPDATE documents SET deleted_at = NULL, updated_at = datetime('now') WHERE id = ?",
      [id]
    )
  end

  defp require_bytes(bytes) when is_binary(bytes) and byte_size(bytes) > 0 do
    if byte_size(bytes) > @max_bytes do
      {:error,
       "file is too large (#{byte_size(bytes)} bytes; max #{@max_bytes} — 50 MB, the OCR ceiling)"}
    else
      {:ok, bytes}
    end
  end

  defp require_bytes(_), do: {:error, "no file content"}

  defp sniff(bytes, filename, declared) do
    case Store.sniff_mime(bytes, filename) do
      nil ->
        {:error,
         "unsupported or unrecognized file type (declared=#{declared || "unknown"}; " <>
           "accepted: #{Store.accepted_summary()})"}

      mime ->
        {:ok, mime}
    end
  end

  defp sanitize_filename(name) do
    case trimmed(name) do
      nil ->
        {:error, "filename is required"}

      n ->
        base =
          n
          |> String.replace("\\", "/")
          |> Path.basename()
          |> String.replace(~r/[\x00-\x1f]/u, "")
          |> String.slice(0, 200)

        if base == "", do: {:error, "filename is required"}, else: {:ok, base}
    end
  end

  # ── read ────────────────────────────────────────────────────────────────────

  @doc_select """
  SELECT d.id, d.sha256, d.public_uuid, d.filename, d.content_type, d.byte_size, d.page_count,
         d.status, d.stage, d.last_error, d.title, d.doc_date, d.correspondent,
         d.doctype, d.language, d.summary, d.ingest_source, d.rel_path,
         d.ocr_model, d.deleted_at, d.inserted_at, d.updated_at
  FROM documents d
  """

  # Same column list without the FROM (the FTS queries join their own tables).
  @doc_select_fts """
  SELECT d.id, d.sha256, d.public_uuid, d.filename, d.content_type, d.byte_size, d.page_count,
         d.status, d.stage, d.last_error, d.title, d.doc_date, d.correspondent,
         d.doctype, d.language, d.summary, d.ingest_source, d.rel_path,
         d.ocr_model, d.deleted_at, d.inserted_at, d.updated_at
  """

  @doc "One document by id (including soft-deleted; `deleted_at` says which)."
  @spec get(integer()) :: {:ok, map()} | {:error, String.t()}
  def get(id) when is_integer(id) do
    case Repo.query!(@doc_select <> "WHERE d.id = ?", [id]) do
      %{rows: [row]} -> {:ok, doc_row(row)}
      _ -> {:error, "document #{id} not found"}
    end
  end

  def get(_), do: {:error, "id must be an integer"}

  @doc "One document by stable public UUID (including soft-deleted)."
  @spec get_by_public_uuid(String.t()) :: {:ok, map()} | {:error, String.t()}
  def get_by_public_uuid(uuid) when is_binary(uuid) do
    with {:ok, uuid} <- normalize_public_uuid(uuid) do
      case Repo.query!(@doc_select <> "WHERE d.public_uuid = ?", [uuid]) do
        %{rows: [row]} -> {:ok, doc_row(row)}
        _ -> {:error, "document #{uuid} not found"}
      end
    end
  end

  def get_by_public_uuid(_), do: {:error, "public_uuid must be a UUID string"}

  @doc "Stable life:// ref for a document map or public UUID."
  @spec ref(map() | String.t()) :: String.t()
  def ref(%{"public_uuid" => uuid}) when is_binary(uuid), do: ref(uuid)
  def ref(uuid) when is_binary(uuid), do: "life://vault/document/#{uuid}"

  @doc false
  @spec valid_public_uuid?(String.t()) :: boolean()
  def valid_public_uuid?(uuid) when is_binary(uuid), do: Regex.match?(@uuid_re, uuid)
  def valid_public_uuid?(_), do: false

  @doc false
  def resolve_ref(uuid) when is_binary(uuid) do
    case get_by_public_uuid(uuid) do
      {:ok, doc} ->
        {:ok,
         %{
           "ref" => ref(doc),
           "target_type" => "vault.document",
           "public_uuid" => doc["public_uuid"],
           "status" => if(doc["deleted_at"], do: "deleted", else: "active")
         }}

      {:error, _} ->
        {:error, :not_found}
    end
  end

  @doc false
  def ref_summary(uuid) when is_binary(uuid) do
    case get_by_public_uuid(uuid) do
      {:ok, doc} ->
        {:ok,
         %{
           "ref" => ref(doc),
           "target_type" => "vault.document",
           "public_uuid" => doc["public_uuid"],
           "status" => if(doc["deleted_at"], do: "deleted", else: "active"),
           "content_type" => doc["content_type"],
           "byte_size" => doc["byte_size"],
           "document_status" => doc["status"],
           "doctype" => doc["doctype"],
           "doc_date" => doc["doc_date"]
         }
         |> Enum.reject(fn {_k, v} -> is_nil(v) end)
         |> Map.new()}

      {:error, _} ->
        {:ok,
         %{
           "ref" => ref(uuid),
           "target_type" => "vault.document",
           "public_uuid" => uuid,
           "status" => "missing"
         }}
    end
  end

  @doc """
  List documents, newest first, soft-deleted excluded (pass `deleted: true`
  for the trash). `opts`: `q` (case-insensitive substring on filename/title),
  `tag`, `doctype`, `missing_doctype`, `correspondent`, `status`, `limit`.

  `missing_doctype: true` selects only documents whose doctype is absent or
  blank. It takes precedence over `doctype` and is used by the Console's
  explicit Unfiled folder.
  """
  @spec list(map()) :: {:ok, [map()]} | {:error, String.t()}
  def list(opts \\ %{}) do
    with {:ok, status} <- optional_status(trimmed(opts[:status])),
         {:ok, tag} <- optional_tag(opts[:tag]) do
      q = trimmed(opts[:q])
      doctype = trimmed(opts[:doctype])
      missing_doctype? = opts[:missing_doctype] == true

      filters =
        [
          if(opts[:deleted] == true,
            do: {"d.deleted_at IS NOT NULL", nil},
            else: {"d.deleted_at IS NULL", nil}
          ),
          q &&
            {"(instr(lower(d.filename), lower(?)) > 0 OR instr(lower(COALESCE(d.title,'')), lower(?)) > 0)",
             [q, q]},
          tag &&
            {"EXISTS (SELECT 1 FROM document_tags t WHERE t.document_id = d.id AND t.tag = ?)",
             tag},
          if(missing_doctype?, do: {"NULLIF(trim(d.doctype), '') IS NULL", nil}),
          if(not missing_doctype? and doctype, do: {"trim(d.doctype) = ?", doctype}),
          trimmed(opts[:correspondent]) && {"d.correspondent = ?", trimmed(opts[:correspondent])},
          status && {"d.status = ?", status}
        ]
        |> Enum.reject(&is_nil/1)

      where = "WHERE " <> Enum.map_join(filters, " AND ", &elem(&1, 0))

      args =
        filters
        |> Enum.flat_map(fn
          {_, nil} -> []
          {_, list} when is_list(list) -> list
          {_, v} -> [v]
        end)
        |> Kernel.++([clamp(opts[:limit], 50, 200)])

      %{rows: rows} =
        Repo.query!(
          @doc_select <> where <> "\nORDER BY d.id DESC\nLIMIT ?",
          args
        )

      {:ok, Enum.map(rows, &doc_row/1)}
    end
  end

  defp optional_status(nil), do: {:ok, nil}
  defp optional_status(s) when s in @statuses, do: {:ok, s}

  defp optional_status(s),
    do: {:error, "unknown status \"#{s}\" (one of: #{Enum.join(@statuses, ", ")})"}

  # ── update / tags ───────────────────────────────────────────────────────────

  @doc """
  Update editable metadata: `title`, `doctype`, `correspondent`, `doc_date`
  (YYYY-MM-DD), `summary`, `language`, and/or `tags` (REPLACES the full tag
  set). A nil/absent field is KEPT; an empty string CLEARS a text field.
  """
  @spec update(integer(), map()) :: {:ok, map()} | {:error, String.t()}
  def update(id, changes) when is_integer(id) do
    with {:ok, _} <- get_active(id),
         {:ok, doc_date} <- optional_date(clearable(changes[:doc_date]), "doc_date"),
         {:ok, tags} <- optional_tags(changes[:tags]) do
      sets =
        [
          field_set(changes, :title, "title"),
          field_set(changes, :doctype, "doctype"),
          field_set(changes, :correspondent, "correspondent"),
          field_set(changes, :summary, "summary"),
          field_set(changes, :language, "language"),
          if(is_binary(changes[:doc_date]), do: {"doc_date = ?", doc_date})
        ]
        |> Enum.reject(&is_nil/1)

      if sets == [] and tags == nil do
        {:error,
         "pass at least one field to change (title, doctype, correspondent, doc_date, summary, language, tags)"}
      else
        if sets != [] do
          set_sql = Enum.map_join(sets, ", ", &elem(&1, 0))
          args = Enum.map(sets, &elem(&1, 1)) ++ [id]

          Repo.query!(
            "UPDATE documents SET #{set_sql}, updated_at = datetime('now') WHERE id = ?",
            args
          )
        end

        if tags != nil, do: replace_tags(id, tags)

        with {:ok, doc} <- get(id) do
          broadcast(id)
          {:ok, doc}
        end
      end
    end
  end

  def update(_, _), do: {:error, "id must be an integer"}

  # nil (omitted) keeps the current value; "" clears to NULL; text sets it.
  defp field_set(changes, key, col) do
    case changes[key] do
      nil -> nil
      value -> {"#{col} = ?", clearable(value)}
    end
  end

  defp clearable(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      t -> t
    end
  end

  defp clearable(value), do: value

  defp optional_tags(nil), do: {:ok, nil}
  defp optional_tags(tags) when is_list(tags), do: normalize_tags(tags)
  defp optional_tags(_), do: {:error, "tags must be a list of strings"}

  defp normalize_tags(tags) when is_list(tags) do
    tags
    |> Enum.reduce_while({:ok, []}, fn tag, {:ok, acc} ->
      case normalize_tag(tag) do
        {:ok, t} -> {:cont, {:ok, [t | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
      err -> err
    end
  end

  # Same rules as crm tags: trim + downcase, <=50 chars, no commas.
  defp normalize_tag(tag) do
    case trimmed(tag) do
      nil ->
        {:error, "tags must be non-empty strings"}

      t ->
        t = String.downcase(t)

        cond do
          String.length(t) > 50 -> {:error, "tag \"#{t}\" is longer than 50 characters"}
          String.contains?(t, ",") -> {:error, "tag \"#{t}\" must not contain a comma"}
          true -> {:ok, t}
        end
    end
  end

  defp optional_tag(nil), do: {:ok, nil}

  defp optional_tag(tag) do
    case trimmed(tag) do
      nil -> {:ok, nil}
      _ -> normalize_tag(tag)
    end
  end

  defp put_tags(_id, []), do: :ok

  defp put_tags(id, tags) do
    Enum.each(tags, fn tag ->
      Repo.query!("INSERT OR IGNORE INTO document_tags (document_id, tag) VALUES (?, ?)", [
        id,
        tag
      ])
    end)
  end

  defp replace_tags(id, tags) do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.query!("DELETE FROM document_tags WHERE document_id = ?", [id])
        put_tags(id, tags)
      end)

    :ok
  end

  @spec tags_for(integer()) :: [String.t()]
  def tags_for(id) when is_integer(id) do
    %{rows: rows} =
      Repo.query!("SELECT tag FROM document_tags WHERE document_id = ? ORDER BY tag ASC", [id])

    Enum.map(rows, fn [t] -> t end)
  end

  # ── delete / purge ──────────────────────────────────────────────────────────

  @doc "Soft-delete a document (reversible; re-uploading the same bytes restores it)."
  @spec soft_delete(integer()) :: {:ok, map()} | {:error, String.t()}
  def soft_delete(id) when is_integer(id) do
    case Repo.query!(
           """
           UPDATE documents SET deleted_at = datetime('now'), updated_at = datetime('now')
           WHERE id = ? AND deleted_at IS NULL RETURNING id
           """,
           [id]
         ) do
      %{rows: [[^id]]} ->
        broadcast(id)
        {:ok, %{"deleted" => true, "id" => id}}

      _ ->
        {:error, "document #{id} not found (or already deleted)"}
    end
  end

  def soft_delete(_), do: {:error, "id must be an integer"}

  @doc """
  Irreversibly remove a SOFT-DELETED document: row, tags, and the encrypted
  file. Console-only (not exposed as an MCP tool); refuses on an active row.
  """
  @spec purge(integer()) :: {:ok, map()} | {:error, String.t()}
  def purge(id) when is_integer(id) do
    with {:ok, doc} <- get(id) do
      if doc["deleted_at"] == nil do
        {:error, "document #{id} is not deleted — soft-delete it first"}
      else
        {:ok, _} =
          Repo.transaction(fn ->
            Repo.query!("DELETE FROM document_tags WHERE document_id = ?", [id])
            Repo.query!("DELETE FROM documents WHERE id = ?", [id])
          end)

        Store.delete(doc["rel_path"])
        {:ok, %{"purged" => true, "id" => id, "filename" => doc["filename"]}}
      end
    end
  end

  def purge(_), do: {:error, "id must be an integer"}

  @doc "Decrypt + return the original bytes for a document (download path)."
  @spec original_bytes(integer()) :: {:ok, map(), binary()} | {:error, String.t()}
  def original_bytes(id) do
    with {:ok, doc} <- get(id),
         {:ok, bytes} <- Store.read(doc["rel_path"], doc["sha256"]) do
      {:ok, doc, bytes}
    end
  end

  # ── OCR/classify pipeline ───────────────────────────────────────────────────

  @doc "Queue the pipeline for a document from a stage (\"ocr\" restarts everything)."
  def enqueue_pipeline(id, stage \\ "ocr")

  def enqueue_pipeline(id, "ocr") when is_integer(id) do
    %{"document_id" => id} |> Mcp.Documents.OcrJob.new() |> Oban.insert()
    :ok
  end

  def enqueue_pipeline(id, "classify") when is_integer(id), do: enqueue_classify(id)

  @doc false
  def enqueue_classify(id) when is_integer(id) do
    %{"document_id" => id} |> Mcp.Documents.ClassifyJob.new() |> Oban.insert()
    :ok
  end

  @doc """
  Re-run the pipeline for a document. Stage \"ocr\" re-extracts and re-classifies;
  \"classify\" re-runs only the metadata pass and REQUIRES extracted text (a doc
  that never OCR'd successfully is clamped to the ocr stage).
  """
  @spec reprocess(integer(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def reprocess(id, stage \\ "ocr")

  def reprocess(id, stage) when is_integer(id) and stage in ["ocr", "classify"] do
    with {:ok, doc} <- get_active(id) do
      if stage == "classify" and (doc["page_count"] || 0) == 0 do
        {:error, "document #{id} has no extracted text yet — reprocess with stage \"ocr\" first"}
      else
        enqueue_pipeline(id, stage)
        {:ok, %{"queued" => true, "id" => id, "stage" => stage}}
      end
    end
  end

  def reprocess(id, stage) when is_integer(id),
    do: {:error, "unknown stage \"#{stage}\" (ocr | classify)"}

  def reprocess(_, _), do: {:error, "id must be an integer"}

  @doc false
  def mark_processing(id, stage) do
    Repo.query!(
      """
      UPDATE documents SET status = 'processing', stage = ?, last_error = NULL,
        updated_at = datetime('now') WHERE id = ?
      """,
      [stage, id]
    )

    broadcast(id)
    :ok
  end

  @doc false
  def put_pages(id, %{pages: pages, model: model, pages_processed: n}, duration_ms) do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.query!("DELETE FROM document_pages WHERE document_id = ?", [id])

        Enum.each(pages, fn %{page_no: no, markdown: md} ->
          Repo.query!(
            "INSERT INTO document_pages (document_id, page_no, markdown) VALUES (?, ?, ?)",
            [id, no, md]
          )
        end)

        Repo.query!(
          "UPDATE documents SET page_count = ?, ocr_model = ?, updated_at = datetime('now') WHERE id = ?",
          [length(pages), model, id]
        )
      end)

    record_event(id, "ocr", "ok", "#{n} pages", duration_ms)
    broadcast(id)
    :ok
  end

  @doc """
  Apply a classification result: fills EMPTY metadata fields only (owner edits
  win), merges tags additively, marks the document ready, and emits
  `vault.document.classified`.
  """
  def apply_classification(id, meta, duration_ms) when is_map(meta) do
    {:ok, doc} = get(id)

    sets =
      [
        fill(doc, "title", meta["title"]),
        fill(doc, "doctype", normalize_doctype(meta["doctype"])),
        fill(doc, "correspondent", meta["correspondent"]),
        fill(doc, "doc_date", valid_date(meta["doc_date"])),
        fill(doc, "language", meta["language"]),
        fill(doc, "summary", meta["summary"])
      ]
      |> Enum.reject(&is_nil/1)

    if sets != [] do
      set_sql = Enum.map_join(sets, ", ", &elem(&1, 0))
      args = Enum.map(sets, &elem(&1, 1)) ++ [id]

      Repo.query!(
        "UPDATE documents SET #{set_sql}, updated_at = datetime('now') WHERE id = ?",
        args
      )
    end

    case meta["tags"] |> List.wrap() |> Enum.filter(&is_binary/1) |> normalize_tags() do
      {:ok, tags} -> put_tags(id, Enum.take(tags, 5))
      _ -> :ok
    end

    Repo.query!(
      """
      UPDATE documents SET status = 'ready', stage = NULL, last_error = NULL,
        updated_at = datetime('now') WHERE id = ?
      """,
      [id]
    )

    record_event(id, "classify", "ok", meta_summary(meta), duration_ms)
    emit_classified(id)
    broadcast(id)
    :ok
  end

  # Classification fills a column only when it is currently empty AND the model
  # produced a usable value.
  defp fill(doc, col, value) do
    cond do
      not (is_binary(value) and String.trim(value) != "") -> nil
      is_binary(doc[col]) and String.trim(doc[col]) != "" -> nil
      true -> {"#{col} = ?", String.trim(value)}
    end
  end

  defp normalize_doctype(v) when is_binary(v) do
    v
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
    |> String.slice(0, 40)
  end

  defp normalize_doctype(_), do: nil

  defp valid_date(v) when is_binary(v) do
    case v |> String.trim() |> Date.from_iso8601() do
      {:ok, d} -> Date.to_iso8601(d)
      _ -> nil
    end
  end

  defp valid_date(_), do: nil

  defp meta_summary(meta),
    do: Enum.map_join(["doctype", "title", "doc_date"], " · ", &"#{&1}=#{meta[&1] || "-"}")

  @doc false
  def fail_doc(id, stage, msg) do
    msg = to_string(msg) |> String.slice(0, 500)

    Repo.query!(
      """
      UPDATE documents SET status = 'failed', stage = ?, last_error = ?,
        updated_at = datetime('now') WHERE id = ?
      """,
      [stage, msg, id]
    )

    record_event(id, stage, "error", msg, nil)

    case get(id) do
      {:ok, doc} ->
        notify_owner("[mcp] vault: \"#{doc["filename"]}\" failed at #{stage}: #{msg}")

        safe_emit("vault.document.failed", %{
          "id" => id,
          "filename" => doc["filename"],
          "stage" => stage,
          "last_error" => msg
        })

      _ ->
        :ok
    end

    broadcast(id)
    :ok
  end

  @doc false
  def record_event(id, stage, status, detail, duration_ms) do
    Repo.query!(
      """
      INSERT INTO document_events (document_id, stage, status, detail, duration_ms)
      VALUES (?, ?, ?, ?, ?)
      """,
      [id, stage, status, detail, duration_ms]
    )

    Repo.query!(
      """
      DELETE FROM document_events WHERE document_id = ? AND id NOT IN (
        SELECT id FROM document_events WHERE document_id = ? ORDER BY id DESC LIMIT 50
      )
      """,
      [id, id]
    )

    :ok
  end

  @doc "Pipeline events for a document, newest first."
  def events_for(id, limit \\ 20) when is_integer(id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT stage, status, detail, duration_ms, inserted_at
        FROM document_events WHERE document_id = ? ORDER BY id DESC LIMIT ?
        """,
        [id, clamp(limit, 20, 50)]
      )

    Enum.map(rows, fn [stage, status, detail, ms, at] ->
      %{
        "stage" => stage,
        "status" => status,
        "detail" => detail,
        "duration_ms" => ms,
        "at" => at
      }
    end)
  end

  # ── extracted text ──────────────────────────────────────────────────────────

  @doc "Concatenated page markdown, capped at `max_chars` (classification input)."
  def pages_text(id, max_chars) when is_integer(id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT markdown FROM document_pages WHERE document_id = ? ORDER BY page_no ASC",
        [id]
      )

    rows
    |> Enum.map_join("\n\n", fn [md] -> md end)
    |> String.slice(0, max_chars)
  end

  @doc "A window of extracted pages: `%{pages: [...], total, truncated}`."
  def get_pages(id, page_from \\ 1, page_count \\ 5) when is_integer(id) do
    from = max(page_from, 1)
    count = clamp(page_count, 5, 20)

    %{rows: [[total]]} =
      Repo.query!("SELECT COUNT(*) FROM document_pages WHERE document_id = ?", [id])

    %{rows: rows} =
      Repo.query!(
        """
        SELECT page_no, markdown FROM document_pages
        WHERE document_id = ? AND page_no >= ? ORDER BY page_no ASC LIMIT ?
        """,
        [id, from, count]
      )

    pages = Enum.map(rows, fn [no, md] -> %{"page_no" => no, "markdown" => md} end)
    %{"pages" => pages, "total_pages" => total, "truncated" => from + count <= total}
  end

  @doc "Documents ingested on a local day (timeline source)."
  def ingested_on(iso, limit \\ 50) when is_binary(iso) do
    {from_utc, to_utc} = local_day_utc_window(iso)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT filename, title, doctype, status FROM documents
        WHERE inserted_at >= ? AND inserted_at < ? AND deleted_at IS NULL
        ORDER BY id ASC LIMIT ?
        """,
        [from_utc, to_utc, clamp(limit, 50, 200)]
      )

    Enum.map(rows, fn [filename, title, doctype, status] ->
      %{"filename" => filename, "title" => title, "doctype" => doctype, "status" => status}
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
    end)
  end

  # `inserted_at` is SQLite UTC ('YYYY-MM-DD HH:MM:SS') but the timeline asks in
  # the owner's LOCAL calendar day — comparing date(inserted_at) to a local date
  # misplaces anything ingested between local midnight and the UTC offset (the
  # 00:00–02:00 CEST window). Convert the local day to its UTC bounds instead.
  defp local_day_utc_window(iso) do
    tz = Application.get_env(:mcp, :local_tz, "Etc/UTC")

    case Date.from_iso8601(iso) do
      {:ok, date} -> {sql_utc(date, tz), sql_utc(Date.add(date, 1), tz)}
      _ -> {"9999-12-31 00:00:00", "9999-12-31 00:00:00"}
    end
  end

  defp sql_utc(date, tz) do
    case DateTime.new(date, ~T[00:00:00], tz) do
      {:ok, dt} -> dt
      # DST fallback night: midnight exists twice — take the earlier instant.
      {:ambiguous, first, _second} -> first
      # DST spring-forward: midnight does not exist — take the first valid one.
      {:gap, _before, after_dt} -> after_dt
      _ -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    end
    |> DateTime.shift_zone!("Etc/UTC")
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end

  # ── event emission / live updates ───────────────────────────────────────────

  defp emit_ingested(id) do
    case get(id) do
      {:ok, d} ->
        safe_emit("vault.document.ingested", %{
          "id" => id,
          "filename" => d["filename"],
          "content_type" => d["content_type"],
          "byte_size" => d["byte_size"],
          "ingest_source" => d["ingest_source"]
        })

      _ ->
        :ok
    end
  end

  defp emit_classified(id) do
    case get(id) do
      {:ok, d} ->
        safe_emit("vault.document.classified", %{
          "id" => id,
          "filename" => d["filename"],
          "title" => d["title"],
          "doctype" => d["doctype"],
          "correspondent" => d["correspondent"],
          "doc_date" => d["doc_date"],
          "language" => d["language"],
          "page_count" => d["page_count"]
        })

      _ ->
        :ok
    end
  end

  # The vault must never fail an ingest/pipeline step because of the triggers
  # context (which itself rescues); belt and suspenders.
  defp safe_emit(topic, payload) do
    Mcp.Triggers.emit(topic, payload)
    :ok
  rescue
    _ -> :ok
  end

  defp notify_owner(text) do
    Mcp.Approvals.Notifier.notify(text)
    :ok
  rescue
    _ -> :ok
  end

  defp broadcast(id) do
    Phoenix.PubSub.broadcast(Mcp.PubSub, "documents:updates", {:document_updated, id})
    :ok
  rescue
    _ -> :ok
  end

  # ── search ──────────────────────────────────────────────────────────────────

  @doc """
  FTS (BM25, stemmed, prefix) over metadata (title/correspondent/summary/
  filename) AND the extracted page text. Each hit is the document map plus
  `"matches"` — up to three `%{"page_no", "snippet"}` entries when page text
  matched (metadata-only hits carry an empty list).
  """
  @spec search(String.t() | nil, integer() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def search(query, limit \\ 20) do
    with {:ok, query} <- require_text(trimmed(query), "query") do
      limit = clamp(limit, 20, 100)

      case sanitize_fts(query) do
        nil -> {:ok, []}
        fts -> {:ok, run_search(fts, limit)}
      end
    end
  end

  defp run_search(fts, limit) do
    %{rows: meta_rows} =
      Repo.query!(
        @doc_select_fts <>
          """
          FROM documents_fts fts
          JOIN documents d ON d.id = fts.rowid
          WHERE documents_fts MATCH ? AND d.deleted_at IS NULL
          ORDER BY bm25(documents_fts) ASC
          LIMIT ?
          """,
        [fts, limit]
      )

    %{rows: page_rows} =
      Repo.query!(
        """
        SELECT d.id, p.page_no, snippet(document_pages_fts, 0, '[', ']', '…', 12),
               bm25(document_pages_fts)
        FROM document_pages_fts fts
        JOIN document_pages p ON p.id = fts.rowid
        JOIN documents d ON d.id = p.document_id
        WHERE document_pages_fts MATCH ? AND d.deleted_at IS NULL
        ORDER BY bm25(document_pages_fts) ASC
        LIMIT ?
        """,
        [fts, limit * 3]
      )

    page_hits =
      page_rows
      |> Enum.group_by(fn [doc_id | _] -> doc_id end)
      |> Map.new(fn {doc_id, rows} ->
        matches =
          rows
          |> Enum.take(3)
          |> Enum.map(fn [_, page_no, snip, _score] ->
            %{"page_no" => page_no, "snippet" => snip}
          end)

        [_, _, _, best_score] = hd(rows)
        {doc_id, {best_score, matches}}
      end)

    meta_scored =
      Map.new(meta_rows, fn row ->
        [id | _] = row
        {id, {-1.0e9, doc_row_scored(row)}}
      end)

    page_only =
      for {doc_id, {score, matches}} <- page_hits, not Map.has_key?(meta_scored, doc_id) do
        case get(doc_id) do
          {:ok, doc} -> {doc_id, {score, Map.put(doc, "matches", matches)}}
          _ -> nil
        end
      end
      |> Enum.reject(&is_nil/1)
      |> Map.new()

    meta_with_matches =
      Map.new(meta_scored, fn {id, {score, doc}} ->
        matches =
          case page_hits[id] do
            {_s, m} -> m
            nil -> []
          end

        {id, {score, Map.put(doc, "matches", matches)}}
      end)

    Map.merge(page_only, meta_with_matches)
    |> Map.values()
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  defp doc_row_scored(row), do: doc_row(row)

  @doc """
  Vault hits shaped for the knowledge federation: `%{\"title\", \"text\",
  \"ref\", \"date\"}` with stable `life://vault/document/<uuid>` refs.
  """
  def search_knowledge(query, limit) do
    case search(query, limit) do
      {:ok, docs} ->
        {:ok,
         Enum.map(docs, fn d ->
           {text, page_no} =
             case d["matches"] do
               [%{"page_no" => page_no, "snippet" => snippet} | _] -> {snippet, page_no}
               _ -> {d["summary"] || d["filename"], nil}
             end

           %{
             "title" => d["title"] || d["filename"],
             "doctype" => d["doctype"],
             "text" => text,
             "ref" => d["ref"],
             "page_no" => page_no,
             "date" => d["doc_date"] || d["inserted_at"]
           }
           |> Enum.reject(fn {_key, value} -> is_nil(value) end)
           |> Map.new()
         end)}

      err ->
        err
    end
  end

  # Port of the logbook/crm sanitizer: <=16 tokens, strip non-word chars,
  # prefix-match each. Returns nil when nothing usable remains.
  defp sanitize_fts(input) do
    tokens =
      input
      |> String.split(~r/\s+/, trim: true)
      |> Enum.take(16)
      |> Enum.map(&String.replace(&1, ~r/[^\p{L}\p{N}_]/u, ""))
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&(&1 <> "*"))

    case tokens do
      [] -> nil
      ts -> Enum.join(ts, " ")
    end
  end

  # ── summaries ───────────────────────────────────────────────────────────────

  @doc "Cheap local counts for the conversation bootstrap / Console header."
  @spec stats() :: map()
  def stats do
    %{rows: rows} =
      Repo.query!(
        "SELECT status, COUNT(*) FROM documents WHERE deleted_at IS NULL GROUP BY status"
      )

    by_status = Map.new(rows, fn [s, n] -> {s, n} end)
    %{"documents" => by_status |> Map.values() |> Enum.sum(), "by_status" => by_status}
  end

  @doc "Local encrypted-original footprint for the operational Console overview."
  @spec storage_stats() :: %{files: non_neg_integer(), bytes: non_neg_integer()}
  def storage_stats do
    %{rows: [[files, bytes]]} =
      Repo.query!("SELECT COUNT(*), COALESCE(SUM(byte_size), 0) FROM documents")

    %{files: files || 0, bytes: bytes || 0}
  end

  @doc "Distinct doctypes across active documents (the Console filter options)."
  @spec doctypes() :: [String.t()]
  def doctypes do
    %{rows: rows} =
      Repo.query!("""
      SELECT DISTINCT doctype FROM documents
      WHERE deleted_at IS NULL AND doctype IS NOT NULL AND doctype != ''
      ORDER BY doctype
      """)

    Enum.map(rows, fn [d] -> d end)
  end

  @doc """
  Count active documents by exact doctype for the Console folder browser.

  A `nil` doctype represents documents whose stored value is absent or blank.
  Optional `q` and `status` filters use the same semantics as `list/1`, so folder
  counts stay truthful while the Console filters folder contents.
  """
  @spec doctype_counts(map()) :: {:ok, [map()]} | {:error, String.t()}
  def doctype_counts(opts \\ %{}) do
    with {:ok, status} <- optional_status(trimmed(opts[:status])) do
      q = trimmed(opts[:q])

      filters =
        [
          {"d.deleted_at IS NULL", nil},
          q &&
            {"(instr(lower(d.filename), lower(?)) > 0 OR instr(lower(COALESCE(d.title,'')), lower(?)) > 0)",
             [q, q]},
          status && {"d.status = ?", status}
        ]
        |> Enum.reject(&is_nil/1)

      where = "WHERE " <> Enum.map_join(filters, " AND ", &elem(&1, 0))

      args =
        Enum.flat_map(filters, fn
          {_, nil} -> []
          {_, list} when is_list(list) -> list
          {_, value} -> [value]
        end)

      # Doctype writes are trimmed at the context boundary. Applying the same
      # normalization here and in list/1 also keeps legacy whitespace-padded
      # values in the folder whose rows can actually be opened.
      grouped_doctype = "NULLIF(trim(d.doctype), '')"

      %{rows: rows} =
        Repo.query!(
          """
          SELECT #{grouped_doctype}, COUNT(*)
          FROM documents d
          #{where}
          GROUP BY #{grouped_doctype}
          ORDER BY CASE WHEN #{grouped_doctype} IS NULL THEN 1 ELSE 0 END,
                   lower(#{grouped_doctype}), #{grouped_doctype}
          """,
          args
        )

      {:ok, Enum.map(rows, fn [doctype, count] -> %{"doctype" => doctype, "count" => count} end)}
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp get_active(id) do
    with {:ok, doc} <- get(id) do
      if doc["deleted_at"] == nil, do: {:ok, doc}, else: {:error, "document #{id} is deleted"}
    end
  end

  defp doc_row([
         id,
         sha256,
         public_uuid,
         filename,
         content_type,
         byte_size,
         page_count,
         status,
         stage,
         last_error,
         title,
         doc_date,
         correspondent,
         doctype,
         language,
         summary,
         ingest_source,
         rel_path,
         ocr_model,
         deleted_at,
         inserted_at,
         updated_at
       ]) do
    public_uuid = ensure_public_uuid(id, public_uuid)

    %{
      "id" => id,
      "sha256" => sha256,
      "public_uuid" => public_uuid,
      "ref" => ref(public_uuid),
      "filename" => filename,
      "content_type" => content_type,
      "byte_size" => byte_size,
      "page_count" => page_count,
      "status" => status,
      "stage" => stage,
      "last_error" => last_error,
      "title" => title,
      "doc_date" => doc_date,
      "correspondent" => correspondent,
      "doctype" => doctype,
      "language" => language,
      "summary" => summary,
      "ingest_source" => ingest_source,
      "rel_path" => rel_path,
      "ocr_model" => ocr_model,
      "deleted_at" => deleted_at,
      "inserted_at" => inserted_at,
      "updated_at" => updated_at,
      "tags" => tags_for(id)
    }
  end

  defp optional_date(nil, _field), do: {:ok, nil}

  defp optional_date(value, field) when is_binary(value) do
    case value |> String.trim() |> Date.from_iso8601() do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      _ -> {:error, "#{field} must be a YYYY-MM-DD date"}
    end
  end

  defp optional_date(_, field), do: {:error, "#{field} must be a YYYY-MM-DD date"}

  defp normalize_public_uuid(uuid) do
    uuid = String.downcase(String.trim(uuid))

    if valid_public_uuid?(uuid) do
      {:ok, uuid}
    else
      {:error, "public_uuid must be a canonical UUID string"}
    end
  end

  defp ensure_public_uuid(_id, uuid) when is_binary(uuid), do: uuid

  defp ensure_public_uuid(id, _uuid) do
    uuid = Ecto.UUID.generate()

    case Repo.query!(
           "UPDATE documents SET public_uuid = ? WHERE id = ? AND public_uuid IS NULL",
           [uuid, id]
         ) do
      %{num_rows: 1} ->
        uuid

      _race_lost ->
        %{rows: [[stored_uuid]]} =
          Repo.query!("SELECT public_uuid FROM documents WHERE id = ?", [id])

        stored_uuid
    end
  end

  defp require_text(nil, field), do: {:error, "#{field} is required"}
  defp require_text(value, _field), do: {:ok, value}

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      t -> t
    end
  end

  defp trimmed(_), do: nil

  defp clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_, default, _max), do: default
end
