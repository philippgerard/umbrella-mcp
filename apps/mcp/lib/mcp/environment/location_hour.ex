defmodule Mcp.Environment.LocationHour do
  @moduledoc "The inferred or manually pinned location for one aligned UTC hour."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:hour_at, :integer, autogenerate: false}
  @sources ~w(manual observation calendar carry_forward home)
  @confidences ~w(high medium low)
  @fields ~w(hour_at place_id source confidence reason evidence_uid evidence_href evidence_etag anchor_at manual updated_at)a

  schema "location_hours" do
    field :place_id, :integer
    field :source, :string
    field :confidence, :string
    field :reason, :string
    field :evidence_uid, :string
    field :evidence_href, :string
    field :evidence_etag, :string
    field :anchor_at, :integer
    field :manual, :boolean, default: false
    field :updated_at, :integer
  end

  def changeset(location_hour, attrs) do
    location_hour
    |> cast(attrs, @fields)
    |> validate_required([:hour_at, :place_id, :source, :confidence, :manual, :updated_at])
    |> validate_number(:place_id, greater_than: 0)
    |> validate_number(:updated_at, greater_than_or_equal_to: 0)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:confidence, @confidences)
    |> validate_length(:reason, max: 500)
    |> validate_length(:evidence_uid, max: 255)
    |> validate_length(:evidence_href, max: 2_048)
    |> validate_length(:evidence_etag, max: 512)
    |> validate_aligned_hour(:hour_at)
    |> validate_source_matches_manual()
  end

  defp validate_aligned_hour(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      if is_integer(value) and rem(value, 3600) == 0,
        do: [],
        else: [{field, "must be an aligned UTC epoch-second hour"}]
    end)
  end

  defp validate_source_matches_manual(changeset) do
    source = get_field(changeset, :source)
    manual = get_field(changeset, :manual)

    if source == "manual" == (manual == true) do
      changeset
    else
      add_error(changeset, :manual, "must be true exactly when source is manual")
    end
  end
end
