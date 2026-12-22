defmodule McpWeb.ConfigTest do
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../../../config", __DIR__)
  @runtime_env_names @config_dir
                     |> Path.join("runtime.exs")
                     |> File.read!()
                     |> then(&Regex.scan(~r/(?:System\.get_env|read_int\.)\("([A-Z0-9_]+)"/, &1))
                     |> Enum.map(fn [_, name] -> name end)
                     |> Enum.uniq()
  @exposed_secret String.duplicate("agentbox-development-secret-", 3)

  test "ordinary development keeps both endpoints on loopback and dev routes enabled" do
    set_env(%{
      "PHX_HOST" => " \t ",
      "PUBLIC_URL" => "https://ignored.example"
    })

    config = read_config("dev.exs", :dev)
    web_config = app_config(config, :mcp_web)
    endpoint = web_config[McpWeb.Endpoint]

    assert endpoint[:http][:ip] == {127, 0, 0, 1}
    assert endpoint[:check_origin] == false
    assert endpoint[:code_reloader]
    assert endpoint[:debug_errors]
    assert length(endpoint[:watchers]) == 2
    assert web_config[McpWeb.ConsoleEndpoint][:http][:ip] == {127, 0, 0, 1}
    assert web_config[:dev_routes]
    refute Keyword.has_key?(app_config(config, :mcp), :public_url)
    assert app_config(config, :phoenix_live_view)[:debug_heex_annotations]
    assert app_config(config, :phoenix_live_view)[:debug_attributes]
  end

  test "exposed development uses the exact public URL and disables dev routes" do
    public_url = "https://external.agentbox.test:4443"

    set_env(%{
      "PHX_HOST" => "external.agentbox.test",
      "PUBLIC_URL" => public_url,
      "SECRET_KEY_BASE" => @exposed_secret
    })

    config = read_config("dev.exs", :dev)
    web_config = app_config(config, :mcp_web)
    endpoint = web_config[McpWeb.Endpoint]

    assert app_config(config, :mcp)[:public_url] == public_url
    assert endpoint[:http][:ip] == {0, 0, 0, 0}
    assert endpoint[:url][:scheme] == "https"
    assert endpoint[:url][:host] == "external.agentbox.test"
    assert endpoint[:url][:port] == 4443
    refute web_config[:dev_routes]
    assert endpoint[:check_origin] == [public_url]
    refute endpoint[:code_reloader]
    refute endpoint[:debug_errors]
    assert endpoint[:secret_key_base] == @exposed_secret
    assert endpoint[:watchers] == []
    assert web_config[McpWeb.ConsoleEndpoint][:http][:ip] == {127, 0, 0, 1}
    refute app_config(config, :phoenix_live_view)[:debug_heex_annotations]
    refute app_config(config, :phoenix_live_view)[:debug_attributes]
  end

  test "exposed development accepts the advertised OrbStack HTTP origin" do
    orb_host = Enum.join(["agentbox-demo", "orb", "local"], ".")
    public_url = "http://#{orb_host}"

    set_env(%{
      "PHX_HOST" => orb_host,
      "PUBLIC_URL" => public_url,
      "SECRET_KEY_BASE" => @exposed_secret
    })

    config = read_config("dev.exs", :dev)
    web_config = app_config(config, :mcp_web)
    endpoint = web_config[McpWeb.Endpoint]

    assert app_config(config, :mcp)[:public_url] == public_url
    assert endpoint[:url][:scheme] == "http"
    assert endpoint[:url][:host] == orb_host
    assert endpoint[:url][:port] == 80
    assert endpoint[:check_origin] == [public_url]
    refute web_config[:dev_routes]
  end

  test "exposed development falls back to an HTTPS PHX_HOST URL" do
    set_env(%{
      "PHX_HOST" => "fallback.agentbox.test",
      "PUBLIC_URL" => "  ",
      "SECRET_KEY_BASE" => @exposed_secret
    })

    config = read_config("dev.exs", :dev)
    endpoint = app_config(config, :mcp_web)[McpWeb.Endpoint]

    assert app_config(config, :mcp)[:public_url] == "https://fallback.agentbox.test"
    assert endpoint[:url][:scheme] == "https"
    assert endpoint[:url][:host] == "fallback.agentbox.test"
    assert endpoint[:url][:port] == 443
  end

  test "exposed development rejects a malformed public origin" do
    set_env(%{
      "PHX_HOST" => "external.agentbox.test",
      "PUBLIC_URL" => nil,
      "SECRET_KEY_BASE" => @exposed_secret
    })

    for invalid <- [
          "http://external.agentbox.test",
          "external.agentbox.test",
          "https://external.agentbox.test/",
          "https://different.agentbox.test",
          "http://#{Enum.join(["other", "orb", "local"], ".")}",
          "https://external.agentbox.test/path",
          "https://external.agentbox.test?query=1",
          "https://external.agentbox.test#fragment",
          "https://user@external.agentbox.test"
        ] do
      System.put_env("PUBLIC_URL", invalid)

      assert_raise ArgumentError, ~r/PUBLIC_URL must match PHX_HOST/, fn ->
        read_config("dev.exs", :dev)
      end
    end
  end

  test "optional provider environment is loaded in dev and prod but excluded from test" do
    set_env(%{
      "DATA_DIR" => Path.join(System.tmp_dir!(), "mcp-config-test"),
      "OWNER_PASSWORD" => "owner-password-placeholder",
      "SECRET_KEY_BASE" => @exposed_secret,
      "PHX_HOST" => "mcp.example.test",
      "PUBLIC_URL" => "https://mcp.example.test",
      "OPENROUTER_API_KEY" => "openrouter-placeholder",
      "WHOOP_CLIENT_ID" => "whoop-client-placeholder",
      "CALDAV_BASE_URL" => "https://caldav.example.test",
      "EMAIL_FROM" => "owner@example.test",
      "LOCAL_TZ" => "Europe/Berlin",
      "ARCHIVE_AFTER_DAYS" => ""
    })

    dev_config = read_config("runtime.exs", :dev) |> app_config(:mcp)
    prod_config = read_config("runtime.exs", :prod) |> app_config(:mcp)
    test_config = read_config("runtime.exs", :test) |> app_config(:mcp)

    for config <- [dev_config, prod_config] do
      assert config[:openrouter_api_key] == "openrouter-placeholder"
      assert config[:whoop_client_id] == "whoop-client-placeholder"
      assert config[:caldav_base_url] == "https://caldav.example.test"
      assert config[:email_from] == "owner@example.test"
      assert config[:local_tz] == "Europe/Berlin"
      refute Keyword.has_key?(config, :archive_after_days)
    end

    refute Keyword.has_key?(test_config, :openrouter_api_key)
    refute Keyword.has_key?(test_config, :whoop_client_id)
    refute Keyword.has_key?(test_config, :caldav_base_url)
    refute Keyword.has_key?(test_config, :email_from)
    refute Keyword.has_key?(test_config, :local_tz)
    refute Keyword.has_key?(test_config, :archive_after_days)
  end

  test "production refuses a missing, blank or short secret and a blank host" do
    required = %{
      "DATA_DIR" => Path.join(System.tmp_dir!(), "mcp-config-test"),
      "OWNER_PASSWORD" => "owner-password-placeholder",
      "SECRET_KEY_BASE" => @exposed_secret,
      "PHX_HOST" => "mcp.example.test"
    }

    set_env(required)
    assert read_config("runtime.exs", :prod) |> app_config(:mcp) |> Keyword.has_key?(:owner)

    for name <- ["OWNER_PASSWORD", "SECRET_KEY_BASE"], value <- [nil, "", " \t "] do
      set_env(Map.put(required, name, value))

      assert_raise RuntimeError, ~r/environment variable #{name} is missing/, fn ->
        read_config("runtime.exs", :prod)
      end
    end

    for short <- ["x", ~s(""), String.duplicate("a", 63) <> " "] do
      set_env(Map.put(required, "SECRET_KEY_BASE", short))

      assert_raise RuntimeError, ~r/SECRET_KEY_BASE must be at least 64 bytes/, fn ->
        read_config("runtime.exs", :prod)
      end
    end

    set_env(Map.put(required, "PHX_HOST", " "))

    assert_raise RuntimeError, ~r/PHX_HOST is set but blank/, fn ->
      read_config("runtime.exs", :prod)
    end
  end

  defp read_config(file, env) do
    Config.Reader.read!(Path.join(@config_dir, file), env: env)
  end

  defp app_config(config, app), do: Keyword.get(config, app, [])

  defp set_env(values) do
    values =
      @runtime_env_names
      |> Map.new(&{&1, nil})
      |> Map.merge(values)

    previous = Map.new(values, fn {name, _value} -> {name, System.get_env(name)} end)

    Enum.each(values, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end
end
