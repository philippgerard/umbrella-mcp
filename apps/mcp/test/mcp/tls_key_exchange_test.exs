defmodule Mcp.TlsKeyExchangeTest do
  @moduledoc """
  Pins the post-quantum hybrid key exchange on outbound TLS.

  No client in this app chooses its own key-exchange groups, so every outbound
  connection uses the runtime default, which leads with X25519MLKEM768. Nothing
  else in the suite would notice if a runtime bump or a new client option took
  that away: connections would keep working over a classical exchange.

  The handshake tests run against a loopback TLS server that accepts classical
  and hybrid groups alike and reports which one each client negotiated. They
  open no connection beyond 127.0.0.1.
  """
  use ExUnit.Case, async: true

  @hybrid :x25519mlkem768
  @root Path.expand("../../../..", __DIR__)

  setup_all do
    key = fn -> :public_key.generate_key({:namedCurve, :secp256r1}) end
    subject_alt_name = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: key.(), digest: :sha256],
          intermediates: [],
          peer: [key: key.(), digest: :sha256, extensions: [subject_alt_name]]
        },
        client_chain: %{
          root: [key: key.(), digest: :sha256],
          intermediates: [],
          peer: [key: key.(), digest: :sha256]
        }
      })

    %{server_config: server, cacerts: Keyword.fetch!(client, :cacerts)}
  end

  setup %{server_config: server_config} do
    {:ok, listener} =
      :ssl.listen(
        0,
        [:binary, active: false, ip: {127, 0, 0, 1}, versions: [:"tlsv1.3"]] ++ server_config
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)
    test_pid = self()
    start_supervised!({Task, fn -> accept_loop(listener, test_pid) end})

    %{port: port}
  end

  test "the runtime offers the hybrid group first by default" do
    assert [@hybrid | _] = :ssl.groups(:default),
           "the runtime's default TLS 1.3 groups no longer lead with #{@hybrid}; " <>
             "check the Erlang/OTP and OpenSSL versions before shipping this runtime"
  end

  test "a plain :ssl client, as the IMAP transport builds it, negotiates the hybrid group",
       %{port: port, cacerts: cacerts} do
    options = [
      :binary,
      active: false,
      server_name_indication: ~c"localhost",
      verify: :verify_peer,
      depth: 3,
      cacerts: cacerts,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    assert {:ok, socket} = :ssl.connect(~c"localhost", port, options, 5_000)

    assert {:ok, [selected_group: @hybrid]} =
             :ssl.connection_information(socket, [:selected_group])

    assert_receive {:negotiated_group, @hybrid}, 5_000
    :ssl.close(socket)
  end

  test "a Mint client, as the pinned-address fetch builds it, negotiates the hybrid group",
       %{port: port, cacerts: cacerts} do
    options = [
      hostname: "localhost",
      mode: :passive,
      timeout: 5_000,
      transport_opts: [cacerts: cacerts]
    ]

    assert {:ok, conn} = Mint.HTTP.connect(:https, "127.0.0.1", port, options)
    assert_receive {:negotiated_group, @hybrid}, 5_000
    Mint.HTTP.close(conn)
  end

  test "a Finch pool, as the application starts it, negotiates the hybrid group",
       %{port: port, cacerts: cacerts} do
    finch = Module.concat(__MODULE__, Finch)

    start_supervised!(
      {Finch, name: finch, pools: %{default: [conn_opts: [transport_opts: [cacerts: cacerts]]]}}
    )

    request = Finch.build(:get, "https://localhost:#{port}/")

    assert {:ok, %Finch.Response{status: 200}} =
             Finch.request(request, finch, receive_timeout: 5_000)

    assert_receive {:negotiated_group, @hybrid}, 5_000
  end

  test "the test server reports a classical group when a client offers nothing else",
       %{port: port, cacerts: cacerts} do
    options = [
      :binary,
      active: false,
      server_name_indication: ~c"localhost",
      verify: :verify_peer,
      cacerts: cacerts,
      supported_groups: [:x25519]
    ]

    assert {:ok, socket} = :ssl.connect(~c"localhost", port, options, 5_000)
    assert_receive {:negotiated_group, :x25519}, 5_000
    :ssl.close(socket)
  end

  test "no application code or config chooses its own key-exchange groups" do
    files =
      Enum.flat_map(
        ["apps/*/lib/**/*.ex", "config/*.exs"],
        &Path.wildcard(Path.join(@root, &1))
      )

    # Guards against a moved tree turning this into a scan of nothing.
    assert Path.join(@root, "config/runtime.exs") in files
    assert Path.join(@root, "apps/mcp/lib/mcp/email/imap.ex") in files

    offenders =
      files
      |> Enum.filter(&(File.read!(&1) =~ ~r/supported_groups|\beccs:/))
      |> Enum.map(&Path.relative_to(&1, @root))

    assert offenders == [],
           "these files set TLS key-exchange groups and so replace the runtime default: " <>
             "#{inspect(offenders)}. Keep #{@hybrid} first in any explicit list, then " <>
             "extend the handshake tests above to cover that client"
  end

  defp accept_loop(listener, test_pid) do
    case :ssl.transport_accept(listener) do
      {:ok, socket} ->
        case :ssl.handshake(socket, 5_000) do
          {:ok, tls} ->
            {:ok, [selected_group: group]} =
              :ssl.connection_information(tls, [:selected_group])

            send(test_pid, {:negotiated_group, group})
            answer_http_request(tls)
            :ssl.close(tls)

          {:error, reason} ->
            send(test_pid, {:handshake_failed, reason})
        end

        accept_loop(listener, test_pid)

      {:error, _closed} ->
        :ok
    end
  end

  # Clients that only complete the handshake close the socket and never get here.
  defp answer_http_request(tls) do
    with {:ok, _request} <- :ssl.recv(tls, 0, 1_000) do
      :ssl.send(tls, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
    end
  end
end
