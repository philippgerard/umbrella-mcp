defmodule Mcp.Email.SmtpTlsTest do
  @moduledoc """
  Pure unit coverage for `Mcp.Email.Smtp.config/0` TLS wiring: verified client
  TLS options land in `sockopts:` for implicit TLS (465) and in `tls_options:`
  for STARTTLS (587/25), and `:email_smtp_tls_verify` = "none" downgrades.
  No network.
  """
  use ExUnit.Case, async: false

  alias Mcp.Email.Smtp

  # config/test.exs already sets relay/username/password/port; snapshot and
  # restore whatever this file touches so later test files see the same env.
  @keys [
    :email_smtp_relay,
    :email_smtp_username,
    :email_smtp_password,
    :email_smtp_port,
    :email_smtp_tls_verify
  ]

  setup do
    saved = Enum.map(@keys, fn k -> {k, Application.fetch_env(:mcp, k)} end)

    Application.put_env(:mcp, :email_smtp_relay, "smtp.example.test")
    Application.put_env(:mcp, :email_smtp_username, "owner@example.com")
    Application.put_env(:mcp, :email_smtp_password, "test-app-password")

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:mcp, k, v)
        {k, :error} -> Application.delete_env(:mcp, k)
      end)
    end)

    :ok
  end

  test "port 465 puts verified client TLS options in sockopts (implicit TLS)" do
    Application.put_env(:mcp, :email_smtp_port, 465)

    cfg = Smtp.config()
    assert cfg[:ssl] == true
    refute Keyword.has_key?(cfg, :tls)

    opts = cfg[:sockopts]
    assert opts[:verify] == :verify_peer
    assert opts[:depth] == 3
    assert is_list(opts[:cacerts]) and opts[:cacerts] != []
    assert opts[:server_name_indication] == ~c"smtp.example.test"
    assert [match_fun: _] = opts[:customize_hostname_check]
  end

  test "port 587 puts verified client TLS options in tls_options (STARTTLS)" do
    Application.put_env(:mcp, :email_smtp_port, 587)

    cfg = Smtp.config()
    assert cfg[:tls] == :always
    refute Keyword.has_key?(cfg, :ssl)

    opts = cfg[:tls_options]
    assert opts[:verify] == :verify_peer
    assert opts[:server_name_indication] == ~c"smtp.example.test"
    assert [match_fun: _] = opts[:customize_hostname_check]
  end

  test "email_smtp_tls_verify = none downgrades to verify_none on both ports" do
    Application.put_env(:mcp, :email_smtp_tls_verify, "none")

    Application.put_env(:mcp, :email_smtp_port, 465)
    cfg465 = Smtp.config()
    assert cfg465[:sockopts] == [verify: :verify_none]

    Application.put_env(:mcp, :email_smtp_port, 587)
    cfg587 = Smtp.config()
    assert cfg587[:tls_options] == [verify: :verify_none]
  end

  test "config stays :not_configured without relay/credentials" do
    Application.delete_env(:mcp, :email_smtp_password)
    assert Smtp.config() == :not_configured
  end

  test "classifies production SMTP failure shapes by delivery certainty" do
    assert Smtp.failure_disposition(
             {:send, {:network_failure, "smtp.example.test", {:error, :timeout}}}
           ) == :indeterminate

    assert Smtp.failure_disposition(
             {:send, {:unexpected_response, "smtp.example.test", <<"truncated reply">>}}
           ) == :indeterminate

    assert Smtp.failure_disposition({:exception, "transport crashed"}) == :indeterminate
    assert Smtp.failure_disposition({:unexpected, :unknown_return}) == :indeterminate

    assert Smtp.failure_disposition(
             {:send, {:permanent_failure, "smtp.example.test", <<"550 rejected">>}}
           ) == :definite

    assert Smtp.failure_disposition(
             {:send, {:temporary_failure, "smtp.example.test", <<"450 rejected">>}}
           ) == :definite

    assert Smtp.failure_disposition(
             {:retries_exceeded, {:network_failure, "smtp.example.test", {:error, :nxdomain}}}
           ) == :definite
  end
end
