defmodule Mcp.Providers.ConnectKeyTest do
  @moduledoc "Shared owner connect-key: sign/verify, signature + provider/label binding, expiry."
  use ExUnit.Case, async: true

  alias Mcp.Providers.ConnectKey

  @label "mcp.test.connect.v1"

  test "a freshly minted key verifies for its provider + label" do
    token = ConnectKey.sign("whoop", @label, 600)
    assert ConnectKey.verify("whoop", @label, token) == :ok
  end

  test "a tampered token is rejected" do
    token = ConnectKey.sign("whoop", @label, 600)
    assert ConnectKey.verify("whoop", @label, token <> "x") == :error
  end

  test "a key is bound to its provider" do
    token = ConnectKey.sign("whoop", @label, 600)
    assert ConnectKey.verify("withings", @label, token) == :error
  end

  test "a key is bound to its label — a different purpose's key can't validate" do
    token = ConnectKey.sign("parqet", "mcp.parqet.connect.v1", 600)
    assert ConnectKey.verify("parqet", "mcp.health.connect.v1", token) == :error
  end

  test "an expired key is rejected" do
    token = ConnectKey.sign("whoop", @label, -1)
    assert ConnectKey.verify("whoop", @label, token) == :error
  end

  test "malformed / non-binary tokens are rejected" do
    assert ConnectKey.verify("whoop", @label, "not-a-token") == :error
    assert ConnectKey.verify("whoop", @label, "a.b") == :error
    assert ConnectKey.verify("whoop", @label, nil) == :error
  end
end
