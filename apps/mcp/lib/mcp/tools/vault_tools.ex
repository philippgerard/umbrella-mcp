# Vault tools — the documents vault (Mcp.Documents): the paperless-ngx
# replacement. Originals are stored ENCRYPTED at rest on the data volume;
# metadata + tags + FTS live in documents.db. Ingest dedups by content sha256.
# All writes are LOCAL-TIER (no approval gate): nothing leaves the box at write
# time. Large files should go through POST /upload-document (token-gated
# multipart, up to 50 MB) or the Console — the base64 tool path is for small
# files only.

defmodule Mcp.Documents.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}
end

defmodule Mcp.Tools.VaultIngest do
  @moduledoc "Add a document (PDF, PNG/JPEG/AVIF scan, DOCX, PPTX) to the documents vault. Two input modes: document_url (the server fetches it — public URLs only, max 50 MB) or document_base64 + filename (SMALL files only — large base64 exceeds tool-arg limits; big files go through POST /upload-document or the Console upload). The file type is detected from the bytes, not the declared type. Dedup by content: re-adding known bytes returns the existing document with duplicate:true (a soft-deleted twin is restored). Returns the document record (id, sha256, status \"received\"); OCR/classification fills title/doctype later. Mutates: stores the encrypted original + one metadata row."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:write"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.ingest"
  @impl Mcp.Tool
  def scopes, do: ["vault:write"]

  @fetch_timeout_ms 30_000

  schema do
    field :document_url, :string,
      required: false,
      description: "Public http(s) URL to fetch the document from (server-side, max 50 MB)."

    field :document_base64, :string,
      required: false,
      description: "Base64-encoded file content. Small files only."

    field :filename, :string,
      required: false,
      description:
        "Original filename incl. extension (REQUIRED with document_base64; derived from the URL path when omitted on document_url)."

    field :title, :string, required: false, description: "Optional human title."

    field :tags, {:list, :string},
      required: false,
      description: "Optional tags (normalized lowercase, max 50 chars each)."
  end

  @impl true
  def execute(params, frame) do
    with {:ok, bytes, filename, declared} <- resolve_input(params) do
      Mcp.Documents.ingest(%{
        bytes: bytes,
        filename: params[:filename] || filename,
        content_type: declared,
        source: "mcp",
        title: params[:title],
        tags: params[:tags]
      })
    end
    |> case do
      {:ok, doc} -> {:ok, Map.drop(doc, ["rel_path", "deleted_at"])}
      other -> other
    end
    |> reply(frame)
  end

  defp resolve_input(%{document_base64: b64} = params) when is_binary(b64) and b64 != "" do
    case Base.decode64(b64, ignore: :whitespace) do
      {:ok, bytes} ->
        case params[:filename] do
          name when is_binary(name) and name != "" -> {:ok, bytes, name, nil}
          _ -> {:error, "filename is required with document_base64"}
        end

      :error ->
        {:error, "document_base64 is not valid base64"}
    end
  end

  defp resolve_input(%{document_url: url}) when is_binary(url) and url != "" do
    case Mcp.Providers.HTTP.fetch_pinned(url,
           headers: [{"user-agent", "mcp-umbrella/1.0 (vault ingest)"}],
           max_bytes: Mcp.Documents.max_bytes(),
           timeout_ms: @fetch_timeout_ms
         ) do
      {:ok, %{headers: headers, body: body}} ->
        filename = url |> URI.parse() |> Map.get(:path) |> to_string() |> Path.basename()
        filename = if filename == "", do: "document", else: filename
        {:ok, body, filename, content_type(headers)}

      {:error, reason} ->
        reason = if is_binary(reason), do: reason, else: inspect(reason)
        {:error, "could not fetch document_url: #{reason}"}
    end
  end

  defp resolve_input(_),
    do: {:error, "pass document_url or document_base64 (+ filename)"}

  defp content_type(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == "content-type", do: v |> String.split(";") |> hd()
    end)
  end
end

