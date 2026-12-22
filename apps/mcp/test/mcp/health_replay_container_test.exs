defmodule Mcp.Health.Replay.ContainerTest do
  use ExUnit.Case, async: true

  test "Compose keeps the one-shot replay inert and privilege-minimal" do
    compose = File.read!(repo_path("docker-compose.yml"))
    replay = service_block(compose)

    assert replay =~ "profiles: [health-replay]"
    assert replay =~ "image: mcp-umbrella-health-replay:${VCS_REF:-unknown}"
    assert replay =~ "target: health-replay"
    assert replay =~ "umbrella-data:/source:ro"
    assert replay =~ "network_mode: none"
    assert replay =~ "read_only: true"
    assert replay =~ ~s(user: "65534:0")
    assert replay =~ "cap_drop: [ALL]"
    assert replay =~ "no-new-privileges:true"
    assert replay =~ "restart: \"no\""
    assert replay =~ "pids_limit: 256"
    assert replay =~ "mem_limit: 10g"
    assert replay =~ "oom_score_adj: 1000"
    assert replay =~ "size=8589934592,mode=0700,uid=65534,gid=0"
    assert replay =~ "TMPDIR: /work"
    assert replay =~ "SQLITE_TMPDIR: /work"
    assert replay =~ "MCP_HEALTH_REPLAY_EXPECTED_REVISION: ${VCS_REF:-unknown}"
    assert replay =~ "ERL_LIBS: /app/_build/prod/lib"
    refute replay =~ "depends_on:"
    refute replay =~ "SECRET_KEY_BASE"
    refute replay =~ "CLIENT_SECRET"
    refute replay =~ "API_KEY"
  end

  test "the dedicated image binds provenance and cannot start the release" do
    dockerfile = File.read!(repo_path("Dockerfile"))
    target = docker_target(dockerfile)

    assert target =~ "FROM build-tools AS health-replay"
    assert target =~ ~s(LABEL org.opencontainers.image.revision="${VCS_REF}")
    assert target =~ "COPY --from=provenance /gitsha /builttime /app/"
    assert target =~ "WORKDIR /app/apps/mcp"
    assert target =~ ~s(USER nobody)

    assert target =~
             ~s(ENTRYPOINT ["/usr/local/bin/health-replay-entrypoint"])

    assert target =~ "CMD []"

    refute target =~ ~s(CMD ["/app/bin/mcp", "start"])
  end

  test "entrypoint loads only precompiled code and defaults to a failing invocation" do
    entrypoint = File.read!(repo_path("scripts/health-replay-entrypoint"))

    assert entrypoint =~ ~s(: "${ERL_LIBS:?ERL_LIBS is required}")
    assert entrypoint =~ "Mcp.Health.Replay.ProductionCLI.main(System.argv())"
    assert entrypoint =~ "System.halt(status)"
    assert entrypoint =~ "timeout --foreground --signal=TERM --kill-after=30s 7200s"
    assert entrypoint =~ "production_replay_timeout"
    refute entrypoint =~ "deps.get"
    refute entrypoint =~ "curl"
    refute entrypoint =~ "wget"
  end

  test "the production task never loads normal credential-bearing runtime config" do
    task =
      File.read!(repo_path("apps/mcp/lib/mix/tasks/mcp.health.replay.production.ex"))

    assert task =~ ~s(@requirements [])
    refute task =~ ~s(@requirements ["app.config"])
  end

  test "operator wrapper refuses dirty candidates and binds the built image revision" do
    wrapper = File.read!(repo_path("scripts/run-health-replay"))

    assert wrapper =~ "git status --porcelain=v1 --untracked-files=normal"
    assert wrapper =~ "candidate worktree must be clean"
    assert wrapper =~ "export VCS_REF=\"$revision\""
    assert wrapper =~ ~s([ -n "$project_name" ] || die "--project-name is required")
    assert wrapper =~ ~s(docker compose -p "$project_name" ps -q umbrella)
    assert wrapper =~ "existing umbrella service is unavailable in this Compose project"
    assert wrapper =~ "git archive --format=tar \"$revision\""
    assert wrapper =~ "--target health-replay"
    assert wrapper =~ "--tag \"$image_ref\""
    assert wrapper =~ "docker image inspect"
    assert wrapper =~ "candidate image revision mismatch"

    assert wrapper =~
             ~s(docker compose -p "$project_name" --profile health-replay run --rm --no-deps health-replay)
  end

  test "operator wrapper requires a valid explicit Compose project" do
    wrapper = repo_path("scripts/run-health-replay")

    {missing_output, missing_status} =
      System.cmd(wrapper, ["--as-of", "2026-08-01T12:00:00Z", "--timezone", "Europe/Berlin"],
        stderr_to_stdout: true
      )

    assert missing_status == 1
    assert missing_output == "health replay: --project-name is required\n"

    {malformed_output, malformed_status} =
      System.cmd(
        wrapper,
        [
          "--project-name",
          "../wrong",
          "--as-of",
          "2026-08-01T12:00:00Z",
          "--timezone",
          "Europe/Berlin"
        ],
        stderr_to_stdout: true
      )

    assert malformed_status == 1
    assert malformed_output == "health replay: --project-name is malformed\n"
  end

  test "manual Docker contexts also exclude ignored local artifacts" do
    dockerignore = File.read!(repo_path(".dockerignore"))

    for pattern <-
          ~w(**/tmp/ **/cover/ **/doc/ **/.fetch **/*.tar *.db-* *.sqlite *.sqlite-* *.sqlite3 *.sqlite3-*) do
      assert pattern in String.split(dockerignore)
    end
  end

  defp service_block(compose) do
    [_, after_service] = String.split(compose, "\n  health-replay:\n", parts: 2)
    [block, _rest] = String.split(after_service, "\nnetworks:\n", parts: 2)
    block
  end

  defp docker_target(dockerfile) do
    [_, after_target] = String.split(dockerfile, "FROM build-tools AS health-replay", parts: 2)
    [target, _rest] = String.split(after_target, "\n# ── runtime image", parts: 2)
    "FROM build-tools AS health-replay" <> target
  end

  defp repo_path(filename), do: Path.expand("../../../../#{filename}", __DIR__)
end
