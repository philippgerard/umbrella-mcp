defmodule Mcp.Environment.LocationProvider do
  @moduledoc """
  CalDAV-derived future location evidence as an independent scheduled data
  source. It updates Environment's stored location timeline without fetching
  weather, and reports failures separately from the Weather source.
  """

  @behaviour Mcp.Provider

  alias Mcp.Environment.Home
  alias Mcp.Environment.LocationBackfill
  alias Mcp.Provider

  @impl true
  def group, do: Provider.group(:other)

  @impl true
  def mcp, do: "environment"

  @impl true
  def id, do: "location-forecast"

  @impl true
  def source do
    state = Mcp.Environment.get_sync_state("location")
    enabled = Application.get_env(:mcp, :environment_sync_enabled, false)
    home = Home.account_label()
    days_back = Application.get_env(:mcp, :environment_reconcile_days_back, 7)
    days_forward = Application.get_env(:mcp, :environment_reconcile_days_forward, 4)

    %{
      mcp: mcp(),
      id: id(),
      name: "Location forecast",
      blurb: "Calendar evidence updates the stored location timeline independently of Weather.",
      source_type: :scheduled_sync,
      configured: configured?(home),
      enabled: enabled,
      schedule: "every 6 hours",
      direction: :inbound,
      status_tracked: true,
      account: home,
      last_run_at: state |> state_value(:last_run_at) |> Provider.ms_to_s(),
      last_success_at: state |> state_value(:last_success_at) |> Provider.ms_to_s(),
      last_error: state_value(state, :last_error),
      last_outcome: last_outcome(state),
      details:
        Enum.reject(
          [
            %{label: "window", value: "#{days_back}d back · today · #{days_forward}d ahead"},
            backfill_detail(),
            backfill_error_detail()
          ],
          &is_nil/1
        ),
      manage_url: "/inspector?view=records&context=environment&collection=location_hours",
      manage_label: "view locations"
    }
  end

  # The historical backfill shares this source's window and its CalDAV
  # credentials, so it belongs on this card rather than one of its own. It runs
  # unattended for days, and without a line here its cursor and its fabricated
  # windows are only visible from IEx.
  defp backfill_detail do
    case LocationBackfill.progress() do
      %{"state" => "not_configured"} ->
        nil

      %{"state" => "invalid"} ->
        %{label: "history backfill", value: "invalid floor"}

      %{"state" => state, "floor" => floor, "cursor" => cursor} = progress ->
        %{
          label: "history backfill",
          value:
            "#{state} · #{floor} → #{cursor}" <>
              fallbacks(progress["fallback_chunks"], progress["last_fallback_window"])
        }
    end
  end

  defp fallbacks(count, window) when is_integer(count) and count > 0 and is_binary(window),
    do: " · #{count} window(s) unresolved, last #{window}"

  defp fallbacks(count, _window) when is_integer(count) and count > 0,
    do: " · #{count} window(s) unresolved"

  defp fallbacks(_count, _window), do: ""

  # Which window is stuck, or which one was fabricated, is the whole reason to
  # look at this card. Reporting only that something is wrong leaves the operator
  # with nowhere to go but the logs.
  defp backfill_error_detail do
    case LocationBackfill.progress() do
      %{"last_error" => error} when is_binary(error) and error != "" ->
        %{label: "history backfill error", value: truncate(error)}

      _ ->
        nil
    end
  end

  # Bounded on characters rather than bytes: an inspected reason or an exception
  # message can carry multibyte text, and splitting one mid-character produces
  # invalid UTF-8 exactly where the operator is trying to read a diagnostic.
  defp truncate(value) do
    if String.length(value) > 300, do: String.slice(value, 0, 300) <> "…", else: value
  end

  defp configured?(home) do
    not is_nil(home) and
      present?(Application.get_env(:mcp, :caldav_base_url)) and
      present?(Application.get_env(:mcp, :caldav_username)) and
      present?(Application.get_env(:mcp, :caldav_password))
  end

  defp state_value(nil, _field), do: nil
  defp state_value(state, field), do: Map.get(state, field)

  defp last_outcome(nil), do: :unknown

  defp last_outcome(state) do
    error = state_value(state, :last_error)
    row_count = state_value(state, :last_row_count)

    cond do
      error in [nil, ""] and is_integer(state_value(state, :last_run_at)) -> :ok
      is_binary(error) and error != "" and is_integer(row_count) and row_count > 0 -> :partial
      is_binary(error) and error != "" -> :failed
      true -> :unknown
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false
end
