defmodule Mcp.Inspector.Page do
  @moduledoc "A fixed-size, keyset-paginated Inspector result page."

  alias Mcp.Inspector.{Collection, Row}

  @enforce_keys [:collection, :rows, :sort, :direction]
  defstruct [:collection, :rows, :next_cursor, :sort, :direction]

  @type t :: %__MODULE__{
          collection: Collection.t(),
          rows: [Row.t()],
          next_cursor: String.t() | nil,
          sort: atom(),
          direction: :asc | :desc
        }
end
