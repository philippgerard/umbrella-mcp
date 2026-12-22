defmodule Mcp.Environment.CityNormalizerTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Mcp.Environment.CityNormalizer
  alias Mcp.Environment.LocationNormalization
  alias Mcp.Llm.Call
  alias Mcp.Repos.Environment, as: EnvironmentRepo
  alias Mcp.Repos.Llm, as: LlmRepo

  setup do
    environment_owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(EnvironmentRepo, shared: true)

    llm_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(LlmRepo, shared: true)
    previous_request = Application.get_env(:mcp, :llm_request)
    previous_key = Application.get_env(:mcp, :openrouter_api_key)

    on_exit(fn ->
      restore_env(:llm_request, previous_request)
      restore_env(:openrouter_api_key, previous_key)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(environment_owner)
    end)

    :ok
  end

  test "high-confidence proposals use the harness and are cached after one paid call" do
    owner = self()

    Application.put_env(:mcp, :llm_request, fn module, model, messages, opts ->
      send(owner, {:llm_request, module, model, messages, opts})

      {:ok,
       %{
         text: Jason.encode!(%{city: "Sample City", country_code: "XB", confidence: "high"}),
         model: model,
         usage: %{prompt_tokens: 20, completion_tokens: 8, total_tokens: 28, cost_usd: 0.000_01}
       }}
    end)

    # A code the deterministic table does not know, so the gateway path is the
    # one under test here.
    assert {:ok, first} = CityNormalizer.normalize(%{candidate: "QXZ", kind: :route})
    assert first.city == "Sample City"
    assert first.country_code == "XB"
    refute first.cached

    assert {:ok, second} = CityNormalizer.normalize(%{candidate: "QXZ", kind: :route})
    assert second.city == "Sample City"
    assert second.cached

    assert_received {:llm_request, Mcp.Llm.Providers.OpenRouter, "google/gemini-3.5-flash",
                     messages, opts}

    assert Enum.any?(messages, &(&1.role == "user" and String.contains?(&1.content, "QXZ")))
    assert opts[:context] == "environment"
    assert opts[:task] == "location_normalize"
    assert opts[:temperature] == 0
    assert opts[:effort] == "low"
    assert opts[:max_tokens] == 100
    assert opts[:response_format]["type"] == "json_schema"
    assert opts[:response_format]["json_schema"]["strict"]
    refute_received {:llm_request, _, _, _, _}

    assert [%Call{} = call] = LlmRepo.all(from(c in Call))
    assert call.context == "environment"
    assert call.task == "location_normalize"
    assert call.model == "google/gemini-3.5-flash"
    assert call.status == "ok"
    assert call.total_tokens == 28

    assert [%LocationNormalization{} = cached] =
             EnvironmentRepo.all(from(n in LocationNormalization))

    assert cached.city == "Sample City"
    assert cached.country_code == "XB"
    assert String.length(cached.source_hash) == 64
    refute Map.has_key?(Map.from_struct(cached), :candidate)
  end

  test "a known airport code resolves deterministically, without gateway or cache" do
    Application.put_env(:mcp, :llm_request, fn _module, _model, _messages, _opts ->
      flunk("the deterministic table must answer before the gateway is consulted")
    end)

    for {code, city, country_code} <- [
          {"FCO", "Rome", "IT"},
          {"VIE", "Vienna", "AT"},
          {"BER", "Berlin", "DE"},
          {"ZRH", "Zurich", "CH"}
        ] do
      assert {:ok, proposal} = CityNormalizer.normalize(%{candidate: code, kind: :route})
      assert proposal.city == city
      assert proposal.country_code == country_code
      assert proposal.confidence == "high"

      # Lower-case candidates reach the normalizer from calendar summaries too.
      assert {:ok, ^proposal} =
               CityNormalizer.normalize(%{candidate: String.downcase(code), kind: :route})
    end

    # A deterministic answer needs no cache row: it is recomputed for free.
    assert EnvironmentRepo.aggregate(LocationNormalization, :count) == 0
    assert LlmRepo.aggregate(Call, :count) == 0
  end

  test "every deterministic entry is shaped as the resolver and geocoder require" do
    entries = deterministic_entries()

    assert length(entries) > 100
    assert length(Enum.uniq_by(entries, &elem(&1, 0))) == length(entries)

    for {code, city, country_code} <- entries do
      assert code =~ ~r/^[A-Z]{3}$/, "#{code} is not an IATA-shaped key"
      assert country_code =~ ~r/^[A-Z]{2}$/, "#{code} has a non-ISO country code"

      # normalization_fields/1 in LocationResolver rejects digits and overlong
      # names, so an entry carrying either would be silently discarded.
      refute city =~ ~r/\d/, "#{code} maps to a city containing digits"
      assert String.trim(city) == city and city != ""
      assert String.length(city) <= 100

      assert {:ok, %{city: ^city, country_code: ^country_code}} =
               CityNormalizer.normalize(%{candidate: code, kind: :route})
    end
  end

  defp deterministic_entries do
    "lib/mcp/environment/city_normalizer.ex"
    |> File.read!()
    |> then(&Regex.run(~r/@iata_cities %\{(.*?)\n  \}/s, &1, capture: :all_but_first))
    |> hd()
    |> then(&Regex.scan(~r/"([A-Z]{3})" => \{"([^"]+)", "([A-Z]{2})"\}/, &1))
    |> Enum.map(fn [_, code, city, country_code] -> {code, city, country_code} end)
  end

  test "street details are removed before the model sees an unresolved postal location" do
    owner = self()

    Application.put_env(:mcp, :llm_request, fn _module, model, messages, _opts ->
      send(owner, {:messages, messages})

      {:ok,
       %{
         text: Jason.encode!(%{city: "Sample City", country_code: "XB", confidence: "high"}),
         model: model,
         usage: %{}
       }}
    end)

    assert {:ok, result} =
             CityNormalizer.normalize(%{
               candidate: "Example Street 42 99999 Sample City",
               kind: :stay
             })

    assert result.city == "Sample City"
    assert_received {:messages, messages}
    user_message = Enum.find(messages, &(&1.role == "user")).content
    assert user_message =~ "Sample City"
    refute user_message =~ "Example Street"
    refute user_message =~ "99999"
  end

  test "low-confidence or malformed proposals fail closed and are not cached" do
    Application.put_env(:mcp, :llm_request, fn _module, model, _messages, _opts ->
      {:ok,
       %{
         text: Jason.encode!(%{city: "Rome", country_code: "IT", confidence: "low"}),
         model: model,
         usage: %{}
       }}
    end)

    assert :skip = CityNormalizer.normalize(%{candidate: "QXZ", kind: :route})
    assert EnvironmentRepo.aggregate(LocationNormalization, :count) == 0
  end

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)
end
