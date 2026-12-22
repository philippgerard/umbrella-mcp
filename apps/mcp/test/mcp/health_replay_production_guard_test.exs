defmodule Mcp.Health.Replay.ProductionGuardTest do
  use ExUnit.Case, async: true

  alias Mcp.Health.Replay.ProductionGuard

  @mountinfo """
  36 25 0:32 / /source ro,relatime - ext4 /dev/mapper/data rw,errors=remount-ro
  37 25 0:33 / /work rw,nosuid,nodev,noexec,relatime - tmpfs tmpfs rw,size=8388608k
  """
  @no_swap "Filename\tType\tSize\tUsed\tPriority\n"

  test "accepts only the exact read-only source and hardened tmpfs work mounts" do
    assert :ok = verify()

    assert {:ok, mounts} = ProductionGuard.parse_mountinfo(@mountinfo)

    assert %{filesystem: "ext4", options: source, super_options: source_super} =
             Enum.find(mounts, &(&1.path == "/source"))

    assert MapSet.member?(source, "ro")
    assert MapSet.member?(source_super, "rw")
  end

  test "fails closed when the source mount is writable or only an ancestor is read-only" do
    writable = String.replace(@mountinfo, "/source ro,relatime", "/source rw,relatime")

    assert {:error, %{"code" => "source_mount_not_read_only"}} = verify(mountinfo: writable)

    ancestor = String.replace(@mountinfo, " /source ro,", " / ro,")
    assert {:error, %{"code" => "source_mount_not_found"}} = verify(mountinfo: ancestor)
  end

  test "fails closed unless work is an exact hardened tmpfs mount" do
    disk = String.replace(@mountinfo, "- tmpfs tmpfs", "- ext4 /dev/mapper/data")
    assert {:error, %{"code" => "work_mount_not_private"}} = verify(mountinfo: disk)

    executable = String.replace(@mountinfo, ",noexec", "")

    assert {:error, %{"code" => "work_mount_not_private"}} =
             verify(mountinfo: executable)
  end

  test "fails closed unless the private work tmpfs proves at least eight GiB" do
    missing_size = String.replace(@mountinfo, ",size=8388608k", "")

    assert {:error, %{"code" => "work_mount_capacity_insufficient"}} =
             verify(mountinfo: missing_size)

    undersized = String.replace(@mountinfo, "size=8388608k", "size=8388607k")

    assert {:error, %{"code" => "work_mount_capacity_insufficient"}} =
             verify(mountinfo: undersized)

    bytes = String.replace(@mountinfo, "size=8388608k", "size=8589934592")
    assert :ok = verify(mountinfo: bytes)

    gibibytes = String.replace(@mountinfo, "size=8388608k", "size=8G")
    assert :ok = verify(mountinfo: gibibytes)
  end

  test "fails closed with any non-loopback interface or active swap" do
    assert {:error, %{"code" => "network_not_isolated"}} = verify(interfaces: ["lo", "eth0"])

    swaps = @no_swap <> "/swapfile file 1048576 0 -2\n"
    assert {:error, %{"code" => "swap_enabled"}} = verify(swaps: swaps)
  end

  test "malformed kernel evidence is never treated as isolation proof" do
    assert {:error, %{"code" => "invalid_mountinfo"}} = verify(mountinfo: "not mountinfo")
    assert {:error, %{"code" => "invalid_mountinfo"}} = ProductionGuard.parse_mountinfo(:invalid)

    assert {:error, %{"code" => "invalid_production_guard"}} =
             ProductionGuard.verify(:invalid, :invalid, :invalid)

    assert {:error, %{"code" => "mountinfo_unavailable"}} = verify(mountinfo: :invalid)
    assert {:error, %{"code" => "swap_state_unavailable"}} = verify(swaps: "")

    assert {:error, %{"code" => "swap_state_unavailable"}} =
             verify(swaps: "unexpected header\n")

    assert {:error, %{"code" => "swap_state_unavailable"}} = verify(swaps: :invalid)

    assert {:error, %{"code" => "network_state_unavailable"}} =
             verify(interfaces: :unknown)
  end

  test "default mount evidence remains fail closed for absent paths" do
    suffix = System.unique_integer([:positive])

    assert {:error, %{"code" => mountinfo_code}} =
             ProductionGuard.verify(
               "/__mcp-health-replay-missing-source-#{suffix}",
               "/__mcp-health-replay-missing-work-#{suffix}",
               interfaces: ["lo"],
               swaps: @no_swap,
               revision: "01234567",
               expected_revision: "01234567"
             )

    assert mountinfo_code in ~w(mountinfo_unavailable source_mount_not_found)
  end

  test "binds the running image to the exact expected candidate revision" do
    assert :ok =
             verify(
               revision: "01234567",
               expected_revision: "01234567" <> String.duplicate("0", 32)
             )

    assert {:error, %{"code" => "candidate_revision_unbound"}} =
             verify(revision: "unknown")

    assert {:error, %{"code" => "candidate_revision_unbound"}} =
             verify(expected_revision: nil)

    assert {:error, %{"code" => "candidate_revision_mismatch"}} =
             verify(revision: "01234567", expected_revision: "89abcdef")
  end

  test "mountinfo path escapes are decoded before exact matching" do
    escaped =
      @mountinfo
      |> String.replace(" /source ", " /source\\040data ")
      |> String.replace(" /work ", " /private\\040work ")

    assert :ok =
             ProductionGuard.verify("/source data", "/private work",
               mountinfo: escaped,
               interfaces: ["lo"],
               swaps: @no_swap,
               revision: "01234567",
               expected_revision: "01234567"
             )
  end

  defp verify(overrides \\ []) do
    defaults = [
      mountinfo: @mountinfo,
      interfaces: ["lo"],
      swaps: @no_swap,
      revision: "01234567",
      expected_revision: "01234567"
    ]

    ProductionGuard.verify("/source", "/work", Keyword.merge(defaults, overrides))
  end
end