defmodule Mcp.Tools.VaultListDocuments do
  @moduledoc "List documents in the vault, newest first (soft-deleted excluded). Filter with q (case-insensitive substring on filename/title), tag, doctype, correspondent, and/or status (received | processing | ready | failed). Use vault_search for full-text relevance search instead of listing. Returns {documents: [...], count}."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:read"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.list_documents"
  @impl Mcp.Tool
  def scopes, do: ["vault:read"]

  schema do
    field :q, :string,
      required: false,
      description: "Case-insensitive substring matched against filename and title."

    field :tag, :string, required: false, description: "Only documents carrying this tag."
    field :doctype, :string, required: false, description: "Exact doctype, e.g. \"lab_report\"."
    field :correspondent, :string, required: false, description: "Exact correspondent."

    field :status, :string,
      required: false,
      description: "received | processing | ready | failed."

    field :limit, :integer, required: false, description: "Max rows (default 50, max 200)."
  end

  @impl true
  def execute(params, frame) do
    params
    |> Mcp.Documents.list()
    |> case do
      {:ok, rows} -> {:ok, %{"documents" => Enum.map(rows, &public/1), "count" => length(rows)}}
      other -> other
    end
    |> reply(frame)
  end

  defp public(doc), do: Map.drop(doc, ["rel_path", "deleted_at"])
end

defmodule Mcp.Tools.VaultGetDocument do
  @moduledoc "One vault document by numeric id or stable life://vault/document/<uuid> ref: full metadata (filename, type, size, status/stage, title, doc_date, correspondent, doctype, language, summary, tags, sha256) plus the pipeline event log. Pass include_text:true to also get the OCR'd page markdown, windowed by page_from/page_count (default pages 1-5, max 20 per call; the response says total_pages and truncated — page through for long documents). The original file itself is downloadable from the Console (encrypted at rest; not returned over MCP)."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:read"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.get_document"
  @impl Mcp.Tool
  def scopes, do: ["vault:read"]

  schema do
    field :id, :integer,
      required: false,
      description: "Document id (from vault_list_documents). Pass id or ref, not both."

    field :ref, :string,
      required: false,
      description: "Stable life://vault/document/<uuid> ref. Pass id or ref, not both."

    field :include_text, :boolean,
      required: false,
      description: "Also return the extracted page markdown (default false)."

    field :page_from, :integer,
      required: false,
      description: "First page of the text window (default 1)."

    field :page_count, :integer,
      required: false,
      description: "Pages per text window (default 5, max 20)."
  end

  @impl true
  def execute(params, frame) do
    resolve_document(params)
    |> case do
      {:ok, %{"deleted_at" => deleted} = doc} when not is_nil(deleted) ->
        {:error, "document #{doc["ref"]} is deleted (re-upload the same file to restore it)"}

      {:ok, doc} ->
        id = doc["id"]

        doc =
          doc
          |> Map.drop(["rel_path", "deleted_at"])
          |> Map.put("events", Mcp.Documents.events_for(id, 10))

        doc =
          if params[:include_text] == true do
            Map.put(
              doc,
              "text",
              Mcp.Documents.get_pages(id, params[:page_from] || 1, params[:page_count] || 5)
            )
          else
            doc
          end

        {:ok, doc}

      other ->
        other
    end
    |> reply(frame)
  end

  defp resolve_document(%{id: id, ref: ref})
       when is_integer(id) and is_binary(ref) and ref != "",
       do: {:error, "pass id or ref, not both"}

  defp resolve_document(%{id: id}) when is_integer(id), do: Mcp.Documents.get(id)

  defp resolve_document(%{ref: ref}) when is_binary(ref) and ref != "" do
    with {:ok, %Mcp.Ref{target_type: :vault_document, id: uuid}} <- Mcp.Ref.parse(ref) do
      Mcp.Documents.get_by_public_uuid(uuid)
    else
      {:ok, _other} -> {:error, "ref must identify a vault document"}
      {:error, reason} -> {:error, "invalid ref: #{reason}"}
    end
  end

  defp resolve_document(_), do: {:error, "pass id or ref"}
end

