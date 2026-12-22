defmodule Mcp.Environment.LocationAdapters do
  @moduledoc """
  Registry and dispatcher for provider-specific location payload adapters.

  Adapters only detect and normalize provider formats. The Environment context
  owns validation, persistence, place materialization, and timeline precedence.
  """

  alias Mcp.Environment.LocationAdapters.OwnTracks

  @default_adapters [OwnTracks]

  @doc false
  def detect(payload) do
    case Enum.find(adapters(), & &1.matches?(payload)) do
      nil -> :unknown
      adapter -> adapter.format()
    end
  end

  @doc false
  def normalize(format, payload, opts) when is_list(opts) do
    case Enum.find(adapters(), &(&1.format() == format)) do
      nil -> {:error, :unsupported_location_format}
      adapter -> adapter.normalize(payload, opts)
    end
  end

  def normalize(_format, _payload, _opts), do: {:error, :invalid_payload}

  defp adapters do
    :mcp
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:adapters, @default_adapters)
    |> validate_adapters!()
  end

  defp validate_adapters!(adapters) when is_list(adapters) do
    adapters
    |> Enum.map(&validate_adapter!/1)
    |> then(fn modules ->
      formats = Enum.map(modules, & &1.format())

      if Enum.uniq(formats) == formats do
        modules
      else
        raise ArgumentError, "duplicate location adapter formats configured"
      end
    end)
  end

  defp validate_adapters!(_adapters),
    do: raise(ArgumentError, "location adapters must be configured as a list of modules")

  defp validate_adapter!(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         true <- function_exported?(module, :format, 0),
         true <- function_exported?(module, :matches?, 1),
         true <- function_exported?(module, :normalize, 2),
         format when is_atom(format) <- module.format() do
      module
    else
      _ -> raise ArgumentError, "invalid location adapter configured: #{inspect(module)}"
    end
  end

  defp validate_adapter!(module),
    do: raise(ArgumentError, "invalid location adapter configured: #{inspect(module)}")
end
