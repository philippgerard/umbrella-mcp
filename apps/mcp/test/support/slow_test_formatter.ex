defmodule Mcp.SlowTestFormatter do
  @moduledoc """
  ExUnit formatter that prints the slowest tests of a run when the run ends.

  `mix test --slowest N` prints the same list, but it switches ExUnit into
  trace mode, which runs one test at a time and removes every test timeout.
  This formatter only listens to the run, so concurrency and timeouts stay as
  they are. `test_helper.exs` adds it on CI, where a test that nears its time
  limit should be visible in the log.
  """
  use GenServer

  @count 10

  @impl true
  def init(_opts), do: {:ok, []}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{} = test}, tests) do
    {:noreply, [{test.time, test.module, test.name, test.tags[:file], test.tags[:line]} | tests]}
  end

  def handle_cast({:suite_finished, _times}, tests) do
    IO.puts(report(tests))
    {:noreply, tests}
  end

  def handle_cast(_event, tests), do: {:noreply, tests}

  @doc """
  The report for recorded tests, each `{microseconds, module, name, file, line}`:
  the #{@count} slowest, slowest first.
  """
  @spec report([{non_neg_integer(), module(), atom(), String.t(), integer()}]) ::
          String.t()
  def report(tests) do
    lines =
      tests
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.take(@count)
      |> Enum.map(fn {time, module, name, file, line} ->
        "  #{Float.round(time / 1000, 1)}ms #{inspect(module)} #{name} " <>
          "[#{Path.relative_to_cwd(file)}:#{line}]"
      end)

    Enum.join(["", "Slowest #{length(lines)} tests (without trace mode):" | lines], "\n")
  end
end
