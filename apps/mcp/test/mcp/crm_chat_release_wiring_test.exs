defmodule Mcp.CrmChatReleaseWiringTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  test "production runtime and Compose forward only the write-only bridge credential" do
    runtime = File.read!(Path.join(@root, "config/runtime.exs"))
    compose = File.read!(Path.join(@root, "docker-compose.yml"))

    assert runtime =~
             ~s|config :mcp, :beeper_ingest_token, System.get_env("BEEPER_INGEST_TOKEN")|

    assert compose =~ ~s(BEEPER_INGEST_TOKEN: ${BEEPER_INGEST_TOKEN:-})
    refute runtime =~ "BEEPER_DESKTOP_TOKEN"
    refute compose =~ "BEEPER_DESKTOP_TOKEN"
  end
end
