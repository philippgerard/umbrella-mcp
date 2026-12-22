defmodule Mcp.Cron.Actions do
  @moduledoc """
  Action registry — the security boundary (ported from the earlier TypeScript server's `actions.ts`).

  A scheduled job NEVER runs arbitrary code. It fires one of a fixed set of
  OPERATOR-configured actions (the `ACTIONS` env JSON → `:mcp, :cron_actions_json`).
  An agent picks *which* allowlisted action runs and supplies a *payload*; it can
  never define the command itself. The only placeholder is `{{payload}}`,
  substituted only when it is a WHOLE argv element (command) or into a JSON body
  leaf (webhook) — never shell-interpolated and never spliced into a larger argv
  string, so there is no injection surface. Command configs where `{{payload}}`
  is embedded inside a longer argv element are rejected at load.

  One action is BUILT IN rather than env-configured: `prompt` (type `agent`),
  present whenever the agent wake endpoint is configured (`:lethe_api_url` +
  `:lethe_api_token` — Console Settings or env). That endpoint is an optional
  external agent; "lethe" in the setting keys and env names is
  historical. The action POSTs the payload as a natural-language prompt to
  `<base>/wake` with a bearer token, and the agent runs one turn. The
  wake response is operational output only; owner-facing prompts must explicitly
  ask the agent to use its messaging tool. An env-configured action with the same
  name overrides the built-in, so the operator keeps the last word on what
  "prompt" does. Env JSON cannot declare type `agent` — the wake transport stays
  code-owned.
  """
  @command_timeout 300_000
  @webhook_timeout 15_000
  # Hard ceiling on an operator-supplied `timeoutMs`, and the reason it exists:
  # `Oban.Plugins.Lifeline` returns a job that has been `executing` longer than
  # its rescue window back to `available`. It cannot tell a dead node from a slow
  # one, so a job still legitimately running past that window would be started a
  # second time — running an external command or webhook twice. The invariant is
  # therefore `max action runtime < :health_projection rescue window`, and this
  # ceiling is what makes the left side finite; an unbounded `timeoutMs` would
  # leave it unprovable. Clamped rather than rejected so an existing
  # over-long configuration keeps booting instead of failing closed on deploy.
  @max_action_timeout 600_000
  # The agent's /wake is synchronous — it holds the request for the whole agent turn
  # (potentially minutes), so the wake timeout matches the command budget rather
  # than the 15s webhook default.
  @agent_timeout 300_000

  @doc "Parse + validate the configured actions (raises on invalid config = fail closed)."
  @spec validate!() :: :ok
  def validate! do
    _ = all()
    :ok
  end

  @doc """
  All available actions as string-keyed maps: the operator-configured list plus
  the built-in ones (env wins on a name collision — `run/2`/`has?/1` match the
  first entry). Raises if the JSON config is invalid.
  """
  @spec all() :: [map()]
  def all do
    configured = configured()
    taken = MapSet.new(configured, & &1["name"])
    configured ++ Enum.reject(builtin(), &MapSet.member?(taken, &1["name"]))
  end

  defp configured do
    case Application.get_env(:mcp, :cron_actions_json) do
      nil -> []
      "" -> []
      json when is_binary(json) -> parse!(json)
    end
  end

  defp builtin do
    if lethe_configured?() do
      [
        %{
          "name" => "prompt",
          "type" => "agent",
          "description" =>
            "Run the payload as a natural-language prompt through the configured external agent " <>
              "(one wake turn; owner delivery must be explicitly requested in the prompt)."
        }
      ]
    else
      []
    end
  end

  defp lethe_configured?, do: present?(lethe_url()) and present?(lethe_token())
  defp present?(v), do: is_binary(v) and String.trim(v) != ""
  defp lethe_url, do: Application.get_env(:mcp, :lethe_api_url)
  defp lethe_token, do: Application.get_env(:mcp, :lethe_api_token)

  defp parse!(json) do
    parsed =
      case Jason.decode(json) do
        {:ok, list} ->
          list

        {:error, e} ->
          raise ArgumentError, "ACTIONS env is not valid JSON: #{Exception.message(e)}"
      end

    unless is_list(parsed), do: raise(ArgumentError, "ACTIONS must be a JSON array")
    Enum.each(parsed, &validate_action!/1)
    parsed
  end

  defp validate_action!(%{"name" => name, "type" => type} = a)
       when is_binary(name) and type in ["command", "webhook"] do
    cond do
      type == "command" and not (is_list(a["command"]) and a["command"] != []) ->
        raise ArgumentError, "Command action \"#{name}\" needs a non-empty \"command\" argv array"

      type == "command" and embedded_placeholder?(a["command"]) ->
        raise ArgumentError,
              "Command action \"#{name}\" embeds {{payload}} inside a larger argv element; " <>
                "make {{payload}} its own argv token so the payload can never be spliced into a command string"

      type == "webhook" and not (is_binary(a["url"]) and a["url"] != "") ->
        raise ArgumentError, "Webhook action \"#{name}\" needs a \"url\""

      true ->
        :ok
    end
  end

  defp validate_action!(%{"name" => name}),
    do: raise(ArgumentError, "Action \"#{name}\" has invalid or missing type")

  defp validate_action!(_), do: raise(ArgumentError, "Each action needs a string \"name\"")

  # "{{payload}}" as a proper substring of an argv element (not the whole element).
  defp embedded_placeholder?(argv) do
    Enum.any?(argv, fn el ->
      is_binary(el) and String.contains?(el, "{{payload}}") and el != "{{payload}}"
    end)
  end

  def has?(name), do: Enum.any?(all(), &(&1["name"] == name))
  def names, do: Enum.map(all(), & &1["name"])

  @doc """
  Return the non-secret identity of the exact action implementation currently
  bound to `name`.

  The fingerprint hashes the complete operator-owned action specification (and
  the configured agent wake endpoint for the built-in agent action) without exposing
  command arguments, webhook URLs, headers, or credentials. Automation rules
  persist this binding so an `ACTIONS`/endpoint change cannot silently redirect
  standing authority granted to an existing rule.
  """
  def action_binding(name) when is_binary(name) do
    case Enum.find(all(), &(&1["name"] == name)) do
      nil ->
        {:error, "Unknown action: #{name}"}

      action ->
        material =
          action
          |> Map.drop(["description"])
          |> then(fn action_spec ->
            if action["type"] == "agent" do
              Map.put(action_spec, "endpoint", lethe_url())
            else
              action_spec
            end
          end)

        {:ok,
         %{
           "name" => name,
           "kind" => action["type"],
           "fingerprint" => fingerprint(material)
         }}
    end
  end

  def action_binding(_), do: {:error, "Unknown action"}

  @doc "True only when the current registry still resolves to the staged binding."
  def action_binding_matches?(%{
        "name" => name,
        "kind" => kind,
        "fingerprint" => fingerprint
      }) do
    case action_binding(name) do
      {:ok, %{"kind" => ^kind, "fingerprint" => ^fingerprint}} -> true
      _ -> false
    end
  end

  def action_binding_matches?(_), do: false

  @doc "Public view (name/type/description) for list_actions."
  def list do
    Enum.map(all(), fn a ->
      %{"name" => a["name"], "type" => a["type"], "description" => a["description"]}
    end)
  end

  @doc "Run an action by name with a payload. Returns {status, detail} where status is \"ok\"|\"error\"."
  @spec run(String.t(), String.t() | nil, keyword()) :: {String.t(), String.t()}
  def run(name, payload, metadata \\ []) do
    p = payload || ""

    case Enum.find(all(), &(&1["name"] == name)) do
      nil -> {"error", "Unknown action: #{name}"}
      %{"type" => "command"} = a -> run_command(a, p)
      %{"type" => "webhook"} = a -> run_webhook(a, p)
      %{"type" => "agent"} = a -> run_agent(a, p, metadata)
    end
  rescue
    e -> {"error", Exception.message(e)}
  end

  # ── command (no shell; {{payload}} substituted only as a whole argv element,
  # so a payload can never be spliced into e.g. a sh -c string) ─────────────────

  @doc false
  def max_action_timeout, do: @max_action_timeout

  defp bounded_timeout(configured, _default) when is_integer(configured) and configured > 0,
    do: min(configured, @max_action_timeout)

  defp bounded_timeout(_configured, default), do: min(default, @max_action_timeout)

  defp run_command(action, payload) do
    [cmd | args] =
      Enum.map(action["command"], fn
        "{{payload}}" -> payload
        el -> el
      end)

    timeout = bounded_timeout(action["timeoutMs"], @command_timeout)
    task = Task.async(fn -> System.cmd(cmd, args, stderr_to_stdout: true) end)

    case Task.yield(task, timeout) || Task.shutdown(task) do
      {:ok, {out, 0}} -> {"ok", tail(out) || "exit 0"}
      {:ok, {out, code}} -> {"error", "exit #{code}: #{tail(out)}"}
      nil -> {"error", "Action timed out after #{timeout}ms"}
    end
  rescue
    e in ErlangError -> {"error", "Spawn failed: #{inspect(e.original)}"}
    e -> {"error", "Spawn failed: #{Exception.message(e)}"}
  end

  # ── webhook (JSON body; {{payload}} substituted into parsed value, then encoded) ──

  defp run_webhook(action, payload) do
    method = (action["method"] || "POST") |> String.upcase()
    timeout = bounded_timeout(action["timeoutMs"], @webhook_timeout)

    headers =
      [{"content-type", "application/json"}] ++
        Enum.map(action["headers"] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)

    body =
      if method == "GET" do
        nil
      else
        value =
          if action["body"] == nil,
            do: %{"payload" => payload},
            else: substitute(action["body"], payload)

        Jason.encode!(value)
      end

    req = Finch.build(method_atom(method), action["url"], headers, body)

    case Finch.request(req, Mcp.Finch, receive_timeout: timeout) do
      {:ok, %Finch.Response{status: s}} when s in 200..299 -> {"ok", "HTTP #{s}"}
      {:ok, %Finch.Response{status: s, body: rb}} -> {"error", "HTTP #{s}: #{tail(rb)}"}
      {:error, e} -> {"error", Exception.message(e)}
    end
  end

  defp method_atom("POST"), do: :post
  defp method_atom("PUT"), do: :put
  defp method_atom("GET"), do: :get
  defp method_atom(other), do: raise(ArgumentError, "Unsupported webhook method: #{other}")

  # ── agent (built-in: POST the payload as a prompt to the agent wake endpoint) ──

  defp run_agent(_action, payload, metadata) do
    url = String.trim_trailing(lethe_url(), "/") <> "/wake"

    headers = [
      {"content-type", "application/json"},
      {"authorization", "Bearer " <> lethe_token()}
    ]

    body =
      %{"message" => payload}
      |> then(fn body ->
        case Keyword.get(metadata, :task_name) do
          name when is_binary(name) -> Map.put(body, "task_name", name)
          _ -> body
        end
      end)
      |> Jason.encode!()

    request = Application.get_env(:mcp, :cron_agent_request, &__MODULE__.default_agent_request/3)

    case request.(url, headers, body) do
      {:ok, %{status: status, body: response_body}} ->
        {result, detail} = classify_agent_response(status, response_body)
        {result, detail <> agent_diagnostics(response_body)}

      {:error, _reason} ->
        {"error", "Agent wake request failed"}

      _unexpected ->
        {"error", "Agent wake request returned an invalid transport result"}
    end
  rescue
    _ -> {"error", "Agent wake request failed"}
  end

  # The wake endpoint may return HTTP 200 after it has delivered some failure
  # notices: retrying could duplicate an owner-visible message, but the agent
  # turn still failed. Classify the bounded JSON contract separately from HTTP
  # transport success, and never persist response text in an action detail.
  defp classify_agent_response(status, response_body)
       when is_integer(status) and status >= 100 and status <= 999 do
    contract = agent_response_contract(response_body)

    cond do
      status not in 200..299 ->
        {"error", agent_http_error_detail(status, contract)}

      match?({:failed, _flags}, contract) ->
        {:failed, flags} = contract
        {"error", "HTTP #{status}: Agent wake reported failure (#{Enum.join(flags, ", ")})"}

      match?({:invalid, _fields}, contract) ->
        {:invalid, fields} = contract

        {"error",
         "HTTP #{status}: Agent wake returned invalid structured status (#{Enum.join(fields, ", ")})"}

      contract == :succeeded ->
        {"ok", "HTTP #{status}: Agent wake succeeded"}

      true ->
        # Compatibility for older/non-structured wake endpoints. This retains
        # the historical HTTP-only classification without retaining the body.
        {"ok", "HTTP #{status}"}
    end
  end

  defp classify_agent_response(_status, _response_body),
    do: {"error", "Agent wake request returned an invalid HTTP status"}

  # Persist only typed operational fields. Provider messages, task prompts,
  # names, and arbitrary strings must never enter the run history.
  defp agent_diagnostics(body) when is_binary(body) do
    with {:ok, response} when is_map(response) <- Jason.decode(body) do
      run_id =
        case Ecto.UUID.cast(response["run_id"]) do
          {:ok, id} -> "run_id=" <> id
          _ -> nil
        end

      fields =
        [
          run_id,
          diagnostic_enum(
            response,
            "failure_kind",
            ~w(authentication limit turn_timeout turn_failed checkpoint delivery_failed imessage_queue_failed)
          ),
          diagnostic_enum(
            response,
            "imessage_status",
            ~w(queued no_notification different_recipient not_subscribed disabled queue_failed)
          )
        ]
        |> Enum.reject(&is_nil/1)

      if fields == [], do: "", else: "; " <> Enum.join(fields, ", ")
    else
      _ -> ""
    end
  end

  defp agent_diagnostics(_), do: ""

  defp diagnostic_enum(response, key, allowed) do
    value = response[key]
    if value in allowed, do: key <> "=" <> value
  end

  defp agent_response_contract(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, response} when is_map(response) -> classify_agent_contract(response)
      _ -> :legacy
    end
  end

  defp agent_response_contract(_body), do: :legacy

  defp classify_agent_contract(response) do
    invalid_fields =
      [
        invalid_boolean_field(response, "success"),
        invalid_boolean_field(response, "turn_completed")
      ]
      |> Enum.reject(&is_nil/1)

    failure_flags =
      [
        if(response["success"] == false, do: "success=false"),
        if(response["turn_completed"] == false, do: "turn_completed=false"),
        if(agent_error_present?(response), do: "error present")
      ]
      |> Enum.reject(&is_nil/1)

    cond do
      invalid_fields != [] -> {:invalid, invalid_fields}
      failure_flags != [] -> {:failed, failure_flags}
      response["success"] == true or response["turn_completed"] == true -> :succeeded
      true -> :legacy
    end
  end

  defp invalid_boolean_field(response, field) do
    if Map.has_key?(response, field) and not is_boolean(response[field]),
      do: "invalid #{field}",
      else: nil
  end

  defp agent_error_present?(response) do
    case Map.fetch(response, "error") do
      :error -> false
      {:ok, nil} -> false
      {:ok, false} -> false
      {:ok, value} when is_binary(value) -> String.trim(value) != ""
      {:ok, _value} -> true
    end
  end

  defp agent_http_error_detail(status, {:failed, flags}),
    do: "HTTP #{status}: Agent wake request failed (#{Enum.join(flags, ", ")})"

  defp agent_http_error_detail(status, {:invalid, fields}),
    do:
      "HTTP #{status}: Agent wake request failed (invalid structured status: #{Enum.join(fields, ", ")})"

  defp agent_http_error_detail(status, _contract),
    do: "HTTP #{status}: Agent wake request failed"

  @doc false
  def default_agent_request(url, headers, body) do
    case Finch.request(
           Finch.build(:post, url, headers, body),
           Mcp.Finch,
           receive_timeout: @agent_timeout
         ) do
      {:ok, %Finch.Response{status: s, body: rb}} -> {:ok, %{status: s, body: rb}}
      {:error, e} -> {:error, e}
    end
  end

  # Recursively replace the literal "{{payload}}" in string leaves of a decoded
  # JSON value. Substituting into the value (not the serialized string) means the
  # payload is JSON-escaped by the later encode — it cannot inject structure.
  defp substitute(value, payload) when is_binary(value),
    do: String.replace(value, "{{payload}}", payload)

  defp substitute(value, payload) when is_list(value),
    do: Enum.map(value, &substitute(&1, payload))

  defp substitute(value, payload) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, substitute(v, payload)} end)

  defp substitute(value, _payload), do: value

  defp fingerprint(value) do
    value
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp tail(nil), do: nil

  defp tail(s) when is_binary(s) do
    trimmed = s |> String.slice(max(String.length(s) - 500, 0)..-1//1) |> String.trim()
    if trimmed == "", do: nil, else: trimmed
  end
end
