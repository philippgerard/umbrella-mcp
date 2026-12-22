defmodule Mcp.Security.InspectorGrantsTest do
  use ExUnit.Case, async: true

  alias Mcp.Security.InspectorGrants

  setup do
    clock = start_supervised!({Agent, fn -> 1_000 end})

    server =
      start_supervised!({InspectorGrants, name: nil, clock: fn -> Agent.get(clock, & &1) end})

    %{
      clock: clock,
      server: server,
      session_id: "grant-session-0123456789",
      access_until: 1_900,
      credential_id: "credential-abc",
      credential_row_id: 42
    }
  end

  test "the exact server-side tuple is required and validation never slides expiry", ctx do
    assert :ok = grant(ctx)

    assert InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_100
           )

    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until + 1,
             ctx.credential_id,
             ctx.credential_row_id,
             1_100
           )

    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             "other-credential",
             ctx.credential_row_id,
             1_100
           )

    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             ctx.credential_id,
             ctx.credential_row_id + 1,
             1_100
           )

    assert InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_899
           )

    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_900
           )

    # Exact-deadline rejection also removes the expired server entry.
    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_899
           )
  end

  test "revoke immediately invalidates copied cookie fields", ctx do
    assert :ok = grant(ctx)
    assert :ok = InspectorGrants.revoke(ctx.server, ctx.session_id)

    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             ctx.access_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_001
           )
  end

  test "expiry timers remove abandoned grants and cannot delete replacements", ctx do
    assert :ok = grant(ctx)
    old_grant = {ctx.access_until, ctx.credential_id, ctx.credential_row_id}

    replacement_until = 2_000

    assert :ok =
             InspectorGrants.grant(
               ctx.server,
               ctx.session_id,
               replacement_until,
               ctx.credential_id,
               ctx.credential_row_id
             )

    send(ctx.server, {:expire, ctx.session_id, old_grant})
    _ = :sys.get_state(ctx.server)

    assert InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             replacement_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_500
           )

    Agent.update(ctx.clock, fn _ -> replacement_until end)

    send(
      ctx.server,
      {:expire, ctx.session_id, {replacement_until, ctx.credential_id, ctx.credential_row_id}}
    )

    _ = :sys.get_state(ctx.server)

    refute InspectorGrants.valid?(
             ctx.server,
             ctx.session_id,
             replacement_until,
             ctx.credential_id,
             ctx.credential_row_id,
             1_500
           )
  end

  defp grant(ctx) do
    InspectorGrants.grant(
      ctx.server,
      ctx.session_id,
      ctx.access_until,
      ctx.credential_id,
      ctx.credential_row_id
    )
  end
end
