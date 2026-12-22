defmodule Mcp.Caldav.Xml do
  @moduledoc """
  Bounded SAX parser for WebDAV/CalDAV `multistatus` responses.

  Namespace prefixes vary across providers, so the shared DAV extractor matches
  local names and returns only the fields the CalDAV context consumes.
  """

  alias Mcp.Dav.Xml, as: DavXml

  @doc "Parse a multistatus XML string into a list of response maps."
  def parse_multistatus(xml),
    do: parse_multistatus(xml, Mcp.Caldav.max_response_bytes())

  @doc false
  def parse_multistatus(xml, max_bytes) when is_binary(xml) do
    case parse(xml, max_bytes) do
      {:ok, responses} -> responses
      {:error, _reason} -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Parse only a genuine DAV multistatus document and retain rejection details.
  """
  def parse_multistatus_strict(xml),
    do: parse_multistatus_strict(xml, Mcp.Caldav.max_response_bytes())

  @doc false
  def parse_multistatus_strict(xml, max_bytes) do
    case parse_multistatus_classified(xml, max_bytes) do
      {:range_limit, message} -> {:error, message}
      result -> result
    end
  end

  @doc false
  def parse_multistatus_classified(xml, max_bytes) when is_binary(xml) do
    case parse(xml, max_bytes) do
      {:ok, responses} ->
        {:ok, responses}

      {:error, {kind, _} = reason}
      when kind in [:too_large, :too_many_nodes, :text_too_large, :resource_limit, :timeout] ->
        {:range_limit, DavXml.error_message(reason)}

      {:error, reason} ->
        {:error, DavXml.error_message(reason)}
    end
  rescue
    error -> {:error, "WebDAV multistatus XML is invalid: #{Exception.message(error)}"}
  catch
    kind, reason -> {:error, "WebDAV multistatus XML is invalid: #{kind}: #{inspect(reason)}"}
  end

  def parse_multistatus_classified(_xml, _max_bytes), do: {:error, "WebDAV response must be text"}

  @doc false
  def match_limit_error?(xml) when is_binary(xml),
    do: parse(xml, Mcp.Caldav.max_response_bytes(), :dav_error) == {:ok, true}

  def match_limit_error?(_xml), do: false

  defp parse(xml, max_bytes, kind \\ :caldav) do
    DavXml.parse_multistatus(xml, max_bytes, kind,
      max_text_bytes: Mcp.Caldav.max_xml_text_bytes(),
      max_heap_words: Mcp.Caldav.max_xml_heap_words(),
      parse_timeout_ms: Mcp.Caldav.xml_parse_timeout_ms()
    )
  end
end
