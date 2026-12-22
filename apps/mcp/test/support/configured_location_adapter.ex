defmodule Mcp.TestSupport.ConfiguredLocationAdapter do
  @behaviour Mcp.Environment.LocationAdapters.Adapter

  def format, do: :configured_test
  def matches?(%{"configured_location" => true}), do: true
  def matches?(_payload), do: false

  def normalize(payload, opts) do
    {:ok,
     %{
       event_uid: String.duplicate("a", 64),
       source: "configured-test",
       source_topic: "configured/source",
       tracker_id: "cfg",
       event_type: "location",
       observed_at: payload["tst"],
       received_at: Keyword.fetch!(opts, :received_at),
       latitude: payload["lat"],
       longitude: payload["lon"],
       accuracy_m: 5.0,
       raw_payload: Jason.encode!(payload)
     }}
  end
end
