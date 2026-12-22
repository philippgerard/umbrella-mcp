defmodule Mcp.Llm.ModelsTest do
  @moduledoc "OpenRouter catalog parsing + fallback to the config allow-list."
  use ExUnit.Case, async: true

  alias Mcp.Llm.Models

  describe "parse_models/1" do
    test "extracts sorted, de-duped model ids" do
      body =
        ~s({"data":[{"id":"openai/gpt-5.1","name":"x"},{"id":"anthropic/claude","name":"y"},{"id":"openai/gpt-5.1"}]})

      assert Models.parse_models(body) == ["anthropic/claude", "openai/gpt-5.1"]
    end

    test "ignores entries without a string id" do
      assert Models.parse_models(~s({"data":[{"id":"a/b"},{"name":"no id"},{"id":123}]})) == [
               "a/b"
             ]
    end

    test "returns [] for malformed input" do
      assert Models.parse_models("not json") == []
      assert Models.parse_models(~s({"foo":1})) == []
      assert Models.parse_models(%{}) == []
    end
  end

  test "list/0 falls back to the config allow-list when the live catalog is empty" do
    # no OPENROUTER_API_KEY in test, so the live catalog never populates
    assert Models.list() == Application.get_env(:mcp, Mcp.Llm, [])[:models]
  end
end
