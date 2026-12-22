defmodule Mcp.Environment.Home.Candidate do
  @moduledoc """
  A bounded, canonical home-place candidate produced by
  `Mcp.Environment.Home.preview/2`.

  Console code keeps these structs in the LiveView process and submits only a
  list index. `Mcp.Environment.Home.set/2` deliberately rejects ordinary maps,
  then validates every field again before persistence.
  """

  @enforce_keys [
    :canonical_label,
    :latitude,
    :longitude,
    :timezone,
    :provider,
    :provider_id
  ]
  defstruct [
    :canonical_label,
    :country_code,
    :latitude,
    :longitude,
    :timezone,
    :provider,
    :provider_id
  ]

  @type t :: %__MODULE__{
          canonical_label: String.t(),
          country_code: String.t() | nil,
          latitude: float(),
          longitude: float(),
          timezone: String.t(),
          provider: String.t(),
          provider_id: String.t()
        }
end
