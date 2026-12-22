defmodule Mcp.Health.AppleHealth.ReleaseWiringTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../../", __DIR__)

  test "production runtime seeds and Compose forwards the companion bearer" do
    runtime = File.read!(Path.join(@root, "config/runtime.exs"))
    compose = File.read!(Path.join(@root, "docker-compose.yml"))

    assert runtime =~
             ~s|config :mcp, :apple_health_ingest_token, System.get_env("APPLE_HEALTH_INGEST_TOKEN")|

    [_, after_umbrella] = String.split(compose, "\n  umbrella:\n", parts: 2)
    [umbrella, after_umbrella] = String.split(after_umbrella, "\n  tailscale:\n", parts: 2)

    assert umbrella =~
             ~s(APPLE_HEALTH_INGEST_TOKEN: ${APPLE_HEALTH_INGEST_TOKEN:-})

    [_, replay] = String.split(after_umbrella, "\n  health-replay:\n", parts: 2)
    refute replay =~ "APPLE_HEALTH_INGEST_TOKEN"
  end
end
