defmodule Mcp.Environment.CityNormalizer do
  @moduledoc """
  Last-mile city normalization for calendar locations that deterministic parsing
  and provider geocoding cannot reduce to a populated place.

  A curated IATA airport table answers the common case locally, ahead of both the
  cache and the gateway. Anything it does not know may reach the model, which may
  propose only a city and ISO country code. Its answer is cached under a versioned
  hash (never the raw address) and must still be re-geocoded by the caller; it is
  never a source of coordinates or timezone data.
  """

  alias Mcp.Environment

  @version 1
  @context "environment"
  @task "location_normalize"
  @system_prompt """
  Normalize one calendar location to the city a person should be considered in.
  The input may be an IATA airport code, an airport or venue, a postal address,
  or another short location label. For an airport, return the primary served
  city (for example FCO means Rome, IT), not the airport municipality or airport
  name. Never return a street, postcode, venue, region, or airport. Use ISO 3166-1
  alpha-2 for country_code. Set confidence to high only when the city and country
  are unambiguous; otherwise return low confidence.
  """

  @json_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["city", "country_code", "confidence"],
    "properties" => %{
      "city" => %{"type" => "string", "minLength" => 1, "maxLength" => 100},
      "country_code" => %{"type" => "string", "pattern" => "^[A-Z]{2}$"},
      "confidence" => %{"type" => "string", "enum" => ["low", "high"]}
    }
  }

  # An airport code resolves to the city a traveller should be considered in,
  # which is exactly what the model is asked for. Answering it here removes the
  # gateway from the common path: a low-confidence or unavailable proposal is
  # never cached, so before this table one wavering answer stalled the entire
  # calendar reconciliation on every following run, reporting only that the
  # destination was not a populated place. Codes absent here still fall through
  # to the cache and the model, so this is a fast path, not a closed world.
  #
  # Values are the English exonym and the ISO 3166-1 alpha-2 code of the served
  # city, not of the airport's own municipality, because the caller re-geocodes
  # them against Open-Meteo with `language=en` and then rejects a match further
  # than 120 km from the airport. That makes the names load-bearing rather than
  # cosmetic: "Bangalore" and "Penang" resolve to nothing and to an island, and
  # a bare "Newcastle" lands 285 km from NCL. Codes whose served city no
  # provider result can express are deliberately absent (LUX resolves to the
  # country, BSL has no airport entry) and are left to the model.
  # `environment_city_normalizer_test.exs` asserts the shape of every entry.
  @iata_cities %{
    # Germany, Austria, Switzerland
    "BER" => {"Berlin", "DE"},
    # Closed Berlin airports still named by calendar events before 2020.
    "SXF" => {"Berlin", "DE"},
    "TXL" => {"Berlin", "DE"},
    "BRE" => {"Bremen", "DE"},
    "CGN" => {"Cologne", "DE"},
    "DTM" => {"Dortmund", "DE"},
    "DUS" => {"Dusseldorf", "DE"},
    "FRA" => {"Frankfurt", "DE"},
    "HAJ" => {"Hanover", "DE"},
    "HAM" => {"Hamburg", "DE"},
    "LEJ" => {"Leipzig", "DE"},
    "MUC" => {"Munich", "DE"},
    "NUE" => {"Nuremberg", "DE"},
    "STR" => {"Stuttgart", "DE"},
    "GRZ" => {"Graz", "AT"},
    "INN" => {"Innsbruck", "AT"},
    "LNZ" => {"Linz", "AT"},
    "SZG" => {"Salzburg", "AT"},
    "VIE" => {"Vienna", "AT"},
    "BRN" => {"Bern", "CH"},
    "GVA" => {"Geneva", "CH"},
    "LUG" => {"Lugano", "CH"},
    "ZRH" => {"Zurich", "CH"},

    # France, Benelux, Luxembourg
    "BOD" => {"Bordeaux", "FR"},
    "CDG" => {"Paris", "FR"},
    "LIL" => {"Lille", "FR"},
    "LYS" => {"Lyon", "FR"},
    "MPL" => {"Montpellier", "FR"},
    "MRS" => {"Marseille", "FR"},
    "NCE" => {"Nice", "FR"},
    "NTE" => {"Nantes", "FR"},
    "ORY" => {"Paris", "FR"},
    "SXB" => {"Strasbourg", "FR"},
    "TLS" => {"Toulouse", "FR"},
    "AMS" => {"Amsterdam", "NL"},
    "EIN" => {"Eindhoven", "NL"},
    "RTM" => {"Rotterdam", "NL"},
    "ANR" => {"Antwerp", "BE"},
    "BRU" => {"Brussels", "BE"},

    # United Kingdom and Ireland
    "BFS" => {"Belfast", "GB"},
    "BHX" => {"Birmingham", "GB"},
    "BRS" => {"Bristol", "GB"},
    "EDI" => {"Edinburgh", "GB"},
    "GLA" => {"Glasgow", "GB"},
    "LCY" => {"London", "GB"},
    "LGW" => {"London", "GB"},
    "LHR" => {"London", "GB"},
    "LPL" => {"Liverpool", "GB"},
    "LTN" => {"London", "GB"},
    "MAN" => {"Manchester", "GB"},
    "NCL" => {"Newcastle upon Tyne", "GB"},
    "STN" => {"London", "GB"},
    "DUB" => {"Dublin", "IE"},
    "ORK" => {"Cork", "IE"},
    "SNN" => {"Shannon", "IE"},

    # Iberia
    "AGP" => {"Malaga", "ES"},
    "ALC" => {"Alicante", "ES"},
    "BCN" => {"Barcelona", "ES"},
    "BIO" => {"Bilbao", "ES"},
    "IBZ" => {"Ibiza", "ES"},
    "LPA" => {"Las Palmas", "ES"},
    "MAD" => {"Madrid", "ES"},
    "PMI" => {"Palma", "ES"},
    "SVQ" => {"Seville", "ES"},
    "VLC" => {"Valencia", "ES"},
    "FAO" => {"Faro", "PT"},
    "FNC" => {"Funchal", "PT"},
    "LIS" => {"Lisbon", "PT"},
    "OPO" => {"Porto", "PT"},

    # Italy, Greece, Malta, Cyprus
    "BLQ" => {"Bologna", "IT"},
    "BRI" => {"Bari", "IT"},
    "CAG" => {"Cagliari", "IT"},
    "CIA" => {"Rome", "IT"},
    "CTA" => {"Catania", "IT"},
    "FCO" => {"Rome", "IT"},
    "FLR" => {"Florence", "IT"},
    "GOA" => {"Genoa", "IT"},
    "LIN" => {"Milan", "IT"},
    "MXP" => {"Milan", "IT"},
    "NAP" => {"Naples", "IT"},
    "PMO" => {"Palermo", "IT"},
    "PSA" => {"Pisa", "IT"},
    "TRN" => {"Turin", "IT"},
    "VCE" => {"Venice", "IT"},
    "VRN" => {"Verona", "IT"},
    "ATH" => {"Athens", "GR"},
    "CFU" => {"Corfu", "GR"},
    "HER" => {"Heraklion", "GR"},
    "RHO" => {"Rhodes", "GR"},
    "SKG" => {"Thessaloniki", "GR"},
    "LCA" => {"Larnaca", "CY"},
    "PFO" => {"Paphos", "CY"},

    # Nordics, Baltics, Iceland
    "AAL" => {"Aalborg", "DK"},
    "BLL" => {"Billund", "DK"},
    "CPH" => {"Copenhagen", "DK"},
    "ARN" => {"Stockholm", "SE"},
    "GOT" => {"Gothenburg", "SE"},
    "MMX" => {"Malmo", "SE"},
    "BGO" => {"Bergen", "NO"},
    "OSL" => {"Oslo", "NO"},
    "SVG" => {"Stavanger", "NO"},
    "TRD" => {"Trondheim", "NO"},
    "HEL" => {"Helsinki", "FI"},
    "KEF" => {"Reykjavik", "IS"},
    "RIX" => {"Riga", "LV"},
    "TLL" => {"Tallinn", "EE"},
    "VNO" => {"Vilnius", "LT"},

    # Central and Eastern Europe, Turkey
    "GDN" => {"Gdansk", "PL"},
    "KRK" => {"Krakow", "PL"},
    "KTW" => {"Katowice", "PL"},
    "POZ" => {"Poznan", "PL"},
    "WAW" => {"Warsaw", "PL"},
    "WRO" => {"Wroclaw", "PL"},
    "PRG" => {"Prague", "CZ"},
    "BTS" => {"Bratislava", "SK"},
    "BUD" => {"Budapest", "HU"},
    "CLJ" => {"Cluj-Napoca", "RO"},
    "OTP" => {"Bucharest", "RO"},
    "BOJ" => {"Burgas", "BG"},
    "SOF" => {"Sofia", "BG"},
    "VAR" => {"Varna", "BG"},
    "BEG" => {"Belgrade", "RS"},
    "DBV" => {"Dubrovnik", "HR"},
    "SPU" => {"Split", "HR"},
    "ZAD" => {"Zadar", "HR"},
    "ZAG" => {"Zagreb", "HR"},
    "LJU" => {"Ljubljana", "SI"},
    "SJJ" => {"Sarajevo", "BA"},
    "SKP" => {"Skopje", "MK"},
    "TGD" => {"Podgorica", "ME"},
    "TIA" => {"Tirana", "AL"},
    "KBP" => {"Kyiv", "UA"},
    "ADB" => {"Izmir", "TR"},
    "AYT" => {"Antalya", "TR"},
    "ESB" => {"Ankara", "TR"},
    "IST" => {"Istanbul", "TR"},
    "SAW" => {"Istanbul", "TR"},

    # Middle East and Africa
    "AUH" => {"Abu Dhabi", "AE"},
    "DXB" => {"Dubai", "AE"},
    "SHJ" => {"Sharjah", "AE"},
    "DOH" => {"Doha", "QA"},
    "BAH" => {"Manama", "BH"},
    "KWI" => {"Kuwait City", "KW"},
    "MCT" => {"Muscat", "OM"},
    "JED" => {"Jeddah", "SA"},
    "RUH" => {"Riyadh", "SA"},
    "AMM" => {"Amman", "JO"},
    "BEY" => {"Beirut", "LB"},
    "TLV" => {"Tel Aviv", "IL"},
    "TBS" => {"Tbilisi", "GE"},
    "EVN" => {"Yerevan", "AM"},
    "GYD" => {"Baku", "AZ"},
    "CAI" => {"Cairo", "EG"},
    "HRG" => {"Hurghada", "EG"},
    "SSH" => {"Sharm El Sheikh", "EG"},
    "AGA" => {"Agadir", "MA"},
    "CMN" => {"Casablanca", "MA"},
    "RAK" => {"Marrakesh", "MA"},
    "TNG" => {"Tangier", "MA"},
    "TUN" => {"Tunis", "TN"},
    "ACC" => {"Accra", "GH"},
    "ADD" => {"Addis Ababa", "ET"},
    "CPT" => {"Cape Town", "ZA"},
    "DKR" => {"Dakar", "SN"},
    "DUR" => {"Durban", "ZA"},
    "JNB" => {"Johannesburg", "ZA"},
    "LOS" => {"Lagos", "NG"},
    "NBO" => {"Nairobi", "KE"},

    # North America
    "ATL" => {"Atlanta", "US"},
    "AUS" => {"Austin", "US"},
    "BOS" => {"Boston", "US"},
    "BWI" => {"Baltimore", "US"},
    "CLT" => {"Charlotte", "US"},
    "DCA" => {"Washington", "US"},
    "DEN" => {"Denver", "US"},
    "DFW" => {"Dallas", "US"},
    "DTW" => {"Detroit", "US"},
    "EWR" => {"New York", "US"},
    "IAD" => {"Washington", "US"},
    "IAH" => {"Houston", "US"},
    "JFK" => {"New York", "US"},
    "LAS" => {"Las Vegas", "US"},
    "LAX" => {"Los Angeles", "US"},
    "LGA" => {"New York", "US"},
    "MCO" => {"Orlando", "US"},
    "MDW" => {"Chicago", "US"},
    "MIA" => {"Miami", "US"},
    "MSP" => {"Minneapolis", "US"},
    "OAK" => {"Oakland", "US"},
    "ORD" => {"Chicago", "US"},
    "PDX" => {"Portland", "US"},
    "PHL" => {"Philadelphia", "US"},
    "PHX" => {"Phoenix", "US"},
    "SAN" => {"San Diego", "US"},
    "SEA" => {"Seattle", "US"},
    "SFO" => {"San Francisco", "US"},
    "SJC" => {"San Jose", "US"},
    "SLC" => {"Salt Lake City", "US"},
    "TPA" => {"Tampa", "US"},
    "YEG" => {"Edmonton", "CA"},
    "YHZ" => {"Halifax", "CA"},
    "YOW" => {"Ottawa", "CA"},
    "YUL" => {"Montreal", "CA"},
    "YVR" => {"Vancouver", "CA"},
    "YYC" => {"Calgary", "CA"},
    "YYZ" => {"Toronto", "CA"},
    "CUN" => {"Cancun", "MX"},
    "GDL" => {"Guadalajara", "MX"},
    "MEX" => {"Mexico City", "MX"},
    "MTY" => {"Monterrey", "MX"},

    # Central and South America
    "HAV" => {"Havana", "CU"},
    "PTY" => {"Panama City", "PA"},
    "SJO" => {"San Jose", "CR"},
    "SJU" => {"San Juan", "PR"},
    "AEP" => {"Buenos Aires", "AR"},
    "BOG" => {"Bogota", "CO"},
    "BSB" => {"Brasilia", "BR"},
    "CNF" => {"Belo Horizonte", "BR"},
    "EZE" => {"Buenos Aires", "AR"},
    "GIG" => {"Rio de Janeiro", "BR"},
    "GRU" => {"Sao Paulo", "BR"},
    "GYE" => {"Guayaquil", "EC"},
    "LIM" => {"Lima", "PE"},
    "MDE" => {"Medellin", "CO"},
    "MVD" => {"Montevideo", "UY"},
    "SCL" => {"Santiago", "CL"},
    "SSA" => {"Salvador", "BR"},
    "UIO" => {"Quito", "EC"},

    # Asia
    "CTS" => {"Sapporo", "JP"},
    "FUK" => {"Fukuoka", "JP"},
    "HND" => {"Tokyo", "JP"},
    "ITM" => {"Osaka", "JP"},
    "KIX" => {"Osaka", "JP"},
    "NGO" => {"Nagoya", "JP"},
    "NRT" => {"Tokyo", "JP"},
    "OKA" => {"Naha", "JP"},
    "GMP" => {"Seoul", "KR"},
    "ICN" => {"Seoul", "KR"},
    "PUS" => {"Busan", "KR"},
    "CAN" => {"Guangzhou", "CN"},
    "CTU" => {"Chengdu", "CN"},
    "HGH" => {"Hangzhou", "CN"},
    "KMG" => {"Kunming", "CN"},
    "PEK" => {"Beijing", "CN"},
    "PKX" => {"Beijing", "CN"},
    "PVG" => {"Shanghai", "CN"},
    "SHA" => {"Shanghai", "CN"},
    "SZX" => {"Shenzhen", "CN"},
    "XIY" => {"Xi'an", "CN"},
    "HKG" => {"Hong Kong", "HK"},
    "TPE" => {"Taipei", "TW"},
    "TSA" => {"Taipei", "TW"},
    "SIN" => {"Singapore", "SG"},
    "BKK" => {"Bangkok", "TH"},
    "CNX" => {"Chiang Mai", "TH"},
    "DMK" => {"Bangkok", "TH"},
    "HKT" => {"Phuket", "TH"},
    "BKI" => {"Kota Kinabalu", "MY"},
    "KUL" => {"Kuala Lumpur", "MY"},
    "PEN" => {"George Town", "MY"},
    "CGK" => {"Jakarta", "ID"},
    "DPS" => {"Denpasar", "ID"},
    "SUB" => {"Surabaya", "ID"},
    "CEB" => {"Cebu City", "PH"},
    "MNL" => {"Manila", "PH"},
    "DAD" => {"Da Nang", "VN"},
    "HAN" => {"Hanoi", "VN"},
    "SGN" => {"Ho Chi Minh City", "VN"},
    "PNH" => {"Phnom Penh", "KH"},
    "REP" => {"Siem Reap", "KH"},
    "RGN" => {"Yangon", "MM"},
    "VTE" => {"Vientiane", "LA"},
    "CMB" => {"Colombo", "LK"},
    "DAC" => {"Dhaka", "BD"},
    "KTM" => {"Kathmandu", "NP"},
    "ISB" => {"Islamabad", "PK"},
    "KHI" => {"Karachi", "PK"},
    "LHE" => {"Lahore", "PK"},
    "AMD" => {"Ahmedabad", "IN"},
    "BLR" => {"Bengaluru", "IN"},
    "BOM" => {"Mumbai", "IN"},
    "CCU" => {"Kolkata", "IN"},
    "COK" => {"Kochi", "IN"},
    "DEL" => {"Delhi", "IN"},
    "HYD" => {"Hyderabad", "IN"},
    "JAI" => {"Jaipur", "IN"},
    "MAA" => {"Chennai", "IN"},
    "PNQ" => {"Pune", "IN"},
    "ALA" => {"Almaty", "KZ"},
    "TAS" => {"Tashkent", "UZ"},

    # Oceania
    "ADL" => {"Adelaide", "AU"},
    "BNE" => {"Brisbane", "AU"},
    "CBR" => {"Canberra", "AU"},
    "CNS" => {"Cairns", "AU"},
    "DRW" => {"Darwin", "AU"},
    "HBA" => {"Hobart", "AU"},
    "MEL" => {"Melbourne", "AU"},
    "OOL" => {"Gold Coast", "AU"},
    "PER" => {"Perth", "AU"},
    "SYD" => {"Sydney", "AU"},
    "AKL" => {"Auckland", "NZ"},
    "CHC" => {"Christchurch", "NZ"},
    "WLG" => {"Wellington", "NZ"},
    "ZQN" => {"Queenstown", "NZ"}
  }

  @doc "Return a cached or model-proposed city/country, or `:skip` when uncertain."
  def normalize(%{candidate: candidate} = input) when is_binary(candidate) do
    with {:ok, candidate} <- coarse_candidate(candidate),
         :miss <- deterministic(candidate) do
      input = Map.put(input, :candidate, candidate)
      source_hash = source_hash(input)

      case cached(source_hash) do
        {:ok, normalization} ->
          {:ok,
           %{
             city: normalization.city,
             country_code: normalization.country_code,
             confidence: normalization.confidence,
             model: normalization.model,
             cached: true
           }}

        :miss ->
          request(input, source_hash)
      end
    else
      :error -> :skip
      {:ok, proposal} -> {:ok, proposal}
    end
  end

  def normalize(_input), do: :skip

  defp deterministic(candidate) do
    case Map.fetch(@iata_cities, String.upcase(candidate)) do
      {:ok, {city, country_code}} ->
        {:ok,
         %{
           city: city,
           country_code: country_code,
           confidence: "high",
           model: "deterministic",
           cached: true
         }}

      :error ->
        :miss
    end
  end

  defp request(input, source_hash) do
    if configured?() do
      messages = [
        %{role: "system", content: @system_prompt},
        %{
          role: "user",
          content:
            Jason.encode!(%{
              "location" => input.candidate,
              "signal" => input |> Map.get(:kind) |> normalize_kind()
            })
        }
      ]

      opts = [
        context: @context,
        task: @task,
        temperature: 0,
        effort: "low",
        max_tokens: 100,
        response_format: %{
          "type" => "json_schema",
          "json_schema" => %{
            "name" => "EnvironmentLocationNormalize",
            "strict" => true,
            "schema" => @json_schema
          }
        }
      ]

      case Mcp.Llm.complete(messages, opts) do
        {:ok, %{text: text} = response} when is_binary(text) ->
          parse_and_cache(text, response[:model], source_hash)

        _other ->
          :skip
      end
    else
      :skip
    end
  rescue
    _ -> :skip
  catch
    _, _ -> :skip
  end

  defp parse_and_cache(text, model, source_hash) do
    with {:ok,
          %{
            "city" => city,
            "country_code" => country_code,
            "confidence" => "high"
          }} <- Jason.decode(text),
         true <- valid_city?(city),
         true <- valid_country_code?(country_code) do
      attrs = %{
        source_hash: source_hash,
        city: String.trim(city),
        country_code: country_code |> String.trim() |> String.upcase(),
        confidence: "high",
        model: model
      }

      _ = Environment.upsert_location_normalization(attrs)
      {:ok, Map.put(attrs, :cached, false)}
    else
      _ -> :skip
    end
  end

  defp cached(source_hash) do
    case Environment.get_location_normalization(source_hash) do
      nil -> :miss
      normalization -> {:ok, normalization}
    end
  rescue
    _ -> :miss
  end

  defp source_hash(input) do
    [
      "v#{@version}",
      input.candidate |> String.trim() |> String.downcase(),
      input |> Map.get(:kind) |> normalize_kind()
    ]
    |> Enum.join("\0")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # A last defensive boundary: the LLM never receives a street address. The
  # resolver already reduces recognized addresses, but this keeps future callers
  # from accidentally widening the disclosure surface.
  defp coarse_candidate(candidate) do
    candidate =
      candidate
      |> String.trim()
      |> String.replace(~r/\s+/u, " ")

    cond do
      candidate == "" or String.length(candidate) > 100 ->
        :error

      not Regex.match?(~r/\d/u, candidate) ->
        {:ok, candidate}

      true ->
        case Regex.run(
               ~r/(?:^|\s)(?:[A-Za-z]{2}-)?\d{4,6}\s+([\p{L}\p{M}][\p{L}\p{M}'’ .-]{1,80})(?:,\s*([\p{L}\p{M}]{2,30}))?$/u,
               candidate,
               capture: :all_but_first
             ) do
          [locality, country] when country != "" ->
            {:ok, "#{String.trim(locality)}, #{String.trim(country)}"}

          [locality, _country] ->
            {:ok, String.trim(locality)}

          [locality] ->
            {:ok, String.trim(locality)}

          _ ->
            :error
        end
    end
  end

  defp normalize_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp normalize_kind(kind) when is_binary(kind), do: kind
  defp normalize_kind(_kind), do: "unknown"

  defp valid_city?(city) when is_binary(city) do
    city = String.trim(city)

    city != "" and String.length(city) <= 100 and not String.contains?(city, ["\n", "\r"]) and
      not Regex.match?(~r/\d/u, city)
  end

  defp valid_city?(_city), do: false

  defp valid_country_code?(country_code) when is_binary(country_code),
    do: Regex.match?(~r/^[A-Za-z]{2}$/, String.trim(country_code))

  defp valid_country_code?(_country_code), do: false

  defp configured? do
    Application.get_env(:mcp, :llm_request) != nil or
      Application.get_env(:mcp, :openrouter_api_key) not in [nil, ""]
  end
end
