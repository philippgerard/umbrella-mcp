defmodule Mcp.Inspector.Row do
  @moduledoc "One Inspector row, preserving stored values and separate interpretations."

  @enforce_keys [:id, :values]
  defstruct [:id, :values, interpretations: %{}]

  @type interpretation :: %{
          required(:encoding) => atom(),
          optional(:label) => String.t(),
          optional(:value) => String.t()
        }

  @type t :: %__MODULE__{
          id: String.t(),
          values: %{String.t() => term()},
          interpretations: %{String.t() => interpretation()}
        }
end
