defmodule Mcp.Approvals.Target do
  @moduledoc """
  Canonical allow/deny targets for authority-bearing automation.

  Automation identities are not human labels: they are security principals.
  Build them from domain-separated, length-prefixed stable fields so neither
  delimiters inside a field nor case-folding can make two definitions share an
  allow/deny target.
  """

  @domain "mcp-automation-target"
  @version "v1"
  @automation_pattern ~r/\Amcp-automation-target:v1:[a-z0-9-]+:sha256:[0-9a-f]{64}\z/

  @doc """
  Return a type-prefixed SHA-256 target for the ordered stable `fields`.

  Every segment is byte-length-prefixed before hashing. The type is included in
  the hash input as well as the visible prefix, preventing cross-type reuse.
  """
  @spec automation(String.t(), [String.t()]) :: String.t()
  def automation(type, fields) when is_binary(type) and is_list(fields) do
    segments = [@domain, @version, type | fields]

    unless Enum.all?(segments, &is_binary/1) do
      raise ArgumentError, "automation target fields must be strings"
    end

    digest =
      segments
      |> Enum.map_join(&length_prefix/1)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    "#{@domain}:#{@version}:#{type}:sha256:#{digest}"
  end

  @doc "True only for the canonical, lower-case versioned automation target form."
  @spec automation?(term()) :: boolean()
  def automation?(target) when is_binary(target), do: Regex.match?(@automation_pattern, target)
  def automation?(_target), do: false

  defp length_prefix(segment), do: "#{byte_size(segment)}:#{segment}"
end
