defmodule Mcp.Scalable.HTTP do
  @moduledoc false

  @doc false
  def request(method, url, headers, body, opts)
      when method in [:post, :delete] and is_binary(url) and is_list(headers) and is_list(opts) do
    case Mcp.Finch.PrivateHTTP.request(method, url, headers, body, opts) do
      {:ok, %{body_too_large: true}} ->
        {:error, :response_too_large}

      {:ok, %{status: status, headers: response_headers, body: response_body}} ->
        {:ok, status, response_headers, response_body}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :request_failed}
  catch
    _, _ -> {:error, :request_failed}
  end

  def request(_method, _url, _headers, _body, _opts), do: {:error, :invalid_request}
end
