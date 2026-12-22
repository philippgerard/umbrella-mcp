defmodule Mcp.LogSanitizerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Mcp.LogSanitizer
  require Logger

  test "replaces Anubis transport details with a safe diagnostic category" do
    event = %{
      level: :error,
      msg:
        {:string,
         "MCP transport details: %{reason: {:timeout, %{req_headers: [{\"authorization\", \"Bearer private\"}]}}}"},
      meta: %{
        time: 1_234,
        gl: self(),
        pid: self(),
        req_headers: [{"authorization", "Bearer metadata-private"}],
        params: %{image_ref: "signed-image-ref"}
      }
    }

    sanitized = LogSanitizer.filter(event, nil)

    assert sanitized.msg ==
             {:string, "MCP transport details: session call timed out; request context redacted"}

    assert sanitized.meta == %{time: 1_234, gl: self(), pid: self()}
    refute inspect(sanitized) =~ "Bearer private"
    refute inspect(sanitized) =~ "metadata-private"
    refute inspect(sanitized) =~ "signed-image-ref"
    refute inspect(sanitized) =~ "req_headers"
    refute inspect(sanitized) =~ "params"
  end

  test "keeps the corresponding transport summary event" do
    event = %{
      level: :error,
      msg: {:string, "MCP transport event: session_call_failed"},
      meta: %{}
    }

    assert LogSanitizer.filter(event, nil) == event
  end

  test "handles Logger format tuples without changing unrelated messages" do
    sensitive = %{msg: {~c"MCP transport details: ~ts", [~c"Bearer private"]}}
    ordinary = %{msg: {~c"worker failed for entry ~B", [42]}}

    assert LogSanitizer.filter(sensitive, nil).msg ==
             {:string, "MCP transport details: session call failed; request context redacted"}

    assert LogSanitizer.filter(ordinary, nil) == ordinary
  end

  test "the installed primary filter redacts details but preserves useful diagnostics" do
    LogSanitizer.install!()

    detail_log =
      capture_log(fn ->
        Logger.error(
          "MCP transport details: %{reason: :timeout, req_headers: [{\"authorization\", \"Bearer private\"}]}"
        )
      end)

    assert detail_log =~ "session call timed out"
    assert detail_log =~ "request context redacted"
    refute detail_log =~ "Bearer private"
    refute detail_log =~ "authorization"

    assert capture_log(fn -> Logger.error("MCP transport event: session_call_failed") end) =~
             "session_call_failed"
  end
end
