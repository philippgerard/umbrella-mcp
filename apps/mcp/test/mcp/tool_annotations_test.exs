defmodule Mcp.ToolAnnotationsTest do
  @moduledoc "Derived MCP tool annotations (readOnly/destructive/idempotent) so clients group tools by safety class."
  use ExUnit.Case, async: true

  alias Mcp.Tool

  test "read-only tools (all :read scopes) get readOnlyHint, not destructive" do
    a = Tool.derive_annotations("alpaca.get_account", ["alpaca:read"], Mcp.Tools.AlpacaGetAccount)
    assert a["readOnlyHint"] == true
    assert a["destructiveHint"] == false
  end

  test "additive writes (create/upsert/add) are writes but NOT destructive" do
    a =
      Tool.derive_annotations(
        "parqet.create_portfolio",
        ["parqet:write"],
        Mcp.Tools.ParqetCreatePortfolio
      )

    assert a["readOnlyHint"] == false
    assert a["destructiveHint"] == false
  end

  test "delete/cancel/etc. verbs are destructive" do
    a =
      Tool.derive_annotations(
        "health.delete_activity",
        ["health:write"],
        Mcp.Tools.HealthDeleteActivity
      )

    assert a["readOnlyHint"] == false
    assert a["destructiveHint"] == true
  end

  test "sensitive (approval-gated) tools are destructive even without a destructive verb" do
    a =
      Tool.derive_annotations(
        "alpaca.place_stock_order",
        ["alpaca:trade"],
        Mcp.Tools.AlpacaPlaceStockOrder
      )

    assert a["readOnlyHint"] == false
    assert a["destructiveHint"] == true
  end

  test "upserts are idempotent" do
    a =
      Tool.derive_annotations(
        "health.upsert_activity",
        ["health:write"],
        Mcp.Tools.HealthUpsertActivity
      )

    assert a["idempotentHint"] == true
  end

  test "EVERY registered tool now exports annotations/0 with the three boolean hints" do
    for mod <- Mcp.Registry.tools() do
      assert function_exported?(mod, :annotations, 0), "#{inspect(mod)} is missing annotations/0"
      a = mod.annotations()
      assert is_boolean(a["readOnlyHint"]), "#{inspect(mod)} readOnlyHint"
      assert is_boolean(a["destructiveHint"]), "#{inspect(mod)} destructiveHint"
      assert is_boolean(a["idempotentHint"]), "#{inspect(mod)} idempotentHint"
    end
  end
end
