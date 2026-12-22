defmodule Mcp.Food.Image do
  @moduledoc """
  Image handling for Food photos (ported from the earlier TypeScript server's `images.ts`, `sharp`
  to `Vix`/`Image` = libvips). Validates and re-encodes uploaded photos to clean
  JPEG, downscales a copy for the vision call, stores the archival copy on the
  data volume, and fetches remote image URLs behind an SSRF guard. It supports
  direct `POST /food-photo` intake plus MCP `image_base64` and `image_url` inputs;
  the separate archiver may later move stored originals to S3.
  """

  @min_image_bytes 4 * 1024
  @max_long_edge 2048
  # Decompression / pixel-bomb ceiling: a tiny file can decode to enormous
  # dimensions. `Image.open` is lazy (reads the header), so the width×height check
  # is cheap and happens BEFORE any pixels are materialized. Tunable via app env.
  @default_max_pixels 40_000_000
  @jpeg_quality 80
  @vision_max_long_edge 1024
  @vision_jpeg_quality 72
  @fetch_max_bytes 25 * 1024 * 1024
  @fetch_timeout_ms 10_000

  @mime_ext %{
    "image/jpeg" => "jpg",
    "image/jpg" => "jpg",
    "image/png" => "png",
    "image/webp" => "webp",
    "image/heic" => "heic",
    "image/heif" => "heif"
  }

  def ext_for_mime(mime), do: Map.get(@mime_ext, String.downcase(mime || ""), "bin")

  defp image_store, do: Application.get_env(:mcp, :image_store_path) || "/data/images"

  @doc "Absolute root of the on-disk image store (the GC + archiver scan this)."
  def store_path, do: image_store()

  @doc "Absolute on-disk path for a stored image's `rel_path` (under the image store)."
  def local_path(rel_path) when is_binary(rel_path), do: Path.join(image_store(), rel_path)

  @doc "Magic-byte sniff → the detected mime, or nil. (Image.open also validates.)"
  def sniff_mime(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def sniff_mime(<<0x89, 0x50, 0x4E, 0x47, _::binary>>), do: "image/png"
  def sniff_mime(<<"RIFF", _::bytes-4, "WEBP", _::binary>>), do: "image/webp"

  def sniff_mime(<<_::bytes-4, "ftyp", brand::bytes-4, _::binary>>)
      when brand in ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1"],
      do: "image/heic"

  def sniff_mime(_), do: nil

  @doc """
  Validate + re-encode an uploaded image to clean, EXIF-stripped, downscaled JPEG.
  Returns `{:ok, %{bytes, mime, width, height, orig_bytes, orig_mime}}` or
  `{:error, %{reason, message}}` (reason: too_small | unknown_format | decode_failed).
  """
  def normalize(input, declared_mime) when is_binary(input) do
    sniffed = sniff_mime(input)

    cond do
      sniffed == nil ->
        {:error,
         %{
           reason: :unknown_format,
           message: "unrecognized image format (declared=#{declared_mime})"
         }}

      byte_size(input) < @min_image_bytes ->
        {:error,
         %{
           reason: :too_small,
           message: "image too small (#{byte_size(input)}B < #{@min_image_bytes}B minimum)"
         }}

      true ->
        decode_and_reencode(input, sniffed)
    end
  end

  defp decode_and_reencode(input, sniffed) do
    with {:ok, img} <- Image.open(input, []),
         :ok <- within_pixel_cap(img),
         {:ok, img} <- autorotate(img),
         {:ok, img} <- maybe_resize(img, @max_long_edge),
         {:ok, out} <- write_jpeg(img, @jpeg_quality) do
      {:ok,
       %{
         bytes: out,
         mime: "image/jpeg",
         width: Image.width(img),
         height: Image.height(img),
         orig_bytes: byte_size(input),
         orig_mime: sniffed
       }}
    else
      # Only the pixel guard returns a domain error. Image.Error also has a
      # reason field and may include the input in its diagnostic value.
      {:error, %{reason: :too_large} = e} when not is_struct(e) ->
        {:error, e}

      {:error, _reason} ->
        {:error, %{reason: :decode_failed, message: "libvips could not decode the image"}}
    end
  rescue
    e -> {:error, %{reason: :decode_failed, message: "libvips raised: #{Exception.message(e)}"}}
  end

  defp max_pixels, do: Application.get_env(:mcp, :image_max_pixels, @default_max_pixels)

  defp within_pixel_cap(img) do
    px = Image.width(img) * Image.height(img)

    if px > max_pixels(),
      do:
        {:error,
         %{reason: :too_large, message: "image exceeds the #{max_pixels()}px cap (#{px}px)"}},
      else: :ok
  end

  @doc """
  Downscale an already-normalized JPEG for the vision call (smaller payload → less
  vision token cost). Falls back to the input bytes on any libvips error.
  """
  def downscale_for_vision(bytes) when is_binary(bytes) do
    with {:ok, img} <- Image.open(bytes, []),
         {:ok, img} <- autorotate(img),
         true <- max(Image.width(img), Image.height(img)) > @vision_max_long_edge,
         {:ok, img} <- Image.thumbnail(img, @vision_max_long_edge),
         {:ok, out} <- write_jpeg(img, @vision_jpeg_quality) do
      out
    else
      _ -> bytes
    end
  rescue
    _ -> bytes
  end

  # Photos carry EXIF, XMP and IPTC blocks that can name the device, the time and
  # the GPS position. The stored copy and the copy sent to the vision model must
  # not contain them. The orientation tag goes with the rest, so callers apply
  # `autorotate/1` before writing. A colour profile the picture needs to render
  # correctly is kept by the library.
  defp write_jpeg(img, quality) do
    Image.write(img, :memory, suffix: ".jpg", quality: quality, strip_metadata: true)
  end

  defp autorotate(img) do
    case Image.autorotate(img) do
      # Image.autorotate returns {:ok, {image, %{angle, flip}}}.
      {:ok, {rotated, _flags}} -> {:ok, rotated}
      {:ok, rotated} -> {:ok, rotated}
      _ -> {:ok, img}
    end
  end

  defp maybe_resize(img, max_edge) do
    if max(Image.width(img), Image.height(img)) > max_edge do
      Image.thumbnail(img, max_edge)
    else
      {:ok, img}
    end
  end

  @doc """
  Save normalized bytes to `<store>/YYYY-MM/<sha256>.<ext>`. Returns
  `%{local_path, rel_path, sha256, bytes, mime}`.
  """
  def save_image(bytes, mime) do
    sha256 = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    {:ok, now} = DateTime.now("Etc/UTC")
    yyyymm = "#{now.year}-#{String.pad_leading("#{now.month}", 2, "0")}"
    rel_path = "#{yyyymm}/#{sha256}.#{ext_for_mime(mime)}"
    local_path = Path.join(image_store(), rel_path)
    File.mkdir_p!(Path.dirname(local_path))
    File.write!(local_path, bytes)

    %{
      local_path: local_path,
      rel_path: rel_path,
      sha256: sha256,
      bytes: byte_size(bytes),
      mime: mime
    }
  end

  @doc "Best-effort delete of a stored image once no entry references its rel_path."
  def delete_image_file(rel_path) when is_binary(rel_path) do
    if String.contains?(rel_path, "..") or String.starts_with?(rel_path, "/") do
      false
    else
      case Mcp.Repos.Food.query(
             "SELECT 1 FROM food_entries WHERE image_local_path = ? LIMIT 1",
             [rel_path],
             log: false
           ) do
        {:ok, %{rows: []}} -> File.rm(local_path(rel_path)) == :ok
        _ -> false
      end
    end
  rescue
    DBConnection.ConnectionError -> false
  end

  def delete_image_file(_), do: false

  # ── SSRF-guarded remote fetch (image_url path) ──────────────────────────────
  # The guard itself lives in `Mcp.Providers.HTTP` (the canonical home); this is
  # the image-specific wrapper (accept header + content-type → mime).

  @doc "True for loopback / private / link-local / CGNAT / multicast / reserved IPs."
  def private_ip?(ip), do: Mcp.Providers.HTTP.private_ip?(ip)

  @doc """
  Fetch a remote image URL behind the shared SSRF guard (`Mcp.Providers.HTTP`):
  http(s) only, every resolved address validated public, the connection pinned to
  a validated address so the client never re-resolves (no DNS rebinding), redirects
  refused, body size-capped. Returns `{:ok, %{bytes, mime}}` | `{:error, message}`.
  """
  def fetch_remote_image_bytes(raw_url) when is_binary(raw_url) do
    ua = Application.get_env(:mcp, :off_user_agent) || "mcp-umbrella/1.0 (foodlog image fetch)"

    case Mcp.Providers.HTTP.fetch_pinned(raw_url,
           headers: [{"accept", "image/*"}, {"user-agent", ua}],
           max_bytes: @fetch_max_bytes,
           timeout_ms: @fetch_timeout_ms
         ) do
      {:ok, %{headers: headers, body: body}} ->
        {:ok, %{bytes: body, mime: headers |> header("content-type") |> mime_only()}}

      {:error, _} = err ->
        err
    end
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  defp mime_only(nil), do: "image/jpeg"
  defp mime_only(ct), do: ct |> String.split(";") |> hd() |> String.trim()
end
