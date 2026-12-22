defmodule Mcp.Health.Replay.EffectGuardsTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.Replay.Runtime

  @keys ~w(
    trigger_emits
    whoop_adapter_enabled
    withings_adapter_enabled
    whoop_profile_get
    whoop_api_get
    withings_api_post
    health_oauth_poster
    whoop_sync_runner
    withings_sync_runner
    local_tz
  )a

  setup do
    original = Map.new(@keys, &{&1, Application.fetch_env(:mcp, &1)})

    on_exit(fn ->
      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)
    end)

    Application.put_env(:mcp, :trigger_emits, :original_trigger_mode)
    Application.delete_env(:mcp, :whoop_adapter_enabled)
    {:ok, expected: current_env()}
  end

  test "offline replay denies every provider effect and restores prior environment", %{
    expected: expected
  } do
    assert :guarded =
             Runtime.__test_with_effect_guards__("Europe/Berlin", fn ->
               assert Application.get_env(:mcp, :trigger_emits) == :disabled
               assert Application.get_env(:mcp, :whoop_adapter_enabled) == false
               assert Application.get_env(:mcp, :withings_adapter_enabled) == false
               assert Application.get_env(:mcp, :local_tz) == "Europe/Berlin"

               for {key, arguments} <- [
                     whoop_profile_get: [],
                     whoop_api_get: [:path, []],
                     withings_api_post: [:path, [], []],
                     health_oauth_poster: [:url, []],
                     whoop_sync_runner: [[]],
                     withings_sync_runner: [[]]
                   ] do
                 guard = Application.fetch_env!(:mcp, key)

                 assert_raise RuntimeError, "offline_replay_network_denied", fn ->
                   apply(guard, arguments)
                 end
               end

               :guarded
             end)

    assert current_env() == expected
  end

  test "offline replay restores guards when the callback raises", %{expected: expected} do
    assert_raise RuntimeError, "callback-private-canary", fn ->
      Runtime.__test_with_effect_guards__("Europe/Berlin", fn ->
        raise "callback-private-canary"
      end)
    end

    assert current_env() == expected
  end

  defp current_env, do: Map.new(@keys, &{&1, Application.fetch_env(:mcp, &1)})
end
