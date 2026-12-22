defmodule Mcp.Dav.ResponseTooLargeError do
  @moduledoc false
  defexception [:max_bytes]

  @impl Exception
  def message(%__MODULE__{max_bytes: max_bytes}),
    do: "DAV response exceeds the configured #{max_bytes}-byte limit"
end
