defmodule Mcp.Environment.Airports do
  @moduledoc """
  Offline IATA airport coordinates from OurAirports (public domain).

  Open-Meteo geocoding matches names by prefix, so some codes never return their
  airport: BER yields Berlin, Bergen and Bern, and closed airports such as TXL
  and SXF yield nothing. The location resolver needs the airport's coordinates
  to distance-check the served city it is normalized to, so it reads them here.
  `scripts/update-iata-airports` regenerates the data file.
  """

  @path Path.expand("../../../priv/data/iata_airports.tsv", __DIR__)
  @external_resource @path

  @airports @path
            |> File.stream!()
            |> Map.new(fn line ->
              [code, latitude, longitude, country_code, name] =
                line |> String.trim_trailing("\n") |> String.split("\t")

              {code, {name, String.to_float(latitude), String.to_float(longitude), country_code}}
            end)

  @doc "Return the airport place for a three-letter IATA code, or `:error`."
  def lookup(code) when is_binary(code) do
    case Map.fetch(@airports, code |> String.trim() |> String.upcase()) do
      {:ok, {name, latitude, longitude, country_code}} ->
        {:ok,
         %{
           provider: "ourairports",
           provider_id: String.upcase(String.trim(code)),
           name: name,
           display_name: name,
           latitude: latitude,
           longitude: longitude,
           country_code: country_code,
           feature_code: "AIRP"
         }}

      :error ->
        :error
    end
  end

  def lookup(_code), do: :error
end
