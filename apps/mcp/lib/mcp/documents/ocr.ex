defmodule Mcp.Documents.Ocr do
  @moduledoc """
  Mistral Document AI client (`POST /v1/ocr`) — the vault's only OCR engine,
  called DIRECTLY with the owner's Mistral API key (single-vendor by owner
  decision: no document bytes or text ever route through OpenRouter). Not an
  `Mcp.Llm` provider because `/v1/ocr` is not chat-shaped; each call is still
  recorded in the shared LLM ledger via `Mcp.Llm.record/1` (flat page pricing).

  Small files go inline as a base64 data URI; larger ones take the Files API
  round-trip (upload purpose=ocr → signed URL → OCR → best-effort delete).
  Errors are classified `:transient` (429/5xx/network — worth an Oban retry)
  vs `:permanent` (4xx — a retry cannot help).

  Tables are requested as markdown (`table_format=markdown`), which makes Mistral
  externalize them into `pages[].tables[]` with `[tbl-N.md]` placeholders in the page
  markdown; `parse_ocr` inlines them back so the stored page text is self-contained
  (retrievable over MCP + FTS-searchable). Each detected image is replaced by a text
  description from Mistral's per-image annotation pass (`bbox_annotation_format`, the
  $5/1000-page Document AI tier — gated by `:vault_ocr_image_annotations`, default on);
  an image with no annotation collapses to a neutral `[image]` marker.
  """

  @ocr_endpoint "https://api.mistral.ai/v1/ocr"
  @files_endpoint "https://api.mistral.ai/v1/files"
  @model "mistral-ocr-latest"
  @default_inline_max 8 * 1024 * 1024
  @timeout 180_000
  # Mistral OCR 4 list price: USD 4 / 1000 pages basic, USD 5 / 1000 pages with the
  # Document AI annotation pass (per-image bbox annotations, on by default).
  @cost_per_page 0.004
  @annotated_cost_per_page 0.005

  # Schema for the per-image annotation (`bbox_annotation_format`): a short type plus
  # a description that transcribes any text/numbers/data in the figure, so an image
  # becomes readable text in the stored page markdown instead of a bare marker.
  @image_annotation_schema %{
    "type" => "json_schema",
    "json_schema" => %{
      "name" => "image_annotation",
      "strict" => true,
      "schema" => %{
        "type" => "object",
        "title" => "ImageAnnotation",
        "additionalProperties" => false,
        "required" => ["image_type", "description"],
        "properties" => %{
          "image_type" => %{
            "type" => "string",
            "description" =>
              "What the image is (chart, table, diagram, photo, logo, signature, stamp, …)."
          },
          "description" => %{
            "type" => "string",
            "description" =>
              "A thorough description of the image. Transcribe verbatim any text, numbers, axis labels, legends, or tabular values it contains."
          }
        }
      }
    }
  }

  @doc """
  OCR a document. Returns `{:ok, %{pages: [%{page_no, markdown}], model,
  pages_processed}}` or `{:error, {:transient | :permanent, message}}`.
  """
  @spec run(binary(), String.t(), String.t()) ::
          {:ok, map()} | {:error, {:transient | :permanent, String.t()}}
  def run(bytes, content_type, filename) do
    case api_key() do
      key when is_binary(key) and key != "" ->
        t0 = System.monotonic_time(:millisecond)
        result = do_run(key, bytes, content_type, filename)
        ledger(result, System.monotonic_time(:millisecond) - t0)
        result

      _ ->
        {:error, {:permanent, "MISTRAL_API_KEY is not set (Console → Settings → documents)"}}
    end
  end

  defp do_run(key, bytes, content_type, filename) do
    if byte_size(bytes) <= inline_max() do
      ocr_call(key, inline_chunk(bytes, content_type))
    else
      with {:ok, file_id} <- upload(key, bytes, filename),
           {:ok, url} <- signed_url(key, file_id),
           result <- ocr_call(key, %{"type" => "document_url", "document_url" => url}) do
        delete_file(key, file_id)
        result
      end
    end
  end

  # Images go in as image_url chunks, everything else as document_url.
  defp inline_chunk(bytes, "image/" <> _ = mime),
    do: %{"type" => "image_url", "image_url" => "data:#{mime};base64,#{Base.encode64(bytes)}"}

  defp inline_chunk(bytes, mime),
    do: %{
      "type" => "document_url",
      "document_url" => "data:#{mime};base64,#{Base.encode64(bytes)}"
    }

  defp ocr_call(key, document_chunk) do
    base = %{
      "model" => @model,
      "document" => document_chunk,
      "table_format" => "markdown",
      "include_image_base64" => false
    }

    # When the annotation pass is on, mirror Mistral's documented annotation config
    # (include_image_base64: true) so the per-image annotations are reliably produced.
    # The returned image bytes are parsed off and discarded — we never store them.
    body =
      Jason.encode!(
        if annotate_images?() do
          base
          |> Map.put("bbox_annotation_format", @image_annotation_schema)
          |> Map.put("include_image_base64", true)
        else
          base
        end
      )

    case request(:post, @ocr_endpoint, json_headers(key), body, @timeout) do
      {:ok, %Finch.Response{status: s, body: raw}} when s in 200..299 ->
        parse_ocr(raw)

      other ->
        http_error("OCR", other)
    end
  end

  defp parse_ocr(raw) do
    case Jason.decode(raw) do
      {:ok, %{"pages" => pages} = body} when is_list(pages) ->
        {:ok,
         %{
           pages:
             Enum.map(pages, fn p ->
               %{
                 page_no: (p["index"] || 0) + 1,
                 markdown:
                   resolve_placeholders(p["markdown"] || "", p["tables"] || [], p["images"] || [])
               }
             end),
           model: body["model"] || @model,
           pages_processed: get_in(body, ["usage_info", "pages_processed"]) || length(pages)
         }}

      _ ->
        {:error, {:permanent, "Mistral OCR: unexpected response shape"}}
    end
  end

  # Because we request `table_format=markdown`, Mistral lifts every table OUT of the
  # page markdown into `pages[].tables[]` and leaves a `[tbl-N.md](tbl-N.md)`
  # placeholder behind. Inline each table's content where its placeholder sits so the
  # stored page text is SELF-CONTAINED — otherwise the tables (often the whole point of
  # the document, e.g. lab values) are dropped and unreachable over MCP.
  #
  # Image placeholders (`![img-N.ext](img-N.ext)`) are replaced by the figure's text
  # annotation from the bbox pass, so a chart/table image becomes readable text; an
  # image without an annotation (pass disabled, or none produced) collapses to a
  # neutral `[image]` marker rather than a dangling link.
  defp resolve_placeholders(markdown, tables, images) do
    markdown
    |> inline_tables(tables)
    |> inline_images(images)
  end

  defp inline_tables(markdown, tables) when is_list(tables) and tables != [] do
    # Key each table by its `id` AND by the positional `tbl-<i>.md`/`.html` ref, so
    # resolution holds whichever placeholder scheme the API uses.
    by_ref =
      tables
      |> Enum.with_index()
      |> Enum.flat_map(fn {t, i} ->
        content = t["content"] || ""
        [{t["id"], content}, {"tbl-#{i}.md", content}, {"tbl-#{i}.html", content}]
      end)
      |> Enum.reject(fn {k, _} -> is_nil(k) end)
      |> Map.new()

    # Function replacement (not a template) so table content with backslashes or `\N`
    # sequences is inserted literally. Unresolved refs keep their placeholder.
    Regex.replace(~r/\[[^\]]*\]\((tbl-[^)]+)\)/, markdown, fn whole, ref ->
      Map.get(by_ref, ref, whole)
    end)
  end

  defp inline_tables(markdown, _), do: markdown

  defp inline_images(markdown, images) when is_list(images) and images != [] do
    by_id = Map.new(images, fn img -> {img["id"], image_marker(img)} end)

    Regex.replace(~r/!\[[^\]]*\]\((img-[^)]+)\)/, markdown, fn _whole, ref ->
      Map.get(by_id, ref, "[image]")
    end)
  end

  defp inline_images(markdown, _),
    do: String.replace(markdown, ~r/!\[[^\]]*\]\(img-[^)]+\)/, "[image]")

  # Render an image as `[image: <type>] <description>` from its annotation, or a bare
  # `[image]` when the bbox pass produced none.
  defp image_marker(img) do
    ann = decode_annotation(img["image_annotation"])
    desc = ann["description"]
    type = ann["image_type"]

    cond do
      present?(desc) and present?(type) -> "[image: #{String.trim(type)}] #{String.trim(desc)}"
      present?(desc) -> "[image] #{String.trim(desc)}"
      true -> "[image]"
    end
  end

  # The annotation arrives as a JSON string (json_schema output) or, defensively, an
  # already-decoded map.
  defp decode_annotation(ann) when is_map(ann), do: ann

  defp decode_annotation(ann) when is_binary(ann) do
    case Jason.decode(ann) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp decode_annotation(_), do: %{}

  defp present?(s), do: is_binary(s) and String.trim(s) != ""

  # ── Files API round-trip (files > inline_max) ───────────────────────────────

  defp upload(key, bytes, filename) do
    boundary = "mcp-vault-#{System.unique_integer([:positive])}"

    body =
      "--#{boundary}\r\ncontent-disposition: form-data; name=\"purpose\"\r\n\r\nocr\r\n" <>
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"file\"; filename=\"#{filename}\"\r\n" <>
        "content-type: application/octet-stream\r\n\r\n" <>
        bytes <> "\r\n--#{boundary}--\r\n"

    headers = [
      {"authorization", "Bearer #{key}"},
      {"content-type", "multipart/form-data; boundary=#{boundary}"}
    ]

    case request(:post, @files_endpoint, headers, body, @timeout) do
      {:ok, %Finch.Response{status: s, body: raw}} when s in 200..299 ->
        case Jason.decode(raw) do
          {:ok, %{"id" => id}} -> {:ok, id}
          _ -> {:error, {:permanent, "Mistral files: unexpected upload response"}}
        end

      other ->
        http_error("files upload", other)
    end
  end

  defp signed_url(key, file_id) do
    case request(
           :get,
           "#{@files_endpoint}/#{file_id}/url?expiry=24",
           json_headers(key),
           nil,
           30_000
         ) do
      {:ok, %Finch.Response{status: s, body: raw}} when s in 200..299 ->
        case Jason.decode(raw) do
          {:ok, %{"url" => url}} -> {:ok, url}
          _ -> {:error, {:permanent, "Mistral files: unexpected signed-url response"}}
        end

      other ->
        http_error("files signed-url", other)
    end
  end

  # Best-effort: the file expires server-side anyway; a failed delete only logs.
  defp delete_file(key, file_id) do
    request(:delete, "#{@files_endpoint}/#{file_id}", json_headers(key), nil, 30_000)
  rescue
    _ -> :ok
  end

  # ── shared plumbing ─────────────────────────────────────────────────────────

  defp http_error(what, {:ok, %Finch.Response{status: s, body: raw}}) do
    kind = if s == 429 or s >= 500, do: :transient, else: :permanent
    {:error, {kind, "Mistral #{what} HTTP #{s}: #{format_error(raw)}"}}
  end

  defp http_error(what, {:error, e}) do
    {:error, {:transient, "Mistral #{what} request failed: #{Exception.message(e)}"}}
  end

  defp format_error(raw) do
    case Jason.decode(raw || "") do
      {:ok, %{"message" => m}} when is_binary(m) -> m
      {:ok, %{"detail" => d}} -> d |> inspect() |> String.slice(0, 200)
      _ -> String.slice(raw || "", 0, 200)
    end
  end

  defp json_headers(key),
    do: [{"authorization", "Bearer #{key}"}, {"content-type", "application/json"}]

  # Injectable HTTP — stubbed in tests via :mistral_request; default = Finch.
  defp request(method, url, headers, body, timeout) do
    fun = Application.get_env(:mcp, :mistral_request, &__MODULE__.default_request/5)
    fun.(method, url, headers, body, timeout)
  end

  @doc false
  def default_request(method, url, headers, body, timeout) do
    Finch.request(Finch.build(method, url, headers, body), Mcp.Finch, receive_timeout: timeout)
  end

  defp inline_max, do: Application.get_env(:mcp, :vault_ocr_inline_max, @default_inline_max)
  defp api_key, do: Application.get_env(:mcp, :mistral_api_key)

  # Per-image annotation pass (a vision description of each figure). On by default;
  # flip via config / a Console secret to fall back to bare `[image]` markers at the
  # cheaper basic-OCR price.
  defp annotate_images?, do: Application.get_env(:mcp, :vault_ocr_image_annotations, true)

  defp cost_per_page,
    do: if(annotate_images?(), do: @annotated_cost_per_page, else: @cost_per_page)

  defp ledger(result, latency) do
    {status, pages, error} =
      case result do
        {:ok, %{pages_processed: n}} -> {"ok", n, nil}
        {:error, {_kind, msg}} -> {"error", 0, msg}
      end

    Mcp.Llm.record(%{
      provider: "mistral",
      model: @model,
      context: "vault",
      task: "ocr",
      cost_usd: pages * cost_per_page(),
      latency_ms: latency,
      status: status,
      error: error
    })
  end
end
