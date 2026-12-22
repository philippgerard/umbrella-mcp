defmodule Mcp.Documents.Store do
  @moduledoc """
  Encrypted, content-addressed blob store for original document bytes on the
  data volume. Every original is encrypted at rest with AES-256-GCM under the
  documents cipher key (`DOCUMENTS_CIPHER_KEY`, its own Docker volume in prod),
  so the volume — and any backup of it — holds only ciphertext; the key lives
  in the deploy environment, separate from the data.

  Layout mirrors the food image store: `<store>/YYYY-MM/<sha256>.enc`, with the
  sha256 of the PLAINTEXT as the address (natural dedup key; the DB row pins
  sha256 → rel_path). The sha doubles as the AEAD associated data, so a
  decrypt only succeeds for the exact content the row claims — a swapped or
  bit-rotted file fails closed instead of decrypting to something else.

  File format: `"MDOC1" <> iv(12) <> tag(16) <> ciphertext`.
  """

  @magic "MDOC1"
  @cipher :aes_256_gcm
  @blob_overhead byte_size(@magic) + 12 + 16

  defp store_path, do: Application.get_env(:mcp, :document_store_path) || "/data/documents"

  @doc "Absolute root of the on-disk document store."
  def root, do: store_path()

  @doc "Absolute on-disk path for a stored document's `rel_path` (under the store)."
  def local_path(rel_path) when is_binary(rel_path), do: Path.join(store_path(), rel_path)

  @doc """
  Encrypt + write plaintext bytes. Content-addressed: the same bytes always land
  at the same rel_path (re-encryption with a fresh IV just overwrites in place).
  Returns `%{rel_path, sha256, byte_size}` (byte_size = plaintext size).
  """
  @spec put(binary()) :: %{rel_path: String.t(), sha256: String.t(), byte_size: integer()}
  def put(bytes) when is_binary(bytes) do
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    {:ok, now} = DateTime.now("Etc/UTC")
    yyyymm = "#{now.year}-#{String.pad_leading("#{now.month}", 2, "0")}"
    rel_path = "#{yyyymm}/#{sha}.enc"
    local = local_path(rel_path)

    iv = :crypto.strong_rand_bytes(12)
    {ciphertext, tag} = :crypto.crypto_one_time_aead(@cipher, key(), iv, bytes, sha, true)

    File.mkdir_p!(Path.dirname(local))
    File.write!(local, @magic <> iv <> tag <> ciphertext)

    %{rel_path: rel_path, sha256: sha, byte_size: byte_size(bytes)}
  end

  @doc """
  Read + decrypt a stored document. The caller passes the row's sha256 — it is
  the AEAD associated data, so decryption authenticates that the file holds
  exactly that content. `{:ok, bytes} | {:error, message}`.
  """
  @spec read(String.t(), String.t()) :: {:ok, binary()} | {:error, String.t()}
  def read(rel_path, sha256) when is_binary(rel_path) and is_binary(sha256) do
    with :ok <- safe_rel(rel_path),
         {:ok, blob} <- read_file(rel_path) do
      case blob do
        <<@magic, iv::binary-size(12), tag::binary-size(16), ciphertext::binary>> ->
          case :crypto.crypto_one_time_aead(@cipher, key(), iv, ciphertext, sha256, tag, false) do
            plain when is_binary(plain) -> {:ok, plain}
            _ -> {:error, "decryption failed (wrong key or corrupted file)"}
          end

        _ ->
          {:error, "not an encrypted document blob"}
      end
    end
  end

  @doc """
  Bounded authenticated read for callers serving stored originals.

  The file is opened before its size is checked, so replacement of the path
  cannot swap in a different inode between validation and reading. At most the
  configured ciphertext ceiling (`max_plain_bytes + 33`) is read, and the size
  is checked again on the same open file before authenticated decryption.
  """
  @spec read_bounded(String.t(), String.t(), pos_integer()) ::
          {:ok, binary()}
          | {:error,
             :invalid_locator
             | :too_large
             | :missing
             | :unavailable
             | :invalid_blob
             | :size_mismatch
             | :decrypt_failed}
  def read_bounded(rel_path, sha256, max_plain_bytes)
      when is_binary(rel_path) and is_binary(sha256) and is_integer(max_plain_bytes) and
             max_plain_bytes > 0 do
    do_read_bounded(rel_path, sha256, nil, max_plain_bytes)
  end

  def read_bounded(_rel_path, _sha256, _max_plain_bytes), do: {:error, :invalid_locator}

  @doc """
  Like `read_bounded/3`, additionally requiring the ciphertext length to match
  the row's expected plaintext size plus the fixed envelope overhead.
  """
  @spec read_bounded(String.t(), String.t(), non_neg_integer(), pos_integer()) ::
          {:ok, binary()} | {:error, atom()}
  def read_bounded(rel_path, sha256, expected_plain_bytes, max_plain_bytes)
      when is_binary(rel_path) and is_binary(sha256) and is_integer(expected_plain_bytes) and
             expected_plain_bytes >= 0 and is_integer(max_plain_bytes) and max_plain_bytes > 0 do
    do_read_bounded(rel_path, sha256, expected_plain_bytes, max_plain_bytes)
  end

  def read_bounded(_rel_path, _sha256, _expected_plain_bytes, _max_plain_bytes),
    do: {:error, :invalid_locator}

  defp do_read_bounded(rel_path, sha256, expected_plain_bytes, max_plain_bytes) do
    with :ok <- safe_document_rel(rel_path),
         {:ok, io} <- open_bounded(rel_path) do
      try do
        read_open_bounded(io, sha256, expected_plain_bytes, max_plain_bytes)
      after
        File.close(io)
      end
    end
  end

  @doc "Best-effort delete of a stored blob by rel_path. Never raises."
  @spec delete(String.t()) :: boolean()
  def delete(rel_path) when is_binary(rel_path) do
    case safe_rel(rel_path) do
      :ok -> File.rm(local_path(rel_path)) == :ok
      _ -> false
    end
  end

  def delete(_), do: false

  defp read_file(rel_path) do
    case File.read(local_path(rel_path)) do
      {:ok, blob} -> {:ok, blob}
      {:error, reason} -> {:error, "stored file unreadable (#{reason})"}
    end
  end

  defp open_bounded(rel_path) do
    case File.open(local_path(rel_path), [:read, :binary, :raw]) do
      {:ok, io} -> {:ok, io}
      {:error, :enoent} -> {:error, :missing}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp read_open_bounded(io, sha256, expected_plain_bytes, max_plain_bytes) do
    max_blob_bytes = max_plain_bytes + @blob_overhead

    with {:ok, before_size} <- open_file_size(io),
         :ok <- expected_blob_size(before_size, expected_plain_bytes),
         :ok <- bounded_blob_size(before_size, max_blob_bytes),
         {:ok, blob} <- read_exact(io, before_size),
         {:ok, after_size} <- current_file_size(io),
         :ok <- unchanged_size(before_size, after_size, max_blob_bytes) do
      decrypt_bounded(blob, sha256, max_plain_bytes)
    end
  end

  defp expected_blob_size(_size, nil), do: :ok

  defp expected_blob_size(size, expected_plain_bytes) do
    if size == expected_plain_bytes + @blob_overhead,
      do: :ok,
      else: {:error, :size_mismatch}
  end

  defp open_file_size(io) do
    with {:ok, size} when is_integer(size) and size >= 0 <- :file.position(io, :eof),
         {:ok, 0} <- :file.position(io, :bof) do
      {:ok, size}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp current_file_size(io) do
    case :file.position(io, :eof) do
      {:ok, size} when is_integer(size) and size >= 0 -> {:ok, size}
      _ -> {:error, :unavailable}
    end
  end

  defp bounded_blob_size(size, max_blob_bytes)
       when is_integer(size) and size >= @blob_overhead and size <= max_blob_bytes,
       do: :ok

  defp bounded_blob_size(size, max_blob_bytes)
       when is_integer(size) and size > max_blob_bytes,
       do: {:error, :too_large}

  defp bounded_blob_size(_size, _max_blob_bytes), do: {:error, :invalid_blob}

  defp read_exact(io, size) do
    case IO.binread(io, size) do
      blob when is_binary(blob) and byte_size(blob) == size -> {:ok, blob}
      blob when is_binary(blob) -> {:error, :size_mismatch}
      :eof -> {:error, :size_mismatch}
      _ -> {:error, :unavailable}
    end
  end

  defp unchanged_size(size, size, _max_blob_bytes), do: :ok

  defp unchanged_size(_before, _after, _max_blob_bytes), do: {:error, :size_mismatch}

  defp decrypt_bounded(
         <<@magic, iv::binary-size(12), tag::binary-size(16), ciphertext::binary>>,
         sha256,
         max_plain_bytes
       )
       when byte_size(ciphertext) <= max_plain_bytes do
    case :crypto.crypto_one_time_aead(@cipher, key(), iv, ciphertext, sha256, tag, false) do
      plain when is_binary(plain) and byte_size(plain) <= max_plain_bytes -> {:ok, plain}
      _ -> {:error, :decrypt_failed}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp decrypt_bounded(_blob, _sha256, _max_plain_bytes), do: {:error, :invalid_blob}

  defp safe_document_rel(rel_path) do
    if Regex.match?(~r/\A\d{4}-\d{2}\/[0-9a-f]{64}\.enc\z/, rel_path),
      do: :ok,
      else: {:error, :invalid_locator}
  end

  defp safe_rel(rel_path) do
    if String.contains?(rel_path, "..") or String.starts_with?(rel_path, "/") do
      {:error, "invalid rel_path"}
    else
      :ok
    end
  end

  # 32-byte AES key. Dev/test get a fixed key from config.exs; prod sets it in
  # runtime.exs from DOCUMENTS_CIPHER_KEY (or derives a domain-separated key
  # from SECRET_KEY_BASE when unset). Fail closed when missing entirely.
  defp key do
    case Application.get_env(:mcp, :documents_cipher_key) do
      key when is_binary(key) and byte_size(key) == 32 ->
        key

      _ ->
        raise "documents cipher key is not configured (:documents_cipher_key, 32 raw bytes)"
    end
  end

  # ── content sniffing (shared by every ingest path) ─────────────────────────

  @accepted_summary "PDF, PNG, JPEG, AVIF, DOCX, PPTX"

  @doc "Human-readable list of accepted upload formats."
  def accepted_summary, do: @accepted_summary

  @doc """
  Magic-byte sniff → the actual content type, or nil for unsupported input.
  The client-declared type / file extension is only a hint (Office files are
  zip containers, so the extension disambiguates docx vs pptx).
  """
  @spec sniff_mime(binary(), String.t() | nil) :: String.t() | nil
  def sniff_mime(bytes, filename_hint \\ nil)
  def sniff_mime(<<"%PDF", _::binary>>, _), do: "application/pdf"
  def sniff_mime(<<0x89, 0x50, 0x4E, 0x47, _::binary>>, _), do: "image/png"
  def sniff_mime(<<0xFF, 0xD8, 0xFF, _::binary>>, _), do: "image/jpeg"

  def sniff_mime(<<_::bytes-4, "ftyp", brand::bytes-4, _::binary>>, _)
      when brand in ["avif", "avis"],
      do: "image/avif"

  def sniff_mime(<<"PK", 0x03, 0x04, _::binary>>, hint) do
    case hint |> to_string() |> Path.extname() |> String.downcase() do
      ".docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      ".pptx" -> "application/vnd.openxmlformats-officedocument.presentationml.presentation"
      _ -> nil
    end
  end

  def sniff_mime(_, _), do: nil

  @doc "Canonical file extension for a stored content type (display only)."
  def ext_for_mime("application/pdf"), do: "pdf"
  def ext_for_mime("image/png"), do: "png"
  def ext_for_mime("image/jpeg"), do: "jpg"
  def ext_for_mime("image/avif"), do: "avif"

  def ext_for_mime("application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
    do: "docx"

  def ext_for_mime("application/vnd.openxmlformats-officedocument.presentationml.presentation"),
    do: "pptx"

  def ext_for_mime(_), do: "bin"
end
