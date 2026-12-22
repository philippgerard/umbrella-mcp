defmodule Mcp.Security.SecretRevealGrantsTest do
  use ExUnit.Case, async: true

  alias Mcp.Security.SecretRevealGrants

  setup do
    clock = start_supervised!({Agent, fn -> 1_000 end})

    server =
      start_supervised!(
        {SecretRevealGrants,
         name: nil,
         clock: fn -> Agent.get(clock, & &1) end,
         prepared_ttl_seconds: 120,
         authorized_ttl_seconds: 30,
         capacity: 2}
      )

    %{
      clock: clock,
      server: server,
      request_id: Ecto.UUID.generate(),
      session_id: "secret-reveal-session-0123456789",
      context: "beeper",
      key: "ingest_token",
      revision: opaque_revision()
    }
  end

  test "preflight and authorization require the exact Console session and metadata", ctx do
    assert :ok = prepare(ctx)

    assert :ok =
             SecretRevealGrants.preflight(ctx.server, ctx.request_id, ctx.session_id)

    assert {:error, :reveal_unavailable} =
             SecretRevealGrants.preflight(
               ctx.server,
               ctx.request_id,
               "different-session-0123456789"
             )

    assert {:error, :reveal_unavailable} =
             SecretRevealGrants.authorize(
               ctx.server,
               ctx.request_id,
               ctx.session_id,
               ctx.context,
               "different_key",
               ctx.revision
             )

    assert {:ok, %{expires_in_seconds: 30}} = authorize(ctx)

    assert {:error, :not_found} =
             Task.async(fn ->
               SecretRevealGrants.claim_delivery(ctx.server, ctx.request_id)
             end)
             |> Task.await()

    assert {:ok, capability} =
             SecretRevealGrants.claim_delivery(ctx.server, ctx.request_id)

    assert byte_size(capability) == 43
    assert {:ok, decoded} = Base.url_decode64(capability, padding: false)
    assert byte_size(decoded) == 32

    assert {:error, :not_found} =
             SecretRevealGrants.claim_delivery(ctx.server, ctx.request_id)
  end

  test "redemption requires the origin capability without letting bad attempts consume it", ctx do
    assert :ok = prepare(ctx)
    assert {:ok, _grant} = authorize(ctx)

    assert {:ok, capability} =
             SecretRevealGrants.claim_delivery(ctx.server, ctx.request_id)

    assert {:error, :not_found} =
             SecretRevealGrants.redeem(
               ctx.server,
               ctx.request_id,
               "different-session-0123456789",
               capability
             )

    wrong_capability = opaque_capability()

    assert {:error, :not_found} =
             SecretRevealGrants.redeem(
               ctx.server,
               ctx.request_id,
               ctx.session_id,
               wrong_capability
             )

    results =
      1..20
      |> Task.async_stream(
        fn _ ->
          SecretRevealGrants.redeem(
            ctx.server,
            ctx.request_id,
            ctx.session_id,
            capability
          )
        end,
        max_concurrency: 20,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    expected = %{
      context: ctx.context,
      key: ctx.key,
      expected_revision: ctx.revision
    }

    assert Enum.count(results, &(&1 == {:ok, expected})) == 1
    assert Enum.count(results, &(&1 == {:error, :not_found})) == 19

    assert {:error, :not_found} =
             SecretRevealGrants.claim_delivery(ctx.server, ctx.request_id)
  end

  test "a capability is bound to its exact request", ctx do
    other = %{ctx | request_id: Ecto.UUID.generate(), revision: opaque_revision()}

    assert :ok = prepare(ctx)
    assert :ok = prepare(other)
    assert {:ok, _grant} = authorize(ctx)
    assert {:ok, _grant} = authorize(other)

    assert {:ok, capability} =
             SecretRevealGrants.claim_delivery(ctx.server, ctx.request_id)

    assert {:ok, other_capability} =
             SecretRevealGrants.claim_delivery(other.server, other.request_id)

    assert {:error, :not_found} =
             SecretRevealGrants.redeem(
               other.server,
               other.request_id,
               other.session_id,
               capability
             )

    assert {:error, :not_found} =
             SecretRevealGrants.redeem(
               ctx.server,
               ctx.request_id,
               ctx.session_id,
               other_capability
             )

    assert {:ok, %{context: "beeper", key: "ingest_token"}} =
             SecretRevealGrants.redeem(
               ctx.server,
               ctx.request_id,
               ctx.session_id,
               capability
             )

    assert {:ok, %{context: "beeper", key: "ingest_token"}} =
             SecretRevealGrants.redeem(
               other.server,
               other.request_id,
               other.session_id,
               other_capability
             )
  end

  test "prepared and authorized grants expire without blocking later capacity", ctx do
    assert :ok = prepare(ctx)
    Agent.update(ctx.clock, fn _ -> 1_120 end)

    assert {:error, :expired} =
             SecretRevealGrants.preflight(ctx.server, ctx.request_id, ctx.session_id)

    next = %{ctx | request_id: Ecto.UUID.generate(), revision: opaque_revision()}
    assert :ok = prepare(next)
    assert {:ok, _grant} = authorize(next)

    assert {:ok, capability} =
             SecretRevealGrants.claim_delivery(next.server, next.request_id)

    Agent.update(ctx.clock, fn _ -> 1_150 end)

    assert {:error, :expired} =
             SecretRevealGrants.redeem(
               next.server,
               next.request_id,
               next.session_id,
               capability
             )
  end

  test "origin process exit revokes prepared and authorized grants", ctx do
    parent = self()

    origin =
      spawn(fn ->
        send(parent, :origin_ready)

        origin_loop()
      end)

    assert_receive :origin_ready
    prepared_id = Ecto.UUID.generate()
    authorized_id = Ecto.UUID.generate()

    assert :ok =
             SecretRevealGrants.prepare(
               ctx.server,
               prepared_id,
               ctx.session_id,
               ctx.context,
               ctx.key,
               ctx.revision,
               origin
             )

    assert :ok =
             SecretRevealGrants.prepare(
               ctx.server,
               authorized_id,
               ctx.session_id,
               ctx.context,
               ctx.key,
               ctx.revision,
               origin
             )

    assert {:ok, _grant} =
             SecretRevealGrants.authorize(
               ctx.server,
               authorized_id,
               ctx.session_id,
               ctx.context,
               ctx.key,
               ctx.revision
             )

    send(origin, {:claim, ctx.server, authorized_id, self()})
    assert_receive {:claimed, {:ok, capability}}

    monitor = Process.monitor(origin)
    send(origin, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^origin, :normal}
    _ = :sys.get_state(ctx.server)

    assert {:error, :not_found} =
             SecretRevealGrants.preflight(ctx.server, prepared_id, ctx.session_id)

    assert {:error, :not_found} =
             SecretRevealGrants.redeem(
               ctx.server,
               authorized_id,
               ctx.session_id,
               capability
             )
  end

  test "session revocation removes only that session's grants", ctx do
    other = %{
      ctx
      | request_id: Ecto.UUID.generate(),
        session_id: "other-secret-session-0123456789",
        revision: opaque_revision()
    }

    assert :ok = prepare(ctx)
    assert :ok = prepare(other)
    assert :ok = SecretRevealGrants.revoke_console_session(ctx.server, ctx.session_id)

    assert {:error, :not_found} =
             SecretRevealGrants.preflight(ctx.server, ctx.request_id, ctx.session_id)

    assert :ok =
             SecretRevealGrants.preflight(other.server, other.request_id, other.session_id)
  end

  test "capacity is bounded and a fresh process starts with no authority", ctx do
    one = %{ctx | request_id: Ecto.UUID.generate(), revision: opaque_revision()}
    two = %{ctx | request_id: Ecto.UUID.generate(), revision: opaque_revision()}
    three = %{ctx | request_id: Ecto.UUID.generate(), revision: opaque_revision()}

    assert :ok = prepare(one)
    assert :ok = prepare(two)
    assert {:error, :capacity} = prepare(three)

    fresh =
      start_supervised!(
        {SecretRevealGrants, name: nil, clock: fn -> Agent.get(ctx.clock, & &1) end},
        id: :fresh_secret_reveal_grants
      )

    assert {:error, :not_found} =
             SecretRevealGrants.preflight(fresh, one.request_id, one.session_id)
  end

  test "invalid identifiers and metadata fail closed", ctx do
    assert {:error, :invalid_grant} =
             SecretRevealGrants.prepare(
               ctx.server,
               "not-a-uuid",
               ctx.session_id,
               ctx.context,
               ctx.key,
               ctx.revision,
               self()
             )

    assert {:error, :invalid_grant} =
             SecretRevealGrants.prepare(
               ctx.server,
               ctx.request_id,
               "short",
               ctx.context,
               ctx.key,
               ctx.revision,
               self()
             )

    assert {:error, :not_found} =
             SecretRevealGrants.redeem(
               ctx.server,
               "not-a-uuid",
               ctx.session_id,
               opaque_capability()
             )
  end

  test "production defaults to a monotonic grant clock" do
    server =
      start_supervised!(
        {SecretRevealGrants, name: nil},
        id: :monotonic_secret_reveal_grants
      )

    assert %{clock: :monotonic_time_second} = :sys.get_state(server)
  end

  defp prepare(ctx) do
    SecretRevealGrants.prepare(
      ctx.server,
      ctx.request_id,
      ctx.session_id,
      ctx.context,
      ctx.key,
      ctx.revision,
      self()
    )
  end

  defp authorize(ctx) do
    SecretRevealGrants.authorize(
      ctx.server,
      ctx.request_id,
      ctx.session_id,
      ctx.context,
      ctx.key,
      ctx.revision
    )
  end

  defp opaque_revision do
    Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  defp opaque_capability do
    Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  defp origin_loop do
    receive do
      {:claim, server, request_id, reply_to} ->
        send(reply_to, {:claimed, SecretRevealGrants.claim_delivery(server, request_id)})
        origin_loop()

      :stop ->
        :ok
    end
  end
end
