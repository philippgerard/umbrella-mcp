defmodule Mcp.Environment.LocationObservation do
  @moduledoc """
  Provider-attributed location observation retained for audit, queries, and
  idempotency.

  Exact coordinates, common typed telemetry, and the complete bounded source
  payload are kept for future owner-controlled uses. `source` identifies the
  adapter that normalized the payload; it is provenance, not the canonical
  identity of this context. Rows are append-only and first-write-wins by their
  deterministic `event_uid`; a replay returns the retained evidence unchanged.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @fields ~w(event_uid source source_topic tracker_id event_type observed_at received_at latitude longitude accuracy_m altitude_m velocity_kmh vertical_accuracy_m battery_percent course_deg connection trigger transition_event waypoint raw_payload place_id)a

  @primary_key {:event_uid, :string, autogenerate: false}
  schema "location_observations" do
    field :source, :string
    field :source_topic, :string
    field :tracker_id, :string
    field :event_type, :string
    field :observed_at, :integer
    field :received_at, :integer
    field :latitude, :float
    field :longitude, :float
    field :accuracy_m, :float
    field :altitude_m, :float
    field :velocity_kmh, :float
    field :vertical_accuracy_m, :float
    field :battery_percent, :float
    field :course_deg, :float
    field :connection, :string
    field :trigger, :string
    field :transition_event, :string
    field :waypoint, :string
    field :raw_payload, :string
    field :place_id, :integer
  end

  def changeset(observation, attrs) do
    observation
    |> cast(attrs, @fields)
    |> update_change(:source, &String.trim/1)
    |> update_change(:source_topic, &String.trim/1)
    |> update_change(:tracker_id, &String.trim/1)
    |> update_change(:event_type, &String.trim/1)
    |> update_change(:transition_event, &String.trim/1)
    |> update_change(:waypoint, &String.trim/1)
    |> validate_required([
      :event_uid,
      :source,
      :event_type,
      :observed_at,
      :received_at,
      :latitude,
      :longitude,
      :raw_payload,
      :place_id
    ])
    |> validate_inclusion(:event_type, ["location", "transition"])
    |> validate_inclusion(:transition_event, ["enter", "leave"])
    |> validate_number(:observed_at, greater_than_or_equal_to: 0)
    |> validate_number(:received_at, greater_than_or_equal_to: 0)
    |> validate_number(:latitude, greater_than_or_equal_to: -90, less_than_or_equal_to: 90)
    |> validate_number(:longitude, greater_than_or_equal_to: -180, less_than_or_equal_to: 180)
    |> validate_number(:accuracy_m, greater_than_or_equal_to: 0, less_than_or_equal_to: 100_000)
    |> validate_number(:altitude_m,
      greater_than_or_equal_to: -10_000,
      less_than_or_equal_to: 100_000
    )
    |> validate_number(:velocity_kmh, greater_than_or_equal_to: 0, less_than_or_equal_to: 10_000)
    |> validate_number(:vertical_accuracy_m,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100_000
    )
    |> validate_number(:battery_percent, greater_than_or_equal_to: 0, less_than_or_equal_to: 100)
    |> validate_number(:course_deg, greater_than_or_equal_to: 0, less_than_or_equal_to: 360)
    |> validate_number(:place_id, greater_than: 0)
    |> validate_length(:event_uid, is: 64)
    |> validate_length(:source, max: 64)
    |> validate_length(:source_topic, max: 255)
    |> validate_length(:tracker_id, max: 32)
    |> validate_length(:connection, max: 32)
    |> validate_length(:trigger, max: 32)
    |> validate_length(:waypoint, max: 255)
    |> validate_length(:raw_payload, max: 65_536)
  end
end
