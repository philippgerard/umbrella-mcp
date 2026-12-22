defmodule Mcp.TailscaleWatchdogTest do
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../../..", __DIR__)
  @watchdog Path.join(@repo_root, "tailscale/watchdog.sh")
  @compose Path.join(@repo_root, "docker-compose.yml")

  @positive_integer_settings ~w(
    MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS
    MCP_TS_WATCHDOG_INTERVAL_SECONDS
    MCP_TS_WATCHDOG_FAILURE_THRESHOLD
    MCP_TS_WATCHDOG_WINDOW_SECONDS
    MCP_TS_WATCHDOG_DERP_THRESHOLD
    MCP_TS_WATCHDOG_ENDPOINT_TIMEOUT_THRESHOLD
  )
  @health_url "http://daemon.watchdog.invalid/healthz"
  @console_url "http://console.watchdog.invalid/healthz"
  @serve_target "http://console.watchdog.invalid"

  test "watchdog shell is syntactically valid" do
    assert {"", 0} = System.cmd("/bin/sh", ["-n", @watchdog], stderr_to_stdout: true)
  end

  test "compose wires health signals to an unless-stopped watchdog" do
    compose = File.read!(@compose)

    assert compose =~ ~s(entrypoint: ["/bin/sh", "/config/watchdog.sh"])
    assert compose =~ ~s(TS_AUTH_ONCE: "true")
    assert compose =~ ~s(TS_ENABLE_HEALTH_CHECK: "true")
    assert compose =~ ~s(TS_LOCAL_ADDR_PORT: "127.0.0.1:9002")
    assert compose =~ "./tailscale/watchdog.sh:/config/watchdog.sh:ro"
    assert compose =~ "tailscale serve status --json"
    assert compose =~ "restart: unless-stopped"
  end

  @tag :tmp_dir
  @tag timeout: 10_000
  test "invalid positive-integer settings exit 64 and identify the setting", %{
    tmp_dir: tmp_dir
  } do
    fixture = watchdog_fixture!(tmp_dir)

    for setting <- @positive_integer_settings,
        value <- ["0", "not-a-number"] do
      assert {output, 64} =
               System.cmd("/bin/sh", [@watchdog],
                 env: fixture.env |> Map.put(setting, value) |> Map.to_list(),
                 stderr_to_stdout: true
               )

      assert output =~ setting
    end

    refute File.exists?(fixture.containerboot_events)
  end

  @tag :tmp_dir
  @tag timeout: 10_000
  test "a successful full probe resets prior HTTP failures before later recovery", %{
    tmp_dir: tmp_dir
  } do
    fixture = watchdog_fixture!(tmp_dir, "reset")

    assert {_output, 0} = run_watchdog(fixture)
    assert read_lines(fixture.containerboot_events) == ["START", "TERM"]

    assert read_lines(fixture.wget_log) == [
             @health_url,
             @health_url,
             @console_url,
             @health_url,
             @health_url
           ]

    assert read_lines(fixture.tailscale_log) == ["serve status --json"]
  end

  @tag :tmp_dir
  @tag timeout: 10_000
  test "missing configured Serve target reaches the threshold after successful HTTP probes", %{
    tmp_dir: tmp_dir
  } do
    fixture = watchdog_fixture!(tmp_dir, "missing_serve_target")

    assert {_output, 0} = run_watchdog(fixture)
    assert read_lines(fixture.containerboot_events) == ["START", "TERM"]

    assert read_lines(fixture.wget_log) == [
             @health_url,
             @console_url,
             @health_url,
             @console_url
           ]

    assert read_lines(fixture.tailscale_log) ==
             List.duplicate("serve status --json", 2)
  end

  @tag :tmp_dir
  test "missing DERP peer noise alone does not request a restart", %{tmp_dir: tmp_dir} do
    log_path = Path.join(tmp_dir, "peer-only.log")

    File.write!(
      log_path,
      Enum.map_join(1..5, "\n", fn _ ->
        "magicsock: derp-4 does not know about peer [peer], removing route"
      end)
    )

    assert {_output, 0} = evaluate(log_path, derp_threshold: 3)
  end

  @tag :tmp_dir
  test "missing DERP peer burst plus Console timeout requests a restart", %{tmp_dir: tmp_dir} do
    log_path = Path.join(tmp_dir, "combined-failure.log")

    peer_errors =
      Enum.map_join(1..3, "\n", fn _ ->
        "magicsock: derp-4 does not know about peer [peer], removing route"
      end)

    File.write!(
      log_path,
      peer_errors <>
        "\nCreateEndpoint error for 100.64.0.1:50000 -> 100.64.0.2:443: operation timed out"
    )

    assert {output, 75} = evaluate(log_path, derp_threshold: 3)
    assert output =~ "missing-peer relay errors followed by a Console endpoint timeout"
  end

  @tag :tmp_dir
  test "repeated Console endpoint timeouts request a restart without DERP noise", %{
    tmp_dir: tmp_dir
  } do
    log_path = Path.join(tmp_dir, "endpoint-timeouts.log")

    File.write!(
      log_path,
      Enum.map_join(1..2, "\n", fn port ->
        "CreateEndpoint error for 100.64.0.1:#{50_000 + port} -> 100.64.0.2:443: operation timed out"
      end)
    )

    assert {output, 75} = evaluate(log_path, endpoint_threshold: 2)
    assert output =~ "2 Console endpoint timeouts"
  end

  @tag :tmp_dir
  @tag timeout: 10_000
  test "wrapper terminates containerboot when the log classifier requests recovery", %{
    tmp_dir: tmp_dir
  } do
    containerboot = Path.join(tmp_dir, "containerboot")
    tailscale = Path.join(tmp_dir, "tailscale")

    File.write!(containerboot, """
    #!/bin/sh
    trap 'exit 0' TERM
    while :; do sleep 1; done
    """)

    File.write!(tailscale, """
    #!/bin/sh
    printf '%s\n' \\
      'magicsock: derp-4 does not know about peer [peer], removing route' \\
      'magicsock: derp-4 does not know about peer [peer], removing route' \\
      'magicsock: derp-4 does not know about peer [peer], removing route' \\
      'CreateEndpoint error for 100.64.0.1:50000 -> 100.64.0.2:443: operation timed out'
    """)

    File.chmod!(containerboot, 0o755)
    File.chmod!(tailscale, 0o755)

    assert {output, 0} =
             System.cmd("/bin/sh", [@watchdog],
               env: [
                 {"MCP_TS_CONTAINERBOOT_BIN", containerboot},
                 {"MCP_TS_TAILSCALE_BIN", tailscale},
                 {"MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS", "5"},
                 {"MCP_TS_WATCHDOG_DERP_THRESHOLD", "3"}
               ],
               stderr_to_stdout: true
             )

    assert output =~ "requesting container restart"
  end

  @tag :tmp_dir
  @tag timeout: 10_000
  test "wrapper preserves an unexpected containerboot exit status", %{tmp_dir: tmp_dir} do
    containerboot = Path.join(tmp_dir, "containerboot")
    tailscale = Path.join(tmp_dir, "tailscale")

    File.write!(containerboot, """
    #!/bin/sh
    exit 42
    """)

    File.write!(tailscale, """
    #!/bin/sh
    exit 0
    """)

    File.chmod!(containerboot, 0o755)
    File.chmod!(tailscale, 0o755)

    # Keep the grace longer than the healthy teardown bound, but short enough
    # that a regression retaining the detached sleep's output pipe fails this
    # test without leaving a long-lived OS child behind.
    {elapsed_us, result} =
      :timer.tc(fn ->
        System.cmd("/bin/sh", [@watchdog],
          env: [
            {"MCP_TS_CONTAINERBOOT_BIN", containerboot},
            {"MCP_TS_TAILSCALE_BIN", tailscale},
            {"MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS", "5"}
          ],
          stderr_to_stdout: true
        )
      end)

    assert {_output, 42} = result

    assert elapsed_us < 4_000_000,
           "wrapper teardown took #{div(elapsed_us, 1_000)}ms; a process retained its output pipe"
  end

  defp watchdog_fixture!(tmp_dir, scenario \\ "reset") do
    bin_dir = Path.join(tmp_dir, "bin")
    File.mkdir_p!(bin_dir)

    containerboot = Path.join(bin_dir, "containerboot")
    tailscale = Path.join(bin_dir, "tailscale")
    wget = Path.join(bin_dir, "wget")
    sleep = Path.join(bin_dir, "sleep")
    timeout = Path.join(bin_dir, "timeout")
    containerboot_events = Path.join(tmp_dir, "containerboot-events")
    wget_log = Path.join(tmp_dir, "wget.log")
    wget_state = Path.join(tmp_dir, "wget-state")
    tailscale_log = Path.join(tmp_dir, "tailscale.log")

    write_executable!(containerboot, """
    #!/bin/sh
    watchdog_deadline_pid=

    finish_on_term() {
      if [ -n "$watchdog_deadline_pid" ]; then
        kill "$watchdog_deadline_pid" 2>/dev/null || true
        wait "$watchdog_deadline_pid" 2>/dev/null || true
      fi

      printf 'TERM\\n' >> "$WATCHDOG_CONTAINERBOOT_EVENTS"
      exit 0
    }

    trap finish_on_term TERM INT
    printf 'START\\n' >> "$WATCHDOG_CONTAINERBOOT_EVENTS"
    /bin/sleep 5 &
    watchdog_deadline_pid=$!
    wait "$watchdog_deadline_pid"
    printf 'DEADLINE\\n' >> "$WATCHDOG_CONTAINERBOOT_EVENTS"
    exit 97
    """)

    write_executable!(tailscale, """
    #!/bin/sh
    case "$*" in
      "debug daemon-logs")
        exit 0
        ;;
      "serve status --json")
        printf '%s\\n' "$*" >> "$WATCHDOG_TAILSCALE_LOG"

        case "$WATCHDOG_SCENARIO" in
          reset)
            printf '{"target":"%s"}\\n' "$MCP_TS_WATCHDOG_SERVE_TARGET"
            ;;
          missing_serve_target)
            printf '%s\\n' '{"target":"http://other.watchdog.invalid"}'
            ;;
          *)
            exit 2
            ;;
        esac
        ;;
      *)
        exit 2
        ;;
    esac
    """)

    write_executable!(wget, """
    #!/bin/sh
    watchdog_url=

    for watchdog_arg in "$@"; do
      watchdog_url=$watchdog_arg
    done

    printf '%s\\n' "$watchdog_url" >> "$WATCHDOG_WGET_LOG"

    watchdog_call=0

    if [ -r "$WATCHDOG_WGET_STATE" ]; then
      IFS= read -r watchdog_call < "$WATCHDOG_WGET_STATE"
    fi

    watchdog_call=$((watchdog_call + 1))
    printf '%s\\n' "$watchdog_call" > "$WATCHDOG_WGET_STATE"

    case "$WATCHDOG_SCENARIO:$watchdog_call" in
      reset:1|reset:4|reset:5)
        exit 1
        ;;
      *)
        exit 0
        ;;
    esac
    """)

    write_executable!(sleep, """
    #!/bin/sh
    /bin/sleep 0.05
    """)

    write_executable!(timeout, """
    #!/bin/sh
    shift
    exec "$@"
    """)

    env = %{
      "PATH" => bin_dir <> ":" <> (System.get_env("PATH") || "/usr/bin:/bin"),
      "MCP_TS_CONTAINERBOOT_BIN" => containerboot,
      "MCP_TS_TAILSCALE_BIN" => tailscale,
      "MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS" => "1",
      "MCP_TS_WATCHDOG_INTERVAL_SECONDS" => "1",
      "MCP_TS_WATCHDOG_FAILURE_THRESHOLD" => "2",
      "MCP_TS_WATCHDOG_WINDOW_SECONDS" => "60",
      "MCP_TS_WATCHDOG_DERP_THRESHOLD" => "12",
      "MCP_TS_WATCHDOG_ENDPOINT_TIMEOUT_THRESHOLD" => "3",
      "MCP_TS_WATCHDOG_HEALTH_URL" => @health_url,
      "MCP_TS_WATCHDOG_CONSOLE_URL" => @console_url,
      "MCP_TS_WATCHDOG_SERVE_TARGET" => @serve_target,
      "WATCHDOG_SCENARIO" => scenario,
      "WATCHDOG_CONTAINERBOOT_EVENTS" => containerboot_events,
      "WATCHDOG_WGET_LOG" => wget_log,
      "WATCHDOG_WGET_STATE" => wget_state,
      "WATCHDOG_TAILSCALE_LOG" => tailscale_log
    }

    %{
      env: env,
      containerboot_events: containerboot_events,
      wget_log: wget_log,
      tailscale_log: tailscale_log
    }
  end

  defp write_executable!(path, contents) do
    File.write!(path, contents)
    File.chmod!(path, 0o755)
  end

  defp run_watchdog(fixture) do
    System.cmd("/bin/sh", [@watchdog],
      env: Map.to_list(fixture.env),
      stderr_to_stdout: true
    )
  end

  defp read_lines(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
  end

  defp evaluate(path, opts) do
    env = [
      {"MCP_TS_WATCHDOG_DERP_THRESHOLD", to_string(opts[:derp_threshold] || 12)},
      {"MCP_TS_WATCHDOG_ENDPOINT_TIMEOUT_THRESHOLD", to_string(opts[:endpoint_threshold] || 3)}
    ]

    System.cmd("/bin/sh", [@watchdog, "--evaluate-log", path],
      env: env,
      stderr_to_stdout: true
    )
  end
end
