defmodule Mcp.Approvals.Notifier do
  @moduledoc """
  Real-time owner notification for auto-executed sensitive actions (§13.5.7) — a
  non-negotiable of the delegated-execution model: the owner sees every action an
  agent takes autonomously, even though they didn't approve it. Best-effort + non
  -blocking (never slows or fails the action); the durable record is the audit
  chain. Points at `:notify_webhook_url` (NOTIFY_WEBHOOK_URL — ntfy/Telegram/etc.);
  unset ⇒ logs.
  """
  require Logger

  def auto_executed(tool, conn, row, result) do
    status =
      case result do
        {:ok, _outcome} -> "OK"
        {:error, {:send_outcome_unknown, _reason}} -> "OUTCOME UNKNOWN"
        _ -> "FAILED"
      end

    notify("[mcp] auto-exec #{status}: #{tool} by #{conn} (req #{String.slice(row.id, 0, 8)})")
  end

  def notify(text) when is_binary(text) do
    case Application.get_env(:mcp, :notify_webhook_url) do
      url when is_binary(url) and url != "" ->
        Task.start(fn -> post(url, text) end)
        :ok

      _ ->
        Logger.info(text)
        :ok
    end
  end

  defp post(url, text) do
    body = Jason.encode!(%{"text" => text, "message" => text})

    Finch.build(:post, url, [{"content-type", "application/json"}], body)
    |> Finch.request(Mcp.Finch, receive_timeout: 10_000)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
