defmodule Mcp.PublicationPrivacyTest do
  @moduledoc """
  Scans the Git-tracked publication tree and nonignored candidate files for
  high-confidence private-data leaks.

  The narrow fixture allowances below cover deterministic protocol and
  geospatial behavior that cannot be tested with redacted values. They are
  path-specific so adding a similar literal anywhere else fails this test.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../../", __DIR__)

  @coordinate_fixture_paths %{
    "apps/mcp/test/mcp/caldav_test.exs" => "public coordinate URI parsing fixture",
    "apps/mcp/test/mcp/environment_open_meteo_test.exs" =>
      "public provider request-shaping fixture",
    "apps/mcp/test/mcp/environment_sync_test.exs" =>
      "synthetic precision and geospatial reconciliation fixture"
  }

  @local_fallback_host "mcp" <> ".local"
  @private_host_fixtures %{
    {"apps/mcp_web/lib/mcp_web/console/components.ex", @local_fallback_host} =>
      "generic local-only fallback label"
  }

  @sensitive_extensions MapSet.new(~w(.db .sqlite .sqlite3 .pem .key .p12 .pfx))
  @synthetic_address_markers ["Example Street", "Example Road", "Example Avenue", "Exampleweg"]
  @reserved_phone_fixtures MapSet.new(~w(+12025550100 +12025550101 +12025550102 +12025550103))

  # The scan reads every line of the publication tree, so its duration grows
  # with the repository. It takes a few seconds locally and close to the
  # default 60 seconds on CI, where it has timed out.
  @tag timeout: 300_000
  test "publication candidates exclude obvious PII, private infrastructure, and secrets" do
    files = publication_files!()

    findings =
      files
      |> Enum.flat_map(&artifact_findings/1)
      |> Kernel.++(
        files
        |> Enum.flat_map(&text_findings/1)
        |> Enum.sort()
      )

    assert findings == [],
           "Potential private data in the publication tree:\n#{Enum.join(findings, "\n")}"
  end

  test "email scanning handles long nonmatching local parts without losing existing findings" do
    local = String.duplicate("a", 65_536)

    for line <- [local, "@!" <> local, local <> "@a.a", "@!" <> local <> "@a.a"] do
      assert add_emails(["existing finding"], "synthetic.txt", 7, line) == ["existing finding"]
    end
  end

  test "email scanning preserves adjacent matches and reserved-host allowances" do
    first = Enum.join(["one", "mail.invalid"], "@")
    second = Enum.join(["+two", "other.invalid"], "@")
    reserved = Enum.join(["owner", "EXAMPLE.ORG"], "@")
    local_test = Enum.join(["owner", "mail.test"], "@")

    for {line, emails} <- [
          {first <> second, [second, first]},
          {reserved <> second, [second]},
          {first <> ";" <> reserved <> ";" <> local_test, [first]},
          {"!" <> first <> "!", [first]}
        ] do
      expected =
        Enum.map(emails, &"synthetic.txt:7: non-reserved email address: #{&1}") ++
          ["existing finding"]

      assert add_emails(["existing finding"], "synthetic.txt", 7, line) == expected
    end
  end

  defp publication_files! do
    case System.cmd("git", ["ls-files", "-co", "--exclude-standard", "-z"],
           cd: @root,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output
        |> String.split(<<0>>, trim: true)
        |> Enum.uniq()
        |> Enum.sort()

      {output, status} ->
        flunk("git ls-files failed with status #{status}: #{output}")
    end
  end

  defp artifact_findings(path) do
    basename = Path.basename(path)
    extension = Path.extname(path)

    cond do
      basename != ".env.example" and
          (basename == ".env" or String.starts_with?(basename, ".env.")) ->
        ["#{path}: tracked environment file"]

      MapSet.member?(@sensitive_extensions, extension) ->
        ["#{path}: tracked sensitive file type #{extension}"]

      true ->
        []
    end
  end

  defp text_findings(path) do
    absolute = Path.join(@root, path)

    case File.read(absolute) do
      {:ok, text} ->
        if String.valid?(text), do: scan_lines(path, text), else: []

      {:error, reason} ->
        ["#{path}: could not read tracked file: #{inspect(reason)}"]
    end
  end

  defp scan_lines(path, text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, line_number} ->
      line_findings(path, line_number, line)
    end)
  end

  defp line_findings(path, line_number, line) do
    []
    |> add_matches(
      path,
      line_number,
      line,
      ~r/(?<![A-Z0-9_])\/(?:Users|home)\/[^\s)`'"<>]+/,
      "absolute user path"
    )
    |> add_matches(
      path,
      line_number,
      line,
      ~r/\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,}|mcpt_[A-Za-z0-9_-]{20,})\b/,
      "credential/token literal"
    )
    |> add_emails(path, line_number, line)
    |> add_private_hosts(path, line_number, line)
    |> add_coordinates(path, line_number, line)
    |> add_street_addresses(path, line_number, line)
    |> add_phone_numbers(path, line_number, line)
    |> add_owntracks_identities(path, line_number, line)
    |> add_trigger_recipients(path, line_number, line)
  end

  defp add_matches(findings, path, line_number, line, regex, label) do
    regex
    |> Regex.scan(line)
    |> Enum.map(&List.first/1)
    |> Enum.reduce(findings, fn match, acc ->
      ["#{path}:#{line_number}: #{label}: #{match}" | acc]
    end)
  end

  defp add_emails(findings, path, line_number, line) do
    if String.contains?(line, "@") do
      # Retry only at local-part boundaries; every suffix would reach the same @.
      # \G also permits the scan-resume position after an adjacent email match.
      ~r/(?:\G|(?<![A-Z0-9._%+-]))[A-Z0-9._%+-]+@([A-Z0-9.-]+\.[A-Z]{2,})/i
      |> Regex.scan(line)
      |> Enum.reject(fn [_email, host] -> reserved_email_host?(host) end)
      |> Enum.reduce(findings, fn [email, _host], acc ->
        ["#{path}:#{line_number}: non-reserved email address: #{email}" | acc]
      end)
    else
      findings
    end
  end

  defp reserved_email_host?(host) do
    host = String.downcase(host)

    host in ~w(example.com example.net example.org) or
      String.ends_with?(host, ".example") or
      String.ends_with?(host, ".test")
  end

  defp add_private_hosts(findings, path, line_number, line) do
    ~r/\b[a-z0-9][a-z0-9.-]*\.(?:ts\.net|local|lan|internal)\b/i
    |> Regex.scan(line)
    |> Enum.map(&List.first/1)
    |> Enum.reject(&Map.has_key?(@private_host_fixtures, {path, String.downcase(&1)}))
    |> Enum.reduce(findings, fn host, acc ->
      ["#{path}:#{line_number}: private-network hostname: #{host}" | acc]
    end)
  end

  defp add_coordinates(findings, path, line_number, line) do
    if Map.has_key?(@coordinate_fixture_paths, path) do
      findings
    else
      add_matches(
        findings,
        path,
        line_number,
        line,
        ~r/(?<![\d.])-?\d{1,3}\.\d{4,}\s*,\s*-?\d{1,3}\.\d{4,}(?![\d.])/,
        "exact coordinate pair"
      )
    end
  end

  defp add_street_addresses(findings, path, line_number, line) do
    address_pattern =
      ~r/(?:\b[\p{L}][\p{L} .’'-]*(?:straße|strasse|gasse|weg|allee|street|road|avenue|boulevard|lane)\s+\d+\b|\b\d+\s+[\p{L}][\p{L} .’'-]*(?:street|road|avenue|boulevard|lane)\b)[^\n]{0,60}\b\d{4,6}\b/iu

    if String.contains?(line, @synthetic_address_markers) do
      findings
    else
      add_matches(
        findings,
        path,
        line_number,
        line,
        address_pattern,
        "street and postal address"
      )
    end
  end

  defp add_phone_numbers(findings, path, line_number, line) do
    ~r/(?<![\w])(?:\+|00)[1-9][\d ()-]{6,}\d(?![\w])/
    |> Regex.scan(line)
    |> Enum.map(&List.first/1)
    |> Enum.reject(fn phone ->
      normalized =
        phone
        |> String.replace(~r/[^\d+]/, "")
        |> String.replace_leading("00", "+")

      MapSet.member?(@reserved_phone_fixtures, normalized)
    end)
    |> Enum.reduce(findings, fn phone, acc ->
      ["#{path}:#{line_number}: non-reserved phone number: #{phone}" | acc]
    end)
  end

  defp add_owntracks_identities(findings, path, line_number, line) do
    ~r{owntracks/([a-z0-9_-]+)/}i
    |> Regex.scan(line)
    |> Enum.reject(fn [_topic, identity] ->
      String.starts_with?(String.downcase(identity), ["example-", "test-"])
    end)
    |> Enum.reduce(findings, fn [topic, _identity], acc ->
      ["#{path}:#{line_number}: owner-like OwnTracks identity: #{topic}" | acc]
    end)
  end

  defp add_trigger_recipients(findings, path, line_number, line) do
    if String.starts_with?(path, "apps/mcp/priv/repos/triggers/migrations/") do
      findings
      |> add_matches(
        path,
        line_number,
        line,
        ~r/\b(?:Send|deliver)\s+\p{Lu}[\p{L}'-]{2,}\b/u,
        "hard-coded automation recipient"
      )
      |> add_matches(
        path,
        line_number,
        line,
        ~r/\bConfirm\b[^.!?]{0,120}\bwith\s+\p{Lu}[\p{L}'-]{2,}\b/u,
        "hard-coded confirmation recipient"
      )
    else
      findings
    end
  end
end
