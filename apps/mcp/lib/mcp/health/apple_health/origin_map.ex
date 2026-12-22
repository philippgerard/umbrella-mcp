defmodule Mcp.Health.AppleHealth.OriginMap do
  @moduledoc """
  Declared attribution of HealthKit producers back to the connector that also
  syncs the same provider directly.

  A record written into HealthKit by a provider's own app arrives here as an
  opaque `healthkit.<digest>` producer, because the normalizer deliberately
  refuses to *infer* that a foreign bundle id means Withings or WHOOP. That
  refusal is right: an inferred provider identity would silently become a global
  ranking.

  An explicitly declared mapping is a different thing. Each entry below names one
  exact bundle id that was verified to produce the recorded digest, so the server
  can recognise a mirror *as* a mirror rather than as an unrelated third
  producer. Guessed entries do not belong here; an unverified bundle id would
  reintroduce inference through the back door.

  The digest is a deterministic function of the full bundle id, so attribution
  needs no migration, no stored column, and no reprojection: it is a lookup on
  the producer string that daily projections already carry.

  Entries can be added without a deploy through the `:apple_health_mirror_origins`
  application key, mapping an exact bundle id to a connector slug. That is an
  owner declaration, not an inference.
  """

  alias Mcp.Health.AppleHealth.Normalizer

  # Verified entries only: each bundle id below was confirmed by recomputing its
  # digest and matching it against a producer actually observed in stored
  # evidence, never by recognising a vendor name.
  #
  #   com.withings.wiScaleNG  -> healthkit.dd755d24dd0f4683a10ab06f43affc20
  #   com.whoop.iphone        -> healthkit.af850d072f54dc8defc2646b7351417f
  @declared %{
    "com.withings.wiScaleNG" => "withings",
    "com.whoop.iphone" => "whoop"
  }

  @doc """
  Connector this HealthKit producer mirrors, when it has been declared.

  Apple's own producer is never a mirror: an Apple Watch measurement has no
  direct counterpart to defer to.
  """
  def attributed_connector("apple"), do: :error

  def attributed_connector(producer) when is_binary(producer) do
    case Map.fetch(producer_map(), producer) do
      {:ok, connector} -> {:ok, connector}
      :error -> :error
    end
  end

  def attributed_connector(_producer), do: :error

  @doc "Every declared bundle id, as its opaque producer digest."
  def producer_map do
    @declared
    |> Map.merge(configured())
    |> Enum.reduce(%{}, fn {bundle_id, connector}, acc ->
      case Normalizer.producer_for(bundle_id) do
        {:ok, producer} -> Map.put(acc, producer, connector)
        :error -> acc
      end
    end)
  end

  defp configured do
    case Application.get_env(:mcp, :apple_health_mirror_origins) do
      map when is_map(map) ->
        Map.new(map, fn {bundle_id, connector} -> {to_string(bundle_id), to_string(connector)} end)

      list when is_list(list) ->
        Map.new(list, fn {bundle_id, connector} ->
          {to_string(bundle_id), to_string(connector)}
        end)

      _ ->
        %{}
    end
  end
end
