defmodule Mcp.Security.StepUpChallengesTest do
  use ExUnit.Case, async: true

  alias Mcp.Security.StepUpChallenges

  setup do
    clock = start_supervised!({Agent, fn -> 1_000 end})

    server =
      start_supervised!(
        {StepUpChallenges,
         name: nil, clock: fn -> Agent.get(clock, & &1) end, console_login_capacity: 1}
      )

    %{clock: clock, server: server, session_id: "session-0123456789abcdef"}
  end

  test "issues 32 random bytes and stores only the sanitized Inspector return path", ctx do
    assert {:ok, first} =
             StepUpChallenges.issue(
               ctx.server,
               ctx.session_id,
               :inspector,
               "/inspector/health?collection=vitals"
             )

    assert byte_size(first.challenge) == 32
    assert first.expires_at_ms == 121_000
    assert first.return_to == "/inspector/health?collection=vitals"

    assert {:ok, unsafe} =
             StepUpChallenges.issue(
               ctx.server,
               "other-session-0123456789",
               :inspector,
               "https://evil.example/inspector"
             )

    assert unsafe.return_to == "/inspector"
  end

  test "a newer challenge replaces the prior challenge for one session and purpose", ctx do
    {:ok, first} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector/food")

    {:ok, second} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector/bank")

    refute first.challenge == second.challenge

    assert {:ok, consumed} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)

    assert consumed.challenge == second.challenge
    assert consumed.return_to == "/inspector/bank"

    assert {:error, :not_found} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)
  end

  test "wrong-session consumption cannot take the bound session's challenge", ctx do
    {:ok, issued} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector")

    assert {:error, :not_found} =
             StepUpChallenges.consume(
               ctx.server,
               "wrong-session-0123456789",
               :inspector
             )

    assert {:ok, consumed} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)

    assert consumed.challenge == issued.challenge
  end

  test "consume is atomic under concurrent callers", ctx do
    {:ok, _issued} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector")

    results =
      1..20
      |> Task.async_stream(
        fn _ -> StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector) end,
        max_concurrency: 20,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :not_found})) == 19
  end

  test "an expired challenge is removed before reporting expiry", ctx do
    {:ok, issued} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector")

    Agent.update(ctx.clock, fn _ -> issued.expires_at_ms end)

    assert {:error, :expired} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)

    assert {:error, :not_found} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)
  end

  test "expiry messages remove abandoned challenges without deleting replacements", ctx do
    {:ok, first} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector/first")

    {:ok, second} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector/second")

    send(ctx.server, {:expire, {ctx.session_id, :inspector}, first.challenge})
    _ = :sys.get_state(ctx.server)

    # The stale first timer is content-bound and cannot clear its replacement.
    assert {:ok, consumed} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)

    assert consumed.challenge == second.challenge

    {:ok, abandoned} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :inspector, "/inspector/abandoned")

    Agent.update(ctx.clock, fn _ -> abandoned.expires_at_ms end)
    send(ctx.server, {:expire, {ctx.session_id, :inspector}, abandoned.challenge})
    _ = :sys.get_state(ctx.server)

    assert {:error, :not_found} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :inspector)
  end

  test "login capacity is per-purpose and same-session replacement does not consume a slot",
       ctx do
    {:ok, first} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :console_login, "/")

    {:ok, replacement} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :console_login, "/")

    refute replacement.challenge == first.challenge

    assert {:error, :capacity} =
             StepUpChallenges.issue(
               ctx.server,
               "second-session-0123456789",
               :console_login,
               "/"
             )

    assert {:ok, _inspector} =
             StepUpChallenges.issue(
               ctx.server,
               "second-session-0123456789",
               :inspector,
               "/inspector"
             )
  end

  test "consuming a login challenge releases its capacity", ctx do
    {:ok, _issued} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :console_login, "/")

    assert {:ok, _consumed} =
             StepUpChallenges.consume(ctx.server, ctx.session_id, :console_login)

    assert {:ok, _next} =
             StepUpChallenges.issue(
               ctx.server,
               "second-session-0123456789",
               :console_login,
               "/"
             )
  end

  test "invalidating a login challenge releases its capacity", ctx do
    {:ok, _issued} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :console_login, "/")

    assert :ok =
             StepUpChallenges.invalidate(ctx.server, ctx.session_id, :console_login)

    assert {:ok, _next} =
             StepUpChallenges.issue(
               ctx.server,
               "second-session-0123456789",
               :console_login,
               "/"
             )
  end

  test "expiration and expired consumption release login capacity", ctx do
    {:ok, abandoned} =
      StepUpChallenges.issue(ctx.server, ctx.session_id, :console_login, "/")

    Agent.update(ctx.clock, fn _ -> abandoned.expires_at_ms end)
    send(ctx.server, {:expire, {ctx.session_id, :console_login}, abandoned.challenge})
    _ = :sys.get_state(ctx.server)

    second_session = "second-session-0123456789"

    {:ok, expired_on_consume} =
      StepUpChallenges.issue(ctx.server, second_session, :console_login, "/")

    Agent.update(ctx.clock, fn _ -> expired_on_consume.expires_at_ms end)

    assert {:error, :expired} =
             StepUpChallenges.consume(ctx.server, second_session, :console_login)

    assert {:ok, _next} =
             StepUpChallenges.issue(
               ctx.server,
               "third-session-01234567890",
               :console_login,
               "/"
             )
  end

  test "return paths fail closed to the Inspector root" do
    assert StepUpChallenges.sanitize_return_to("/inspector") == "/inspector"

    assert StepUpChallenges.sanitize_return_to("/inspector/assets/4?verify=1") ==
             "/inspector/assets/4?verify=1"

    for unsafe <- [
          "/",
          "/security",
          "/inspectors",
          "//evil.example/inspector",
          "https://evil.example/inspector",
          "/inspector#fragment",
          "/inspector/../security",
          "/inspector/%2e%2e/security",
          "/inspector/%252e%252e/security",
          "/inspector/ok\\evil",
          "/inspector/ok\r\nlocation: https://evil.example"
        ] do
      assert StepUpChallenges.sanitize_return_to(unsafe) == "/inspector"
    end
  end
end
