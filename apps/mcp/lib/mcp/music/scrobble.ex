defmodule Mcp.Music.Scrobble do
  @moduledoc "A completed Last.fm scrobble retained in the local music archive."

  use Ecto.Schema

  schema "scrobbles" do
    field :source, :string
    field :event_fingerprint, :string
    field :occurrence, :integer
    field :scrobbled_at_uts, :integer
    field :scrobbled_at, :utc_datetime
    field :local_date, :date
    field :artist_name, :string
    field :artist_mbid, :string
    field :track_name, :string
    field :track_mbid, :string
    field :album_name, :string
    field :album_mbid, :string
    field :track_url, :string
    field :loved, :boolean
    field :raw_payload, :string
    field :created_at, :integer
    field :updated_at, :integer
  end
end