defmodule Mcp.Tools.VaultSearch do
  @moduledoc "Full-text search over the vault: document metadata (title, correspondent, summary, filename) AND the OCR'd page text — stemmed, prefix-matching, relevance-ranked. Each hit carries \"matches\": up to three {page_no, snippet} entries when page text matched (read the pages via vault_get_document include_text + page_from). Use vault_list_documents for filtered browsing. Returns {documents: [...], count}."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:read"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.search"
  @impl Mcp.Tool
  def scopes, do: ["vault:read"]

  schema do
    field :query, :string, required: true, description: "Search terms."
    field :limit, :integer, required: false, description: "Max results (default 20, max 100)."
  end

  @impl true
  def execute(params, frame) do
    Mcp.Documents.search(params[:query], params[:limit])
    |> case do
      {:ok, rows} ->
        docs = Enum.map(rows, &Map.drop(&1, ["rel_path", "deleted_at"]))
        {:ok, %{"documents" => docs, "count" => length(docs)}}

      other ->
        other
    end
    |> reply(frame)
  end
end

defmodule Mcp.Tools.VaultUpdateDocument do
  @moduledoc "Edit a vault document's metadata: title, doctype, correspondent, doc_date (YYYY-MM-DD), summary, language, and/or tags. Only the fields you pass change; pass an empty string to clear a text field; tags REPLACE the full tag set. The original file bytes are immutable — this edits metadata only. Returns the updated document."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:write"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.update_document"
  @impl Mcp.Tool
  def scopes, do: ["vault:write"]

  schema do
    field :id, :integer, required: true, description: "Document id."
    field :title, :string, required: false, description: "New title (\"\" clears)."

    field :doctype, :string,
      required: false,
      description: "Document type, e.g. lab_report, invoice, contract, letter (\"\" clears)."

    field :correspondent, :string,
      required: false,
      description: "Who the document is from/about (\"\" clears)."

    field :doc_date, :string,
      required: false,
      description: "The document's own date, YYYY-MM-DD (\"\" clears)."

    field :summary, :string, required: false, description: "Short summary (\"\" clears)."

    field :language, :string,
      required: false,
      description: "Language code, e.g. de (\"\" clears)."

    field :tags, {:list, :string},
      required: false,
      description: "REPLACES the full tag set (normalized lowercase)."
  end

  @impl true
  def execute(%{id: id} = params, frame),
    do: Mcp.Documents.update(id, params) |> drop_private() |> reply(frame)

  defp drop_private({:ok, doc}), do: {:ok, Map.drop(doc, ["rel_path", "deleted_at"])}
  defp drop_private(other), do: other
end

defmodule Mcp.Tools.VaultReprocess do
  @moduledoc "Re-run a vault document's pipeline: stage \"ocr\" (default) re-extracts the text AND re-classifies; stage \"classify\" re-runs only the metadata pass over the already-extracted text (cheaper; requires text to exist). Safe to repeat — every stage overwrites its own output, and classification fills only EMPTY metadata fields (owner edits win). Runs async: watch status via vault_get_document (processing → ready | failed with last_error)."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:write"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.reprocess"
  @impl Mcp.Tool
  def scopes, do: ["vault:write"]

  schema do
    field :id, :integer, required: true, description: "Document id."

    field :stage, :string,
      required: false,
      description: "\"ocr\" (default, full re-run) or \"classify\" (metadata pass only)."
  end

  @impl true
  def execute(%{id: id} = params, frame),
    do: Mcp.Documents.reprocess(id, params[:stage] || "ocr") |> reply(frame)
end

defmodule Mcp.Tools.VaultDeleteDocument do
  @moduledoc "Soft-delete a vault document: it disappears from lists/search but the encrypted original stays on disk and the record is restored by re-uploading the same file (dedup-by-content). Irreversible purge exists only in the Console. Returns {deleted: true, id}."
  use Anubis.Server.Component, type: :tool, scopes: ["vault:write"]
  use Mcp.Tool
  import Mcp.Documents.ToolUtil
  @impl Mcp.Tool
  def name, do: "vault.delete_document"
  @impl Mcp.Tool
  def scopes, do: ["vault:write"]

  # The derived annotation would already say destructive (verb "delete"), but a
  # soft delete is deliberately reversible — say so explicitly.
  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => true, "idempotentHint" => false}

  schema do
    field :id, :integer, required: true, description: "Document id."
  end

  @impl true
  def execute(%{id: id}, frame), do: Mcp.Documents.soft_delete(id) |> reply(frame)
end
