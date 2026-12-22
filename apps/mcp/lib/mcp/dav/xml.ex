defmodule Mcp.Dav.Xml do
  @moduledoc """
  Shared safety boundary and SAX extractor for DAV multistatus XML.

  The parser accepts UTF-8 only, refuses DTD/entity declarations, and extracts
  only the bounded fields used by the CalDAV and CardDAV contexts. It never
  builds or returns an xmerl tree. SAX itself expands one contiguous text run
  into a character list, so parsing runs in an unlinked monitored process with
  an explicit BEAM heap ceiling in addition to byte, depth, event, and text
  limits.
  """

  @default_max_depth 128
  @default_max_nodes 50_000
  @default_max_text_bytes 256 * 1024
  @default_max_heap_words 4_000_000
  @default_parse_timeout_ms 5_000
  @xml_declaration_prefix_bytes 1_024

  @forbidden_sax_events [
    :startDTD,
    :startEntity,
    :elementDecl,
    :attributeDecl,
    :internalEntityDecl,
    :externalEntityDecl,
    :unparsedEntityDecl,
    :notationDecl
  ]

  @doc false
  def parse_multistatus(xml, max_bytes, kind, opts \\ [])

  def parse_multistatus(xml, max_bytes, kind, opts)
      when is_binary(xml) and is_integer(max_bytes) and max_bytes > 0 and
             kind in [:caldav, :carddav, :dav_error] and is_list(opts) do
    if Keyword.keyword?(opts),
      do: parse_with_options(xml, max_bytes, kind, opts),
      else: {:error, :invalid_input}
  end

  def parse_multistatus(_xml, _max_bytes, _kind, _opts), do: {:error, :invalid_input}

  defp parse_with_options(xml, max_bytes, kind, opts) do
    limits = %{
      max_depth: Keyword.get(opts, :max_depth, @default_max_depth),
      max_nodes: Keyword.get(opts, :max_nodes, @default_max_nodes),
      max_text_bytes: Keyword.get(opts, :max_text_bytes, @default_max_text_bytes),
      max_heap_words: Keyword.get(opts, :max_heap_words, @default_max_heap_words),
      parse_timeout_ms: Keyword.get(opts, :parse_timeout_ms, @default_parse_timeout_ms)
    }

    cond do
      not valid_limits?(limits) ->
        {:error, :invalid_input}

      not valid_before_scan?(opts[:before_scan]) ->
        {:error, :invalid_input}

      byte_size(xml) > max_bytes ->
        {:error, {:too_large, max_bytes}}

      not safe_utf8?(xml) ->
        {:error, :unsupported_encoding}

      forbidden_declaration?(xml) ->
        {:error, :forbidden_declaration}

      true ->
        scan_in_bounded_worker(xml, kind, limits, opts[:before_scan])
    end
  end

  @doc false
  def error_message({:too_large, max_bytes}),
    do: "WebDAV response exceeds the #{max_bytes}-byte limit"

  def error_message(:unsupported_encoding), do: "WebDAV XML must be valid UTF-8"

  def error_message(:forbidden_declaration),
    do: "WebDAV response contains a forbidden DTD or entity declaration"

  def error_message({:too_deep, max_depth}),
    do: "WebDAV XML nesting exceeds #{max_depth} elements"

  def error_message({:too_many_nodes, max_nodes}),
    do: "WebDAV XML exceeds the #{max_nodes}-node complexity limit"

  def error_message({:text_too_large, max_text_bytes}),
    do: "WebDAV XML contains a text or attribute value larger than #{max_text_bytes} bytes"

  def error_message({:resource_limit, max_heap_words}),
    do: "WebDAV XML parsing exceeded the #{max_heap_words}-word memory limit"

  def error_message({:timeout, timeout_ms}),
    do: "WebDAV XML parsing exceeded the #{timeout_ms}-millisecond time limit"

  def error_message(:not_multistatus), do: "WebDAV response root is not DAV multistatus"
  def error_message({:invalid, message}), do: "WebDAV multistatus XML is invalid: #{message}"
  def error_message(:invalid_input), do: "WebDAV response must be text"

  defp valid_limits?(limits) do
    Enum.all?(limits, fn {_key, value} -> is_integer(value) and value > 0 end)
  end

  defp valid_before_scan?(nil), do: true
  defp valid_before_scan?(before_scan), do: is_function(before_scan, 0)

  # This validation scans the existing binary; it never converts the response
  # to a character list. NUL is not legal in XML 1.0 and also rejects BOM-less
  # UTF-16/32 encodings before xmerl can auto-detect them.
  defp safe_utf8?(xml) do
    String.valid?(xml) and :binary.match(xml, <<0>>) == :nomatch and utf8_declaration?(xml)
  end

  defp utf8_declaration?(xml) do
    prefix_size = min(byte_size(xml), @xml_declaration_prefix_bytes)
    prefix = binary_part(xml, 0, prefix_size)

    case Regex.run(~r/\A(?:\xEF\xBB\xBF)?<\?xml\s+[^?]*\?>/i, prefix) do
      [declaration] ->
        case Regex.run(~r/\bencoding\s*=\s*(['"])([^'"]+)\1/i, declaration) do
          nil -> true
          [_, _, encoding] -> String.downcase(encoding) in ["utf-8", "us-ascii"]
        end

      nil ->
        not starts_with_xml_declaration?(prefix)
    end
  end

  defp starts_with_xml_declaration?(prefix),
    do: Regex.match?(~r/\A(?:\xEF\xBB\xBF)?<\?xml\b/i, prefix)

  # The preflight gives callers a stable error and avoids entering xmerl for
  # ordinary UTF-8 declarations. The SAX callback independently rejects every
  # DTD/entity event, and external entity loading is disabled in parser options.
  defp forbidden_declaration?(xml), do: Regex.match?(~r/<!doctype|<!entity/i, xml)

  defp scan_in_bounded_worker(xml, kind, limits, before_scan) do
    parent = self()
    token = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          if before_scan, do: before_scan.()
          send(parent, {token, scan(xml, kind, limits)})
        end,
        [
          :monitor,
          {:max_heap_size, %{size: limits.max_heap_words, kill: true, error_logger: false}}
        ]
      )

    receive do
      {^token, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        {:error, {:resource_limit, limits.max_heap_words}}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:invalid, "parser worker exited: #{sax_reason(reason)}"}}
    after
      limits.parse_timeout_ms ->
        stop_worker(pid, monitor, token)
        {:error, {:timeout, limits.parse_timeout_ms}}
    end
  end

  defp stop_worker(pid, monitor, token) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      {^token, _late_result} -> await_worker_down(pid, monitor)
    after
      1_000 -> :ok
    end

    Process.demonitor(monitor, [:flush])

    receive do
      {^token, _late_result} -> :ok
    after
      0 -> :ok
    end
  end

  defp await_worker_down(pid, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end

  defp scan(xml, kind, limits) do
    state = %{
      kind: kind,
      depth: 0,
      nodes: 0,
      root: nil,
      stack: [],
      response: nil,
      response_depth: nil,
      seen_targets: MapSet.new(),
      captures: [],
      responses: [],
      match_limit?: false,
      max_depth: limits.max_depth,
      max_nodes: limits.max_nodes,
      max_text_bytes: limits.max_text_bytes
    }

    options = [
      {:event_fun, &sax_event/3},
      {:event_state, state},
      :skip_external_dtd,
      :disallow_entities,
      {:external_entities, :none},
      # skip_external_dtd sets this false internally; override it afterwards so
      # malformed undeclared references never survive as literal text.
      {:fail_undeclared_ref, true},
      {:encoding, :utf8}
    ]

    case :xmerl_sax_parser.stream(xml, options) do
      {:ok, %{kind: :dav_error, root: "error", depth: 0} = parsed, rest} ->
        {:ok, empty_rest?(rest) and parsed.match_limit?}

      {:ok, %{root: "multistatus", depth: 0} = parsed, rest} ->
        if empty_rest?(rest),
          do: {:ok, Enum.reverse(parsed.responses)},
          else: {:error, {:invalid, "trailing content after document"}}

      {:ok, _parsed, _rest} ->
        {:error, :not_multistatus}

      {:dav_xml_too_deep, _location, max_depth, _end_tags, _state} ->
        {:error, {:too_deep, max_depth}}

      {:dav_xml_too_many_nodes, _location, max_nodes, _end_tags, _state} ->
        {:error, {:too_many_nodes, max_nodes}}

      {:dav_xml_text_too_large, _location, max_text_bytes, _end_tags, _state} ->
        {:error, {:text_too_large, max_text_bytes}}

      {:dav_xml_forbidden_declaration, _location, _reason, _end_tags, _state} ->
        {:error, :forbidden_declaration}

      {:dav_xml_invalid, _location, reason, _end_tags, _state} ->
        {:error, {:invalid, sax_reason(reason)}}

      {:fatal_error, _location, reason, _end_tags, _state} ->
        {:error, {:invalid, sax_reason(reason)}}

      _other ->
        {:error, {:invalid, "unexpected parser result"}}
    end
  rescue
    error -> {:error, {:invalid, Exception.message(error)}}
  catch
    kind, reason -> {:error, {:invalid, "#{kind}: #{sax_reason(reason)}"}}
  end

  defp sax_event(
         {:startElement, uri, local_name, _qualified_name, attributes},
         _location,
         state
       ) do
    local_name = to_string(local_name)
    state = increment_nodes(state, 1 + length(attributes))
    depth = state.depth + 1

    if depth > state.max_depth, do: throw({:dav_xml_too_deep, state.max_depth})

    Enum.each(attributes, fn {_uri, _prefix, _local, value} ->
      enforce_event_bytes(value, state.max_text_bytes)
    end)

    ancestors = state.stack

    state =
      state
      |> Map.put(:depth, depth)
      |> Map.put(:root, state.root || local_name)
      |> Map.put(:stack, [{uri, local_name} | ancestors])
      |> maybe_start_response(local_name, depth)
      |> maybe_collect_structural_field(local_name, ancestors, attributes)
      |> maybe_start_capture(local_name, ancestors, depth)

    state
  end

  defp sax_event(
         {:endElement, _uri, local_name, _qualified_name},
         _location,
         state
       ) do
    local_name = to_string(local_name)
    depth = state.depth

    state
    |> close_captures(depth)
    |> maybe_finish_response(local_name, depth)
    |> Map.put(:depth, depth - 1)
    |> Map.put(:stack, tl_or_empty(state.stack))
  end

  defp sax_event({:characters, characters}, _location, state),
    do: consume_characters(characters, state)

  defp sax_event({:ignorableWhitespace, characters}, _location, state),
    do: consume_characters(characters, state)

  defp sax_event({:comment, characters}, _location, state) do
    state = increment_nodes(state, 1)
    enforce_event_bytes(characters, state.max_text_bytes)
    state
  end

  defp sax_event({:processingInstruction, target, data}, _location, state) do
    state = increment_nodes(state, 1)
    enforce_event_bytes(target, state.max_text_bytes)
    enforce_event_bytes(data, state.max_text_bytes)
    state
  end

  defp sax_event({:startPrefixMapping, prefix, uri}, _location, state) do
    state = increment_nodes(state, 1)
    enforce_event_bytes(prefix, state.max_text_bytes)
    enforce_event_bytes(uri, state.max_text_bytes)
    state
  end

  defp sax_event(event, _location, _state)
       when is_tuple(event) and elem(event, 0) in @forbidden_sax_events,
       do: throw({:dav_xml_forbidden_declaration, :forbidden})

  defp sax_event(_event, _location, state), do: state

  defp consume_characters([], state), do: state

  defp consume_characters(characters, state) do
    state = increment_nodes(state, 1)
    binary = :unicode.characters_to_binary(characters)

    if byte_size(binary) > state.max_text_bytes,
      do: throw({:dav_xml_text_too_large, state.max_text_bytes})

    if state.captures == [] do
      state
    else
      captures =
        Enum.map(state.captures, fn capture ->
          bytes = capture.bytes + byte_size(binary)

          if bytes > state.max_text_bytes,
            do: throw({:dav_xml_text_too_large, state.max_text_bytes})

          %{capture | bytes: bytes, chunks: [binary | capture.chunks]}
        end)

      %{state | captures: captures}
    end
  end

  defp enforce_event_bytes(characters, max_text_bytes) do
    if characters |> :unicode.characters_to_binary() |> byte_size() > max_text_bytes,
      do: throw({:dav_xml_text_too_large, max_text_bytes})
  end

  defp increment_nodes(state, count) do
    nodes = state.nodes + count

    if nodes > state.max_nodes, do: throw({:dav_xml_too_many_nodes, state.max_nodes})

    %{state | nodes: nodes}
  end

  defp maybe_start_response(%{kind: :dav_error} = state, _local_name, _depth), do: state

  defp maybe_start_response(%{response: nil} = state, "response", depth),
    do: %{
      state
      | response: empty_response(state.kind),
        response_depth: depth,
        seen_targets: MapSet.new()
    }

  defp maybe_start_response(%{response: response}, "response", _depth)
       when not is_nil(response),
       do: throw({:dav_xml_invalid, "nested DAV response element"})

  defp maybe_start_response(state, _local_name, _depth), do: state

  defp maybe_finish_response(
         %{response: response, response_depth: depth} = state,
         "response",
         depth
       )
       when not is_nil(response) do
    response = Map.update!(response, :resourcetype, &Enum.reverse/1)

    response =
      if Map.has_key?(response, :home_hrefs),
        do: Map.update!(response, :home_hrefs, &Enum.reverse/1),
        else: response

    response =
      if Map.has_key?(response, :components),
        do: Map.update!(response, :components, &Enum.reverse/1),
        else: response

    %{
      state
      | response: nil,
        response_depth: nil,
        seen_targets: MapSet.new(),
        responses: [response | state.responses],
        captures: []
    }
  end

  defp maybe_finish_response(state, _local_name, _depth), do: state

  # RFC 4791 §7.8: the DAV postcondition must be an actual child of the
  # DAV:error element, never text, a foreign namespace, or a calendar property.
  defp maybe_collect_structural_field(
         %{stack: [{~c"DAV:", "number-of-matches-within-limits"} | _]} = state,
         "number-of-matches-within-limits",
         ancestors,
         _attributes
       ) do
    case {state.kind, ancestors} do
      {:dav_error, [{~c"DAV:", "error"}]} ->
        %{state | match_limit?: true}

      {:caldav, [{~c"DAV:", "error"}, {~c"DAV:", "response"}, {~c"DAV:", "multistatus"}]} ->
        %{state | response: Map.put(state.response, :match_limit?, true)}

      _ ->
        state
    end
  end

  defp maybe_collect_structural_field(%{response: nil} = state, _local, _ancestors, _attrs),
    do: state

  defp maybe_collect_structural_field(
         state,
         local_name,
         [{_uri, "resourcetype"} | _],
         _attributes
       ) do
    update_response_list(state, :resourcetype, local_name)
  end

  defp maybe_collect_structural_field(
         %{kind: :caldav} = state,
         "comp",
         _ancestors,
         attributes
       ) do
    case attribute_value(attributes, "name") do
      nil -> state
      component -> update_response_list(state, :components, component)
    end
  end

  defp maybe_collect_structural_field(state, _local_name, _ancestors, _attributes), do: state

  defp update_response_list(state, key, value) do
    response = Map.update!(state.response, key, &[value | &1])
    %{state | response: response}
  end

  defp maybe_start_capture(%{response: nil} = state, _local_name, _ancestors, _depth),
    do: state

  defp maybe_start_capture(state, local_name, ancestors, depth) do
    targets =
      state
      |> capture_targets(local_name, ancestors)
      |> Enum.reject(&(not repeatable_target?(&1) and MapSet.member?(state.seen_targets, &1)))

    if targets == [] do
      state
    else
      capture = %{depth: depth, targets: targets, chunks: [], bytes: 0}

      %{
        state
        | captures: [capture | state.captures],
          seen_targets:
            Enum.reduce(targets, state.seen_targets, fn target, seen ->
              if repeatable_target?(target), do: seen, else: MapSet.put(seen, target)
            end)
      }
    end
  end

  defp capture_targets(%{kind: :carddav}, "href", ancestors) do
    [:href]
    |> maybe_add_target(immediate_parent?(ancestors, "current-user-principal"), :principal_href)
    |> maybe_add_target(home_container?(ancestors), :home_href)
    |> maybe_add_target(home_container?(ancestors), :home_hrefs)
  end

  defp capture_targets(_state, "href", ancestors) do
    [:href]
    |> maybe_add_target(immediate_parent?(ancestors, "current-user-principal"), :principal_href)
    |> maybe_add_target(home_container?(ancestors), :home_href)
  end

  defp capture_targets(_state, "getetag", _ancestors), do: [:etag]
  defp capture_targets(_state, "displayname", _ancestors), do: [:displayname]
  defp capture_targets(%{kind: :caldav}, "calendar-data", _ancestors), do: [:calendar_data]
  defp capture_targets(%{kind: :carddav}, "address-data", _ancestors), do: [:address_data]
  defp capture_targets(%{kind: :caldav}, "calendar-color", _ancestors), do: [:color]
  defp capture_targets(_state, _local_name, _ancestors), do: []

  defp maybe_add_target(targets, true, target), do: [target | targets]
  defp maybe_add_target(targets, false, _target), do: targets

  defp home_container?([{_uri, parent} | _]),
    do: parent in ["calendar-home-set", "addressbook-home-set"]

  defp home_container?([]), do: false

  defp immediate_parent?([{_uri, parent} | _], wanted), do: parent == wanted
  defp immediate_parent?([], _wanted), do: false

  defp close_captures(state, depth) do
    {closing, open} = Enum.split_with(state.captures, &(&1.depth == depth))

    response =
      Enum.reduce(closing, state.response, fn capture, response ->
        value =
          capture.chunks
          |> Enum.reverse()
          |> IO.iodata_to_binary()
          |> String.trim()
          |> nilify()

        Enum.reduce(capture.targets, response, fn target, response ->
          cond do
            repeatable_target?(target) -> Map.update!(response, target, &[value | &1])
            Map.get(response, target) == nil -> Map.put(response, target, value)
            true -> response
          end
        end)
      end)

    %{state | response: response, captures: open}
  end

  defp attribute_value(attributes, wanted) do
    Enum.find_value(attributes, fn {uri, prefix, local_name, value} ->
      if uri == [] and prefix == [] and to_string(local_name) == wanted,
        do: to_string(value)
    end)
  end

  defp empty_response(:caldav) do
    %{
      href: nil,
      etag: nil,
      calendar_data: nil,
      displayname: nil,
      color: nil,
      resourcetype: [],
      components: [],
      home_href: nil,
      principal_href: nil
    }
  end

  defp empty_response(:carddav) do
    %{
      href: nil,
      etag: nil,
      address_data: nil,
      displayname: nil,
      resourcetype: [],
      home_href: nil,
      home_hrefs: [],
      principal_href: nil
    }
  end

  defp repeatable_target?(:home_hrefs), do: true
  defp repeatable_target?(_target), do: false

  defp empty_rest?(rest) when is_binary(rest), do: String.trim(rest) == ""
  defp empty_rest?(rest) when is_list(rest), do: rest |> to_string() |> String.trim() == ""
  defp empty_rest?(_rest), do: false

  defp sax_reason(reason) when is_binary(reason), do: String.slice(reason, 0, 300)

  defp sax_reason(reason) when is_list(reason) do
    reason
    |> Enum.take(300)
    |> to_string()
  rescue
    _ -> "unprintable parser error"
  end

  defp sax_reason(reason),
    do: inspect(reason, limit: 20, printable_limit: 300, width: 100)

  defp tl_or_empty([_ | rest]), do: rest
  defp tl_or_empty([]), do: []

  defp nilify(""), do: nil
  defp nilify(value), do: value
end
