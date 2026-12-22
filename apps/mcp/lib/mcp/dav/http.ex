defmodule Mcp.Dav.Http do
  @moduledoc """
  Shared bounded Finch response collector for CalDAV and CardDAV.

  Finch's regular `request/3` buffers the complete body. DAV responses can carry
  many inline calendar or vCard records, so this collector stops the stream as
  soon as the declared or received body exceeds the caller's byte budget.
  """

  alias Mcp.Dav.ResponseTooLargeError

  @doc false
  def request(%Finch.Request{} = request, max_bytes, opts)
      when is_integer(max_bytes) and max_bytes > 0 and is_list(opts) do
    initial = %{status: nil, headers: [], body: [], size: 0, too_large?: false}

    result =
      Finch.stream_while(
        request,
        Mcp.Finch,
        initial,
        &stream_entry(&1, &2, max_bytes),
        opts
      )

    case result do
      {:ok, %{too_large?: true}} ->
        {:error, %ResponseTooLargeError{max_bytes: max_bytes}}

      {:ok, acc} ->
        {:ok,
         %Finch.Response{
           status: acc.status,
           headers: acc.headers,
           body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
         }}

      {:error, _error, %{too_large?: true}} ->
        {:error, %ResponseTooLargeError{max_bytes: max_bytes}}

      {:error, error, _acc} ->
        {:error, error}
    end
  end

  @doc false
  def stream_entry({:status, status}, acc, _max_bytes),
    do: {:cont, %{acc | status: status}}

  def stream_entry({:headers, headers}, acc, max_bytes) do
    acc = %{acc | headers: acc.headers ++ headers}

    if declared_too_large?(headers, max_bytes),
      do: {:halt, %{acc | too_large?: true}},
      else: {:cont, acc}
  end

  def stream_entry({:data, data}, acc, max_bytes) do
    size = acc.size + byte_size(data)

    if size > max_bytes do
      # Do not retain the chunk that crosses the ceiling. Halting also closes an
      # HTTP/1 connection, preventing the rest of the body from being buffered.
      {:halt, %{acc | size: size, too_large?: true}}
    else
      {:cont, %{acc | body: [data | acc.body], size: size}}
    end
  end

  def stream_entry({:trailers, _trailers}, acc, _max_bytes), do: {:cont, acc}

  defp declared_too_large?(headers, max_bytes) do
    Enum.any?(headers, fn {name, value} ->
      String.downcase(to_string(name)) == "content-length" and
        content_length_exceeds?(value, max_bytes)
    end)
  end

  # Avoid parsing an attacker-sized decimal into a bignum. Any valid
  # Content-Length longer than twenty digits is already far above our budgets.
  defp content_length_exceeds?(value, max_bytes) do
    value = value |> to_string() |> String.trim()

    cond do
      value == "" ->
        false

      byte_size(value) > 20 ->
        true

      true ->
        case Integer.parse(value) do
          {length, ""} when length >= 0 -> length > max_bytes
          _ -> false
        end
    end
  end
end
