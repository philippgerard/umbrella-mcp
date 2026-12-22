defmodule Mcp.Inspector.Asset do
  @moduledoc "A logical, owner-visible file referenced by an Inspector domain row."

  @enforce_keys [
    :kind,
    :id,
    :context,
    :record_id,
    :title,
    :filename,
    :content_type,
    :byte_size,
    :sha256,
    :storage,
    :state
  ]
  defstruct @enforce_keys ++ [:date, :detail, :disposition]

  @type state :: :unverified | :present | :verified | :missing | :mismatch | :unavailable

  @type t :: %__MODULE__{
          kind: :document | :food_photo,
          id: String.t(),
          context: String.t(),
          record_id: integer(),
          title: String.t(),
          filename: String.t(),
          content_type: String.t(),
          byte_size: non_neg_integer() | nil,
          sha256: String.t() | nil,
          storage: :encrypted | :local | :archived,
          state: state(),
          date: String.t() | integer() | nil,
          detail: String.t() | nil,
          disposition: :inline | :attachment
        }
end
