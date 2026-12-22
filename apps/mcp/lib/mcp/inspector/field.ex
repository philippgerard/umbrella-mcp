defmodule Mcp.Inspector.Field do
  @moduledoc "A single explicitly exposed Inspector field."

  @enforce_keys [:name, :label, :type]
  defstruct [
    :name,
    :label,
    :type,
    :interpretation,
    :mask,
    preview?: false,
    lazy?: false,
    filter_ops: [],
    sortable?: false
  ]

  @type filter_op :: :contains | :exact | :gte | :lte
  @type value_type :: :integer | :float | :text | :boolean | :json | :timestamp | :date

  @type t :: %__MODULE__{
          name: atom(),
          label: String.t(),
          type: value_type(),
          interpretation: atom() | nil,
          mask: atom() | nil,
          preview?: boolean(),
          lazy?: boolean(),
          filter_ops: [filter_op()],
          sortable?: boolean()
        }
end
