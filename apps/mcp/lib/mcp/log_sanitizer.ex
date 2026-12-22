defmodule Mcp.LogSanitizer do
  @moduledoc false

  @filter_id :mcp_sensitive_transport_details
  @transport_details_prefix "MCP transport details:"

  @doc false
  def install! do
    case :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, nil}) do
      :ok ->
        :ok

      {:error, {:already_exist, @filter_id}} ->
        :ok

      {:error, {:already_exists, @filter_id}} ->
        :ok

      {:error, reason} ->
        raise "could not install the sensitive-log filter: #{inspect(reason)}"
    end
  end

  @doc false
  def filter(%{msg: message} = event, _config) do
    case sanitized_transport_details(message) do
      nil ->
        event

      safe_message ->
        event
        |> Map.put(:msg, {:string, safe_message})
        |> Map.put(:meta, safe_metadata(Map.get(event, :meta)))
    end
  end

  def filter(event, _config), do: event

  defp sanitized_transport_details({:string, message}), do: sanitize_rendered(message)

  defp sanitized_transport_details({format, args}) when is_list(args) do
    format
    |> safe_format(args)
    |> sanitize_rendered()
  end

  defp sanitized_transport_details(message), do: sanitize_rendered(message)

  defp safe_format(format, args) do
    :io_lib.format(format, args)
  rescue
    _ -> ""
  end

  defp sanitize_rendered(message) do
    rendered = IO.iodata_to_binary(message)

    if String.contains?(rendered, @transport_details_prefix) do
      "#{@transport_details_prefix} #{failure_category(rendered)}; request context redacted"
    end
  rescue
    _ -> nil
  end

  defp failure_category(rendered) do
    downcased = String.downcase(rendered)

    cond do
      String.contains?(downcased, "timeout") -> "session call timed out"
      String.contains?(downcased, "noproc") -> "session process unavailable"
      String.contains?(downcased, "shutdown") -> "session closed"
      true -> "session call failed"
    end
  end

  defp safe_metadata(metadata) when is_map(metadata) do
    metadata
    |> Enum.reduce(%{}, fn
      {:time, value}, safe when is_integer(value) -> Map.put(safe, :time, value)
      {:gl, value}, safe when is_pid(value) -> Map.put(safe, :gl, value)
      {:pid, value}, safe when is_pid(value) -> Map.put(safe, :pid, value)
      _, safe -> safe
    end)
  end

  defp safe_metadata(_metadata), do: %{}
end
