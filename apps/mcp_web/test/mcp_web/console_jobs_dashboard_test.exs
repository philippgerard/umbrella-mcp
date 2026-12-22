defmodule McpWeb.Console.JobsDashboardTest do
  @moduledoc """
  The Console's job-queue page.

  LiveDashboard has no Oban page and no Oban telemetry is wired into it, so
  before this route there was no way to see a queue at all — which is how an
  orphaned `executing` job could wedge the serial `health_projection` queue
  unnoticed while every other queue kept running.

  These tests pin what the suite can hold honestly: the route is mounted behind
  Console auth like every other Console surface, and the nav links to it in the
  requested position.

  The dashboard's own rendering is deliberately not asserted here. It needs a
  fully running Oban — `Oban.Met` and `Oban.Sonar` — while the suite runs Oban
  in `testing: :manual` on purpose, and starting real queues and the cron
  scheduler for one page test would trade a large blast radius for a small
  assertion. The render is verified against a booted application instead.
  """

  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest, only: [render_component: 2]

  @endpoint McpWeb.ConsoleEndpoint

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Oban, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "the jobs dashboard route is mounted on the Console endpoint" do
    assert Enum.any?(
             McpWeb.ConsoleRouter.__routes__(),
             &(&1.path == "/oban" and &1.verb == :get)
           )
  end

  test "the jobs dashboard is not reachable without a Console session" do
    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{})
      |> get("/oban")

    # Same boundary as every other Console surface: no session, no page.
    assert conn.status in [302, 401, 403]
    refute conn.status == 200
  end

  test "the dashboard is read-only, so no job mutation bypasses the approval gate" do
    # Retrying a Cron RunJob re-runs its bound action and retrying a Trigger
    # FireJob re-fires a rendered payload. Those are staged effects in this
    # project; a generic dashboard cannot stage anything, so it must not offer
    # them at all.
    assert McpWeb.Console.ObanResolver.resolve_access(nil) == :read_only
  end

  test "job args and meta are redacted, keeping raw payloads behind the Inspector tier" do
    job = %Oban.Job{
      args: %{"vault_title" => "Tax return 2025", "event" => %{"note" => "private"}},
      meta: %{"batch_id" => "abc"}
    }

    args = IO.iodata_to_binary(McpWeb.Console.ObanResolver.format_job_args(job))
    meta = IO.iodata_to_binary(McpWeb.Console.ObanResolver.format_job_meta(job))

    # Key names survive — they are structural and useful when reading a queue.
    assert args =~ "vault_title"
    assert args =~ "redacted"

    # Values never do.
    refute args =~ "Tax return 2025"
    refute args =~ "private"
    refute meta =~ "abc"
  end

  test "an empty arg map leaks nothing and does not crash the formatter" do
    empty = %Oban.Job{args: %{}, meta: %{}}

    assert IO.iodata_to_binary(McpWeb.Console.ObanResolver.format_job_args(empty)) == "%{}"
    assert IO.iodata_to_binary(McpWeb.Console.ObanResolver.format_job_meta(empty)) == "%{}"
  end

  test "the Console nav links to the jobs page, above system" do
    html =
      render_component(&McpWeb.Console.Components.console_layout/1,
        active: :settings,
        flash: %{},
        inner_block: [%{inner_block: fn _, _ -> "" end}]
      )

    assert html =~ ~s|href="/oban"|

    # Ordering is the ask: jobs sits above system in the sidebar.
    [{jobs_at, _}] = Regex.run(~r|href="/oban"|, html, return: :index)
    [{system_at, _}] = Regex.run(~r|href="/dashboard"|, html, return: :index)
    assert jobs_at < system_at
  end
end
