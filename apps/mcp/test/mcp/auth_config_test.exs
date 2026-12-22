defmodule Mcp.AuthConfigTest do
  @moduledoc """
  The grant-time sensitivity judgment (`sensitive_scope?/1`) — the single
  source both the Connections page (enforcement: passkey-staged scope
  additions) and the Tools page (display: sensitive badge) derive from.
  """
  use ExUnit.Case, async: false

  alias Mcp.Auth.Config

  defmodule FutureFinanceSource do
    @behaviour Mcp.Finance.AccountSource

    @impl true
    def source_id, do: "future_broker"

    @impl true
    def read_scope, do: "future_custody:read"

    @impl true
    def label, do: "Future broker"

    @impl true
    def available?, do: true

    @impl true
    def net_worth(_opts), do: {:ok, %{currencies: %{}}}
  end

  test "sensitive_scope? flags exactly the high-authority grant-time scopes" do
    sensitive = Enum.filter(Config.scopes_supported(), &Config.sensitive_scope?/1)

    # Canary: a new scope is non-sensitive unless it matches the owner's
    # patterns (:trade / :send endings, mood:*), is a finance aggregate/source
    # scope, is the explicit cross-provider diagnostics grant, or federates a
    # sensitive upstream (timeline exposes bank; insights exposes mood). If this
    # fails, someone changed the judgment — make sure BOTH console surfaces still
    # agree.
    assert Enum.sort(sensitive) == [
             "alpaca:read",
             "alpaca:trade",
             "bank:read",
             "bank:write",
             "diagnostics:read",
             "email:send",
             "finance:read",
             "insights:read",
             "insights:write",
             "mood:read",
             "mood:write",
             "parqet:read",
             "parqet:write",
             "scalable:read",
             "scalable:write",
             "timeline:read"
           ]
  end

  test "finance aggregate and configured source namespaces are sensitive" do
    assert "bank" in Mcp.Timeline.sources()
    assert "mood" in Mcp.Insights.sources()
    assert Config.sensitive_scope?("timeline:read")
    assert Config.sensitive_scope?("insights:read")
    assert Config.sensitive_scope?("insights:write")

    assert Config.sensitive_scope?("finance:read")
    assert Config.sensitive_scope?("finance:future_action")

    for source_scope <- Mcp.Finance.source_read_scopes(),
        action <- ["read", "write", "trade"] do
      [namespace, _] = String.split(source_scope, ":", parts: 2)
      assert Config.sensitive_scope?(namespace <> ":" <> action)
    end
  end

  test "configured future finance sources cover source-id and read-scope namespaces" do
    previous = Application.get_env(:mcp, :finance_sources)
    Application.put_env(:mcp, :finance_sources, [FutureFinanceSource])

    on_exit(fn ->
      if previous do
        Application.put_env(:mcp, :finance_sources, previous)
      else
        Application.delete_env(:mcp, :finance_sources)
      end
    end)

    assert Mcp.Finance.source_ids() == ["future_broker"]
    assert Mcp.Finance.source_read_scopes() == ["future_custody:read"]
    assert "future_broker" in Mcp.Finance.authorization_scope_namespaces()
    assert "future_custody" in Mcp.Finance.authorization_scope_namespaces()
    assert Config.sensitive_scope?("finance:read")
    assert Config.sensitive_scope?("finance:future_action")
    assert Config.sensitive_scope?("future_broker:read")
    assert Config.sensitive_scope?("future_broker:write")
    assert Config.sensitive_scope?("future_custody:read")
    assert Config.sensitive_scope?("future_custody:write")

    # Replacing the aggregate adapter list cannot declassify built-in direct
    # scopes that remain in the supported OAuth vocabulary.
    assert Config.sensitive_scope?("parqet:write")
    assert Config.sensitive_scope?("alpaca:read")
    assert Config.sensitive_scope?("scalable:write")
    assert Config.sensitive_scope?("bank:read")
  end

  test "every built-in sensitive scope is part of the supported vocabulary" do
    # Guards against dead built-in vocabulary like the removed bank:auth
    # special-case. Configured future source namespaces are covered separately.
    for s <- [
          "alpaca:read",
          "alpaca:trade",
          "parqet:read",
          "parqet:write",
          "scalable:read",
          "scalable:write",
          "email:send",
          "bank:read",
          "bank:write",
          "diagnostics:read",
          "finance:read",
          "insights:read",
          "insights:write",
          "mood:read",
          "mood:write",
          "timeline:read"
        ] do
      assert s in Config.scopes_supported()
    end
  end
end
