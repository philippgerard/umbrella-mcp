defmodule Mcp.Persona.EpisodeChapter do
  @moduledoc """
  A persisted multi-day Persona episode plan for one deterministic chapter.

  Rows also represent chapters without an episode so later catalog deployments
  cannot retroactively change an already observed chapter.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "persona_episode_chapters" do
    field(:agent_id, :string)
    field(:chapter_index, :integer)
    field(:episode_code, :string)
    field(:starts_on, :string)
    field(:ends_on, :string)
    field(:seed, :string)
    field(:generator_version, :string)
    field(:catalog_version, :string)
    field(:definition_json, :string)
    field(:stages_json, :string)
    field(:inserted_at, :integer)
  end

  @required_fields ~w(agent_id chapter_index seed generator_version catalog_version definition_json stages_json inserted_at)a
  @optional_fields ~w(episode_code starts_on ends_on)a

  def changeset(chapter, attrs) do
    chapter
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_length(:agent_id, min: 1, max: 64)
    |> validate_length(:episode_code, min: 1, max: 100)
    |> validate_length(:generator_version, min: 1, max: 100)
    |> validate_length(:catalog_version, min: 1, max: 100)
    |> validate_episode_window()
    |> unique_constraint([:agent_id, :chapter_index],
      name: :persona_episode_chapters_agent_id_chapter_index_index
    )
    |> foreign_key_constraint(:agent_id)
  end

  defp validate_episode_window(changeset) do
    episode_code = get_field(changeset, :episode_code)
    starts_on = get_field(changeset, :starts_on)
    ends_on = get_field(changeset, :ends_on)

    case {episode_code, starts_on, ends_on} do
      {nil, nil, nil} ->
        changeset

      {code, start_value, end_value}
      when is_binary(code) and is_binary(start_value) and is_binary(end_value) ->
        validate_episode_dates(changeset, start_value, end_value)

      _ ->
        add_error(
          changeset,
          :episode_code,
          "episode_code, starts_on, and ends_on must either all be present or all be absent"
        )
    end
  end

  defp validate_episode_dates(changeset, starts_on, ends_on) do
    with {:ok, start_date} <- Date.from_iso8601(starts_on),
         {:ok, end_date} <- Date.from_iso8601(ends_on),
         true <- Date.compare(end_date, start_date) in [:eq, :gt] do
      changeset
    else
      _ -> add_error(changeset, :ends_on, "must be an ISO date on or after starts_on")
    end
  end
end
