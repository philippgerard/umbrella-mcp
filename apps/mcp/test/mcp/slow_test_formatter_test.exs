defmodule Mcp.SlowTestFormatterTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mcp.SlowTestFormatter

  defp finished(name, time) do
    {:test_finished,
     %ExUnit.Test{
       name: name,
       module: __MODULE__,
       time: time,
       tags: %{file: Path.join(File.cwd!(), "test/mcp/sample_test.exs"), line: 7}
     }}
  end

  test "prints the slowest tests, slowest first, when the suite ends" do
    {:ok, state} = SlowTestFormatter.init([])

    state =
      for {name, time} <- [{:"test quick", 1_200}, {:"test slow", 61_250_000}], reduce: state do
        state ->
          {:noreply, state} = SlowTestFormatter.handle_cast(finished(name, time), state)
          state
      end

    {:noreply, ^state} = SlowTestFormatter.handle_cast({:module_started, %{}}, state)

    output =
      capture_io(fn ->
        assert {:noreply, ^state} =
                 SlowTestFormatter.handle_cast({:suite_finished, %{run: 1}}, state)
      end)

    assert [_blank, header, slow, quick, ""] = String.split(output, "\n")
    assert header == "Slowest 2 tests (without trace mode):"

    assert slow ==
             "  61250.0ms Mcp.SlowTestFormatterTest test slow [test/mcp/sample_test.exs:7]"

    assert quick ==
             "  1.2ms Mcp.SlowTestFormatterTest test quick [test/mcp/sample_test.exs:7]"
  end

  test "lists at most ten tests" do
    tests = for n <- 1..25, do: {n * 1000, __MODULE__, :"test #{n}", "test/a_test.exs", n}
    report = SlowTestFormatter.report(tests)

    assert report =~ "Slowest 10 tests"
    assert report =~ "  25.0ms Mcp.SlowTestFormatterTest test 25 [test/a_test.exs:25]"
    assert report =~ "test 16 "
    refute report =~ "test 15 "
  end
end
