defmodule Mcp.VaultCipherTest do
  # Guards the configuration that keeps the ignored Cloak advisories
  # (CVE-2026-95105 AES-CTR, CVE-2026-94206 PBKDF2) out of reach. See the
  # Hex audit exceptions in docs/wiki/Security-Model.md.
  use ExUnit.Case, async: true

  alias Mcp.Encrypted.Binary

  defp key, do: :mcp |> Application.fetch_env!(Mcp.Vault) |> Keyword.fetch!(:key)

  defp flip_last_byte(binary) do
    head = binary_part(binary, 0, byte_size(binary) - 1)
    <<last>> = binary_part(binary, byte_size(binary) - 1, 1)
    <<head::binary, Bitwise.bxor(last, 1)::8>>
  end

  # Cloak signals a GCM authentication failure as `{:ok, :error}`; no binary
  # plaintext may come back for altered or foreign ciphertext.
  defp plaintext?({:ok, value}) when is_binary(value), do: true
  defp plaintext?(_result), do: false

  test "initialization replaces every supplied cipher with the GCM default" do
    assert {:ok, config} =
             Mcp.Vault.init(
               key: key(),
               ciphers: [legacy: {Cloak.Ciphers.AES.CTR, tag: "AES.CTR.V1", key: key()}]
             )

    assert [default: {Cloak.Ciphers.AES.GCM, options}] = Keyword.fetch!(config, :ciphers)
    assert Keyword.fetch!(options, :tag) == "AES.GCM.V1"
    assert Keyword.fetch!(options, :key) == key()
  end

  test "the running vault encrypts only with the AES-GCM default cipher" do
    assert {:ok, ciphertext} = Mcp.Vault.encrypt("secret")
    assert {:ok, "secret"} = Mcp.Vault.decrypt(ciphertext)
    assert Cloak.Ciphers.AES.GCM.can_decrypt?(ciphertext, tag: "AES.GCM.V1")

    for label <- [:ctr, :aes_ctr, :retired] do
      assert {:error, %Cloak.MissingCipher{}} = Mcp.Vault.encrypt("secret", label)
    end
  end

  test "tampered AES-GCM ciphertext fails authentication" do
    {:ok, ciphertext} = Mcp.Vault.encrypt("secret")

    tampered = flip_last_byte(ciphertext)

    refute plaintext?(Mcp.Vault.decrypt(tampered))
    refute plaintext?(Binary.load(tampered))
    assert {:ok, "secret"} = Binary.load(ciphertext)
  end

  test "AES-CTR ciphertext under the same key is rejected" do
    {:ok, ctr} = Cloak.Ciphers.AES.CTR.encrypt("secret", tag: "AES.CTR.V1", key: key())
    assert {:error, %Cloak.MissingCipher{}} = Mcp.Vault.decrypt(ctr)

    # A CTR body relabelled with the GCM tag carries no GCM authentication tag.
    {:ok, forged} = Cloak.Ciphers.AES.CTR.encrypt("secret", tag: "AES.GCM.V1", key: key())
    refute plaintext?(Mcp.Vault.decrypt(forged))
  end
end
