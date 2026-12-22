defmodule Mcp.FoodImageTest do
  use ExUnit.Case, async: true

  alias Mcp.Food.Image, as: Img

  # A real, decodable JPEG of random RGB noise (incompressible → comfortably over
  # the 4KB min-size gate), built straight through libvips.
  defp noisy_jpeg(side \\ 120) do
    raw = :crypto.strong_rand_bytes(side * side * 3)
    {:ok, vimg} = Vix.Vips.Image.new_from_binary(raw, side, side, 3, :VIPS_FORMAT_UCHAR)
    {:ok, jpg} = Image.write(vimg, :memory, suffix: ".jpg", quality: 90)
    jpg
  end

  defp assert_reopenable_bounded_jpeg(normalized) do
    assert normalized.mime == "image/jpeg"
    assert Img.sniff_mime(normalized.bytes) == "image/jpeg"
    assert {:ok, reopened} = Image.open(normalized.bytes, [])

    assert {Image.width(reopened), Image.height(reopened)} ==
             {normalized.width, normalized.height}

    assert max(Image.width(reopened), Image.height(reopened)) <= 2048
  end

  test "sniff_mime detects the common formats and rejects junk" do
    assert Img.sniff_mime(<<0xFF, 0xD8, 0xFF, 0, 0, 0>>) == "image/jpeg"
    assert Img.sniff_mime(<<0x89, "PNG", 13, 10, 26, 10>>) == "image/png"
    assert Img.sniff_mime("RIFF" <> <<0, 0, 0, 0>> <> "WEBPxxxx") == "image/webp"
    assert Img.sniff_mime(<<0, 0, 0, 0>> <> "ftyp" <> "heic" <> "xxxx") == "image/heic"
    assert Img.sniff_mime("not an image at all") == nil
  end

  test "private_ip? blocks loopback/private/link-local/CGNAT and allows public" do
    for ip <- ~w(127.0.0.1 10.0.0.5 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0 172.16.0.1) do
      assert Img.private_ip?(ip), "expected #{ip} private"
    end

    for ip <- ~w(8.8.8.8 1.1.1.1 93.184.216.34) do
      refute Img.private_ip?(ip), "expected #{ip} public"
    end

    assert Img.private_ip?("::1")
    # IPv4-mapped loopback must also be caught
    assert Img.private_ip?("::ffff:127.0.0.1")
    refute Img.private_ip?("2606:4700:4700::1111")
  end

  test "normalize re-encodes a valid image to bounded JPEG" do
    {:ok, norm} = Img.normalize(noisy_jpeg(), "image/jpeg")
    assert norm.mime == "image/jpeg"
    assert norm.orig_mime == "image/jpeg"
    assert max(norm.width, norm.height) <= 2048
    assert is_binary(norm.bytes) and byte_size(norm.bytes) > 0
  end

  # The same noise picture with an EXIF camera make and a GPS reference, as a
  # phone would write them.
  defp tagged_jpeg(side) do
    raw = :crypto.strong_rand_bytes(side * side * 3)
    {:ok, vimg} = Vix.Vips.Image.new_from_binary(raw, side, side, 3, :VIPS_FORMAT_UCHAR)

    {:ok, tagged} =
      Vix.Vips.Image.mutate(vimg, fn mut ->
        :ok = Vix.Vips.MutableImage.set(mut, "exif-ifd0-Make", :gchararray, "ExampleCam")
        :ok = Vix.Vips.MutableImage.set(mut, "exif-ifd3-GPSLatitudeRef", :gchararray, "N")
      end)

    {:ok, jpg} = Image.write(tagged, :memory, suffix: ".jpg", quality: 90)
    jpg
  end

  test "normalize and the vision downscale remove EXIF metadata" do
    # Larger than the vision long edge, so the downscale re-encodes as well.
    source = tagged_jpeg(1100)
    assert :binary.match(source, "ExampleCam") != :nomatch
    assert {:ok, opened} = Image.open(source, [])
    assert Image.has_metadata?(opened)

    assert {:ok, norm} = Img.normalize(source, "image/jpeg")
    assert :binary.match(norm.bytes, "ExampleCam") == :nomatch
    assert :binary.match(norm.bytes, "Exif") == :nomatch
    assert {:ok, stored} = Image.open(norm.bytes, [])
    refute Image.has_metadata?(stored)

    vision = Img.downscale_for_vision(source)
    refute vision == source
    assert :binary.match(vision, "ExampleCam") == :nomatch
    assert :binary.match(vision, "Exif") == :nomatch
  end

  test "normalize isolates valid and corrupt images under bounded mixed concurrency" do
    valid_jpeg = noisy_jpeg()
    corrupt_jpeg = <<0xFF, 0xD8, 0xFF>> <> :binary.copy(<<0>>, 5_000)

    inputs =
      for index <- 1..8 do
        if rem(index, 2) == 1, do: {:valid, valid_jpeg}, else: {:corrupt, corrupt_jpeg}
      end

    results =
      inputs
      |> Task.async_stream(
        fn {kind, bytes} -> {kind, Img.normalize(bytes, "image/jpeg")} end,
        max_concurrency: 4,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.to_list()

    assert length(results) == length(inputs)
    assert Enum.all?(results, &match?({:ok, _}, &1))

    Enum.each(results, fn
      {:ok, {:valid, {:ok, normalized}}} ->
        assert_reopenable_bounded_jpeg(normalized)

      {:ok, {:corrupt, {:error, %{reason: :decode_failed}}}} ->
        :ok

      result ->
        flunk("unexpected mixed normalization result: #{inspect(result)}")
    end)

    assert {:ok, final_normalized} = Img.normalize(valid_jpeg, "image/jpeg")
    assert_reopenable_bounded_jpeg(final_normalized)
  end

  test "normalize rejects too-small and unrecognized inputs before decoding" do
    assert {:error, %{reason: :too_small}} =
             Img.normalize(<<0xFF, 0xD8, 0xFF, 0::size(800)>>, "image/jpeg")

    assert {:error, %{reason: :unknown_format}} =
             Img.normalize(:crypto.strong_rand_bytes(8000), "image/jpeg")
  end

  test "normalize rejects a pixel bomb over the dimension cap" do
    # 2500x2500 = 6.25MP, over the 5MP test cap (config/test.exs). The guard fires
    # right after Image.open (header read), before any resize/re-encode.
    assert {:error, %{reason: :too_large}} = Img.normalize(noisy_jpeg(2500), "image/jpeg")
  end

  test "downscale_for_vision shrinks a large image and passes garbage through" do
    big = noisy_jpeg(1400)
    small = Img.downscale_for_vision(big)
    assert byte_size(small) < byte_size(big)
    assert Img.downscale_for_vision(<<1, 2, 3>>) == <<1, 2, 3>>
  end

  test "fetch_remote_image_bytes refuses non-http(s) and any private/reserved target" do
    assert {:error, msg} = Img.fetch_remote_image_bytes("ftp://example.com/x.jpg")
    assert msg =~ "http"

    # IP-literal hosts hit the guard with no DNS — loopback, RFC1918, CGNAT,
    # link-local (incl. the cloud metadata IP), and IPv6 loopback are all refused.
    for url <- [
          "http://127.0.0.1/x.jpg",
          "http://10.0.0.5/x.jpg",
          "http://192.168.1.20/x.jpg",
          "http://169.254.169.254/latest/meta-data",
          "https://100.64.0.1/x.jpg",
          "http://[::1]/x.jpg"
        ] do
      assert {:error, msg} = Img.fetch_remote_image_bytes(url)
      assert msg =~ "private or reserved", "expected #{url} refused, got: #{msg}"
    end
  end
end
