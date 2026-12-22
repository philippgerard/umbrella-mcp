defmodule Mcp.RegistryServerConsistencyTest do
  @moduledoc """
  Tools are declared in two places that must agree:

    * `Mcp.Registry` — the source of truth for the boot scope-assertion and
      approval/auto-execution policies.
    * `Mcp.Server` — the `component(...)` declarations anubis actually advertises
      in `tools/list`.

  A tool added to one but not the other ships silently broken: present in the
  registry but invisible to every client (no `component`), or advertised without
  a scope assertion / policy (no registry entry). This locks the two together.
  """
  use ExUnit.Case, async: true

  defp advertised, do: Mcp.Server.__components__(:tool) |> Enum.map(& &1.handler)

  test "every Mcp.Registry tool is advertised by Mcp.Server" do
    server = MapSet.new(advertised())
    missing = Enum.reject(Mcp.Registry.tools(), &MapSet.member?(server, &1))

    assert missing == [],
           "In Mcp.Registry but NOT registered as a component in Mcp.Server " <>
             "(anubis never advertises them): #{inspect(missing)}"
  end

  test "every Mcp.Server-advertised tool is in Mcp.Registry" do
    registry = MapSet.new(Mcp.Registry.tools())
    extra = Enum.reject(advertised(), &MapSet.member?(registry, &1))

    assert extra == [],
           "Advertised by Mcp.Server but missing from Mcp.Registry " <>
             "(no scope assertion / policy): #{inspect(extra)}"
  end
end
