defmodule Mcp.Contacts.Xml do
  @moduledoc """
  Bounded SAX parser for WebDAV/CardDAV `multistatus` responses.

  Namespace prefixes vary across providers, so the shared DAV extractor matches
  local names and returns only the fields the Contacts context consumes.
  """

  alias Mcp.Dav.Xml, as: DavXml

  @doc "Parse a multistatus XML string into a list of response maps."
  def parse_multistatus(xml),
    do: parse_multistatus(xml, Mcp.Contacts.max_response_bytes())

  @doc false
  def parse_multistatus(xml, max_bytes) when is_binary(xml) do
    case parse_multistatus_strict(xml, max_bytes) do
      {:ok, responses} -> responses
      {:error, _reason} -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Parse a genuine DAV multistatus document and retain rejection details.
  """
  def parse_multistatus_strict(xml),
    do: parse_multistatus_strict(xml, Mcp.Contacts.max_response_bytes())

  @doc false
  def parse_multistatus_strict(xml, max_bytes) when is_binary(xml) do
    case parse(xml, max_bytes) do
      {:ok, responses} -> {:ok, responses}
      {:error, reason} -> {:error, DavXml.error_message(reason)}
    end
  rescue
    error -> {:error, "WebDAV multistatus XML is invalid: #{Exception.message(error)}"}
  catch
    kind, reason -> {:error, "WebDAV multistatus XML is invalid: #{kind}: #{inspect(reason)}"}
  end

  def parse_multistatus_strict(_xml, _max_bytes), do: {:error, "WebDAV response must be text"}

  defp parse(xml, max_bytes) do
    DavXml.parse_multistatus(xml, max_bytes, :carddav,
      max_text_bytes: Mcp.Contacts.max_xml_text_bytes(),
      max_heap_words: Mcp.Contacts.max_xml_heap_words(),
      parse_timeout_ms: Mcp.Contacts.xml_parse_timeout_ms()
    )
  end
end
