defmodule Mcp.Email.CloseOnlyImapTransport do
  @moduledoc false
  @behaviour Mcp.Email.Imap.Transport

  @impl true
  def connect(_host, _port, _opts) do
    chunks = Application.fetch_env!(:mcp, :email_imap_cleanup_chunks)
    Agent.start_link(fn -> %{chunks: chunks, sent: [], recv_count: 0} end)
  end

  @impl true
  def send(sock, data) do
    Agent.update(sock, fn state ->
      %{state | sent: [IO.iodata_to_binary(data) | state.sent]}
    end)

    :ok
  end

  @impl true
  def recv(sock, _len, _timeout) do
    Agent.get_and_update(sock, fn
      %{chunks: [chunk | rest]} = state ->
        {{:ok, chunk}, %{state | chunks: rest, recv_count: state.recv_count + 1}}

      %{chunks: []} = state ->
        {{:error, :closed}, %{state | recv_count: state.recv_count + 1}}
    end)
  end

  @impl true
  def close(sock) do
    snapshot =
      Agent.get(sock, fn state ->
        %{state | sent: Enum.reverse(state.sent)}
      end)

    Application.put_env(:mcp, :email_imap_cleanup_snapshot, snapshot)
    Agent.stop(sock)
    :ok
  end
end

defmodule Mcp.Email.ImapCleanupTest do
  use ExUnit.Case, async: false

  alias Mcp.Email.Imap

  @env_keys [
    :email_imap_transport,
    :email_imap_host,
    :email_imap_username,
    :email_imap_password,
    :email_imap_max_line_bytes,
    :email_imap_cleanup_chunks,
    :email_imap_cleanup_snapshot
  ]

  setup do
    Application.put_env(:mcp, :email_imap_transport, Mcp.Email.CloseOnlyImapTransport)
    Application.put_env(:mcp, :email_imap_host, "imap.example.test")
    Application.put_env(:mcp, :email_imap_username, "owner@example.test")
    Application.put_env(:mcp, :email_imap_password, "password")

    on_exit(fn -> Enum.each(@env_keys, &Application.delete_env(:mcp, &1)) end)
    :ok
  end

  test "a rejected part declaration is closed without consuming its pending literal" do
    pending_literal = String.duplicate("line\r\n", 100_000)

    Application.put_env(:mcp, :email_imap_cleanup_chunks, [
      "* OK ready\r\n",
      "a0 OK LOGIN completed\r\n",
      "a1 OK [READ-ONLY] EXAMINE completed\r\n",
      "* 1 FETCH (BODY[1]<0> {6}\r\n",
      pending_literal
    ])

    assert :done =
             Imap.with_session(fn conn ->
               assert {:ok, conn, %{status: :ok}} = Imap.examine(conn, "INBOX")

               assert {:error, {:response_too_large, :literal, 6, 5}} =
                        Imap.fetch_part_preview(conn, 1, "1", 5)

               :done
             end)

    snapshot = Application.fetch_env!(:mcp, :email_imap_cleanup_snapshot)
    assert snapshot.recv_count == 4
    assert snapshot.chunks == [pending_literal]
    refute Enum.any?(snapshot.sent, &String.contains?(&1, "LOGOUT"))
  end

  test "an oversized greeting closes the post-connect socket" do
    Application.put_env(:mcp, :email_imap_max_line_bytes, 32)
    Application.put_env(:mcp, :email_imap_cleanup_chunks, [String.duplicate("x", 33)])

    assert {:error, {:response_too_large, :line, 33, 32}} =
             Imap.with_session(fn _conn -> flunk("session must not start") end)

    snapshot = Application.fetch_env!(:mcp, :email_imap_cleanup_snapshot)
    assert snapshot.recv_count == 1
    assert snapshot.chunks == []
    assert snapshot.sent == []
  end

  test "a rejected LOGIN closes the post-connect socket" do
    Application.put_env(:mcp, :email_imap_cleanup_chunks, [
      "* OK ready\r\n",
      "a0 NO invalid credentials\r\n"
    ])

    assert {:error, {:login_failed, :no, "a0 NO invalid credentials"}} =
             Imap.with_session(fn _conn -> flunk("session must not start") end)

    snapshot = Application.fetch_env!(:mcp, :email_imap_cleanup_snapshot)
    assert snapshot.recv_count == 2
    assert snapshot.chunks == []
    assert length(snapshot.sent) == 1
    assert hd(snapshot.sent) =~ " LOGIN "
  end
end
