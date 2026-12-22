defmodule Mcp.Inspector.Relation do
  @moduledoc "A catalog-declared relation between two exposed collections."

  @enforce_keys [:field, :target_context, :target_collection, :target_field]
  defstruct [:field, :target_context, :target_collection, :target_field, many?: false]

  @type t :: %__MODULE__{
          field: atom(),
          target_context: atom(),
          target_collection: atom(),
          target_field: atom(),
          many?: boolean()
        }
end
