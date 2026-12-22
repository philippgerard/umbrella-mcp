defmodule Mcp.Food.S3Finch do
  @moduledoc """
  ExAws HTTP client backed by the umbrella's existing Finch pool (`Mcp.Finch`), so
  the food-photo S3 archiver doesn't pull `hackney` (ex_aws's default) just for a
  PUT + HEAD. Implements the `ExAws.Request.HttpClient` behaviour. Byte-bounded
  Inspector GETs use `Mcp.Food.S3PrivateHTTP` because Finch's request telemetry
  includes both signed request metadata and the streaming accumulator.
  """
  @behaviour ExAws.Request.HttpClient

  @finch_options [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy]

  @impl true
  def request(method, url, body, headers, http_opts) do
    http_opts = if is_list(http_opts), do: http_opts, else: []
    max_response_bytes = Keyword.get(http_opts, :max_response_bytes)
    finch_options = finch_options(http_opts)
    request = Finch.build(method, url, headers, body)

    if is_integer(max_response_bytes) and max_response_bytes > 0 do
      private_request(method, url, body, headers, http_opts)
    else
      regular_request(request, finch_options)
    end
  end

  defp private_request(method, url, body, headers, http_opts) do
    case Mcp.Food.S3PrivateHTTP.request(method, url, body, headers, http_opts) do
      {:error, _reason} = error ->
        if is_reference(Keyword.get(http_opts, :private_response_ref)) do
          # ExAws logs its sanitized URL (including the S3 object key) whenever
          # an HTTP client returns `{:error, ...}`. Present private transport
          # failures as a content-free terminal 5xx response instead; ExAws's
          # single-attempt error path then emits neither the URL nor a body.
          {:ok, %{status_code: 599, headers: [], body: ""}}
        else
          error
        end

      result ->
        result
    end
  end

  defp regular_request(request, options) do
    case Finch.request(request, Mcp.Finch, options) do
      {:ok, %Finch.Response{status: status, headers: resp_headers, body: resp_body}} ->
        {:ok, %{status_code: status, headers: resp_headers, body: resp_body}}

      {:error, reason} ->
        {:error, %{reason: reason}}
    end
  end

  defp finch_options(http_opts) do
    http_opts
    |> Keyword.take(@finch_options)
    |> Keyword.put_new(:receive_timeout, 30_000)
  end
end
