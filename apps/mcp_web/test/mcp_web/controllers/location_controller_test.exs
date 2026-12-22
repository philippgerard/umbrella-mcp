defmodule McpWeb.LocationControllerTest do
  use McpWeb.ConnCase, async: false

  alias Mcp.Environment
  alias Mcp.Repos.Environment, as: Repo

  @token "location-test-token"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Application.get_env(:mcp, :location_ingest_token)
    Application.put_env(:mcp, :location_ingest_token, @token)

    on_exit(fn ->
      if previous do
        Application.put_env(:mcp, :location_ingest_token, previous)
      else
        Application.delete_env(:mcp, :location_ingest_token)
      end

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  defp payload(overrides \\ %{}) do
    Map.merge(
      %{
        "_type" => "location",
        "_id" => "http-event-1",
        "tid" => "x1",
        "topic" => "owntracks/example-user/example-device",
        "lat" => 10.1234,
        "lon" => 20.5678,
        "acc" => 15,
        "tst" => 946_684_800
      },
      overrides
    )
  end

  defp basic_auth(user \\ "location", password \\ @token) do
    "Basic " <> Base.encode64("#{user}:#{password}")
  end

  test "accepts Basic auth and returns an empty JSON command array" do
    conn =
      build_conn()
      |> put_req_header("authorization", basic_auth())
      |> put_req_header("x-location-topic", "owntracks/example-user/example-device")
      |> put_req_header("x-limit-u", "private-proxy-user")
      |> put_req_header("x-limit-d", "private-device-id")
      |> post("/location", payload(%{"topic" => nil}))

    assert json_response(conn, 200) == []

    assert row = Environment.get_location_hour(946_684_800)
    assert row.source == "observation"

    assert %{rows: [[source_topic, raw_payload]]} =
             Repo.query!("SELECT source_topic, raw_payload FROM location_observations LIMIT 1")

    assert source_topic == "owntracks/example-user/example-device"

    refute raw_payload =~ @token
    refute raw_payload =~ "private-proxy-user"
    refute raw_payload =~ "private-device-id"
  end

  test "accepts Bearer auth for smoke testing" do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{@token}")
      |> post("/location", payload(%{"_id" => "http-event-2"}))

    assert json_response(conn, 200) == []
  end

  test "missing or wrong token is unauthorized" do
    assert build_conn()
           |> post("/location", payload())
           |> json_response(401)

    assert build_conn()
           |> put_req_header("authorization", basic_auth("location", "wrong"))
           |> post("/location", payload())
           |> json_response(401)

    assert build_conn()
           |> put_req_header("authorization", "Basic not-base64")
           |> post("/location", payload())
           |> json_response(401)
  end

  test "unconfigured token fails closed" do
    Application.delete_env(:mcp, :location_ingest_token)

    assert build_conn()
           |> put_req_header("authorization", basic_auth())
           |> post("/location", payload())
           |> json_response(503)
  end

  test "malformed payload returns 400 and does not write a location hour" do
    conn =
      build_conn()
      |> put_req_header("authorization", basic_auth())
      |> post("/location", payload(%{"_id" => "bad-http", "lat" => 91.0}))

    assert json_response(conn, 400)["error"] == "coordinate_out_of_bounds"
    refute Environment.get_location_hour(1_784_289_600)
  end

  test "object-valued text fields return 400 instead of crashing" do
    conn =
      build_conn()
      |> put_req_header("authorization", basic_auth())
      |> post("/location", payload(%{"_id" => "bad-topic", "topic" => %{"nested" => true}}))

    assert json_response(conn, 400)["error"] == "invalid_string_field"
    refute Environment.get_location_hour(1_784_289_600)
  end
end
