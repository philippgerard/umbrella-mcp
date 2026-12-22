defmodule Mcp.Inspector.Connection do
  @moduledoc false

  alias Exqlite.Sqlite3

  @default_timeout 2_000

  @doc false
  def run(database, fun, opts \\ []) when is_binary(database) and is_function(fun, 1) do
    timeout = timeout(opts)

    case Sqlite3.open(database, mode: :readonly) do
      {:ok, connection} ->
        try do
          timed(connection, fun, timeout)
        after
          _ = Sqlite3.close(connection)
        end

      {:error, _reason} ->
        {:error, :database_unavailable}
    end
  end

  @doc false
  def query(connection, sql, args \\ []) when is_binary(sql) and is_list(args) do
    with {:ok, statement} <- Sqlite3.prepare(connection, sql) do
      try do
        with :ok <- Sqlite3.bind(statement, args),
             {:ok, columns} <- Sqlite3.columns(connection, statement),
             {:ok, rows} <- Sqlite3.fetch_all(connection, statement) do
          {:ok, %{columns: columns, rows: rows}}
        else
          {:error, _reason} -> {:error, :query_failed}
        end
      rescue
        _ -> {:error, :query_failed}
      after
        _ = Sqlite3.release(connection, statement)
      end
    else
      {:error, _reason} -> {:error, :query_failed}
    end
  end

  defp timed(connection, fun, timeout) do
    caller = self()
    ref = make_ref()

    timer =
      spawn(fn ->
        monitor = Process.monitor(caller)

        receive do
          {:query_finished, ^ref} ->
            send(caller, {:inspector_timer_done, ref, :completed})

          {:DOWN, ^monitor, :process, ^caller, _reason} ->
            :ok
        after
          timeout ->
            interrupt_until_finished(connection, caller, monitor, ref)
        end
      end)

    result =
      try do
        fun.(connection)
      rescue
        _ -> {:error, :query_failed}
      catch
        _, _ -> {:error, :query_failed}
      end

    send(timer, {:query_finished, ref})

    receive do
      {:inspector_timer_done, ^ref, :completed} -> result
      {:inspector_timer_done, ^ref, :timed_out} -> {:error, :query_timeout}
    end
  end

  # Repeating the interrupt closes the tiny race in which the deadline lands
  # between validation and the bounded SELECT, when SQLite has no active VM to
  # interrupt yet. The connection is closed only after the query process has
  # acknowledged completion.
  defp interrupt_until_finished(connection, caller, monitor, ref) do
    _ = Sqlite3.interrupt(connection)

    receive do
      {:query_finished, ^ref} ->
        send(caller, {:inspector_timer_done, ref, :timed_out})

      {:DOWN, ^monitor, :process, ^caller, _reason} ->
        :ok
    after
      10 -> interrupt_until_finished(connection, caller, monitor, ref)
    end
  end

  defp timeout(opts) do
    configured =
      Keyword.get(
        opts,
        :timeout,
        Application.get_env(:mcp, :inspector_query_timeout_ms, @default_timeout)
      )

    if is_integer(configured), do: configured |> max(100) |> min(10_000), else: @default_timeout
  end
end
