defmodule Mcp.Email.VaultIngestWorker do
  @moduledoc """
  Scheduled vault-ingest sweep (Oban cron): document attachments in the
  owner-configured IMAP folder flow into the documents vault. Self-gates — a
  no-op unless IMAP is configured AND `:email_vault_ingest_mailbox` is set.
  Read-only on the mailbox (EXAMINE; the swept-message log provides
  idempotency, and the vault's sha256 dedup backstops it). `unique` prevents a
  slow mailbox from overlapping the next tick; failures simply retry at the
  next scheduled run.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 600, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  require Logger

  @impl Oban.Worker
  def perform(_job), do: perform_sweep(System.monotonic_time(:millisecond))

  defp perform_sweep(started_ms) do
    case sweep() do
      :not_configured ->
        :ok

      {:ok, %{"new_messages" => 0}} ->
        :ok

      {:ok, summary} ->
        Logger.info("email vault-ingest sweep: #{inspect(summary)}")
        :ok

      {:error, msg} ->
        error = diagnostic_error(msg)
        record_diagnostic(error, started_ms)
        Logger.warning("email vault-ingest sweep failed (#{error.kind})")
        :ok
    end
  rescue
    exception ->
      record_failure(exception, started_ms)
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      record_failure(reason, started_ms)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp sweep do
    case Application.get_env(:mcp, :email_vault_ingest_sweeper) do
      sweeper when is_function(sweeper, 0) -> sweeper.()
      _ -> Mcp.Email.sweep_vault_ingest()
    end
  end

  defp record_failure(reason, started_ms) do
    record_diagnostic(diagnostic_error(reason), started_ms)
  end

  defp record_diagnostic(error, started_ms) do
    occurred_at = System.system_time(:millisecond)

    persist_failure(%{
      mcp: "email",
      source_id: "vault-ingest",
      resource: "mailbox_sweep",
      outcome: "failed",
      summary: "Email vault-ingest sweep failed",
      errors: [error],
      row_count: nil,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: occurred_at
    })
  rescue
    _ -> :ok
  end

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp diagnostic_error(%{__struct__: module}) when is_atom(module) do
    %{
      phase: "mailbox_sweep",
      kind: "unexpected_exception",
      code: inspect(module),
      message: "Email vault-ingest worker crashed",
      retryable: true
    }
  end

  defp diagnostic_error(reason) do
    text = reason_text(reason)
    kind = diagnostic_kind(text)

    %{
      phase: "mailbox_sweep",
      kind: kind,
      message: diagnostic_message(kind),
      http_status: http_status(text),
      retryable: kind != "authentication"
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp diagnostic_kind(text) do
    downcased = String.downcase(text)

    cond do
      String.contains?(downcased, "auth") or String.contains?(downcased, "login") ->
        "authentication"

      String.contains?(downcased, "timeout") ->
        "timeout"

      String.contains?(downcased, "mailbox") or String.contains?(downcased, "folder") ->
        "mailbox_unavailable"

      String.contains?(downcased, "closed") or String.contains?(downcased, "connect") ->
        "transport"

      true ->
        "imap_error"
    end
  end

  defp diagnostic_message("authentication"), do: "IMAP authentication failed"
  defp diagnostic_message("timeout"), do: "IMAP request timed out"
  defp diagnostic_message("mailbox_unavailable"), do: "Configured IMAP mailbox is unavailable"
  defp diagnostic_message("transport"), do: "IMAP connection failed"
  defp diagnostic_message(_kind), do: "IMAP vault-ingest sweep failed"

  defp http_status(text) do
    case Regex.run(~r/(?:HTTP\s*)?(\d{3})/, text) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(%{message: message}) when is_binary(message), do: message
  defp reason_text(_reason), do: "unknown IMAP error"
end
