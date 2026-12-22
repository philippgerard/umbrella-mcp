defmodule Mcp.CronPromptActionTest do
  # async: false — these tests mutate global app env (lethe endpoint, ACTIONS).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Mcp.Cron
  alias Mcp.Cron.Actions

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Cron, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp put_lethe do
    Application.put_env(:mcp, :lethe_api_url, "http://lethe.test:1373")
    Application.put_env(:mcp, :lethe_api_token, "secret-token")

    on_exit(fn ->
      Application.delete_env(:mcp, :lethe_api_url)
      Application.delete_env(:mcp, :lethe_api_token)
    end)
  end

  defp stub_wake(fun) do
    Application.put_env(:mcp, :cron_agent_request, fun)
    on_exit(fn -> Application.delete_env(:mcp, :cron_agent_request) end)
  end

  defp put_actions(json) do
    prev = Application.get_env(:mcp, :cron_actions_json)
    Application.put_env(:mcp, :cron_actions_json, json)
    on_exit(fn -> Application.put_env(:mcp, :cron_actions_json, prev) end)
  end

  describe "the built-in prompt action" do
    test "absent until the lethe endpoint is configured" do
      refute "prompt" in Actions.names()
      assert {"error", "Unknown action: prompt"} = Actions.run("prompt", "hi")
    end

    test "absent when only one half of the endpoint is configured" do
      Application.put_env(:mcp, :lethe_api_url, "http://lethe.test:1373")
      on_exit(fn -> Application.delete_env(:mcp, :lethe_api_url) end)

      refute "prompt" in Actions.names()
    end

    test "POSTs the payload to /wake with the bearer token" do
      put_lethe()
      me = self()

      stub_wake(fn url, headers, body ->
        send(me, {:wake, url, headers, body})
        {:ok, %{status: 200, body: ~s({"success":true,"reply_chars":42})}}
      end)

      assert "prompt" in Actions.names()

      assert %{"type" => "agent", "description" => desc} =
               Enum.find(Actions.list(), &(&1["name"] == "prompt"))

      assert desc =~ "external agent"
      assert desc =~ "owner delivery must be explicitly requested"

      assert {"ok", "HTTP 200: Agent wake succeeded"} =
               Actions.run("prompt", "read my inbox")

      assert_receive {:wake, url, headers, body}
      assert url == "http://lethe.test:1373/wake"
      assert {"authorization", "Bearer secret-token"} in headers
      assert Jason.decode!(body) == %{"message" => "read my inbox"}
    end

    test "a legacy non-structured 2xx response remains successful" do
      Application.put_env(:mcp, :lethe_api_url, "http://lethe.test:1373/")
      Application.put_env(:mcp, :lethe_api_token, "tok")

      on_exit(fn ->
        Application.delete_env(:mcp, :lethe_api_url)
        Application.delete_env(:mcp, :lethe_api_token)
      end)

      me = self()

      stub_wake(fn url, _h, _b ->
        send(me, {:url, url})
        {:ok, %{status: 200, body: "ok"}}
      end)

      assert {"ok", "HTTP 200"} = Actions.run("prompt", "x")
      assert_receive {:url, "http://lethe.test:1373/wake"}
    end

    test "each structured wake failure signal overrides HTTP success without retaining the body" do
      put_lethe()

      cases = [
        {%{"success" => false, "private" => "do not retain me"}, "success=false"},
        {%{"turn_completed" => false, "private" => "do not retain me"}, "turn_completed=false"},
        {%{"success" => true, "error" => "private provider failure: do not retain me"},
         "error present"}
      ]

      Enum.each(cases, fn {response, expected_flag} ->
        stub_wake(fn _url, _headers, _body ->
          {:ok, %{status: 200, body: Jason.encode!(response)}}
        end)

        assert {"error", detail} = Actions.run("prompt", "x")
        assert detail =~ expected_flag
        refute detail =~ "do not retain me"
        assert byte_size(detail) <= 160
      end)
    end

    test "malformed structured status fails closed without retaining values" do
      put_lethe()

      stub_wake(fn _url, _headers, _body ->
        {:ok,
         %{
           status: 200,
           body: ~s({"success":"definitely","turn_completed":true,"private":"do not retain me"})
         }}
      end)

      assert {"error", detail} = Actions.run("prompt", "x")
      assert detail =~ "invalid structured status"
      assert detail =~ "invalid success"
      refute detail =~ "definitely"
      refute detail =~ "do not retain me"
    end

    test "a nil payload becomes an empty message, not a crash" do
      put_lethe()
      me = self()

      stub_wake(fn _url, _h, body ->
        send(me, {:body, body})
        {:ok, %{status: 200, body: "ok"}}
      end)

      assert {"ok", _} = Actions.run("prompt", nil)
      assert_receive {:body, body}
      assert Jason.decode!(body) == %{"message" => ""}
    end

    test "a cron run records structured wake failure without retaining response text" do
      put_lethe()

      stub_wake(fn _url, _headers, _body ->
        {:ok,
         %{
           status: 200,
           body:
             ~s({"success":false,"turn_completed":false,"error":"private-token-do-not-retain"})
         }}
      end)

      assert {:ok, _job} =
               Cron.create_job(%{
                 "agent" => "t",
                 "name" => "structured-failure",
                 "action" => "prompt",
                 "payload" => "x",
                 "cron" => "* * * * *"
               })

      assert {:ok, %{"last_status" => "error", "last_detail" => detail}} =
               Cron.run_now("t", "structured-failure")

      assert detail =~ "success=false"
      assert detail =~ "turn_completed=false"
      assert detail =~ "error present"
      refute detail =~ "private-token-do-not-retain"

      assert [%{"status" => "error", "detail" => ^detail}] =
               Cron.recent_runs(Cron.get_job("t", "structured-failure")["id"])
    end

    test "cron passes the task name and records safe correlation metadata" do
      put_lethe()
      me = self()
      run_id = Ecto.UUID.generate()

      stub_wake(fn _url, _headers, body ->
        send(me, {:request, Jason.decode!(body)})

        {:ok,
         %{
           status: 200,
           body:
             Jason.encode!(%{
               "success" => false,
               "turn_completed" => false,
               "failure_kind" => "limit",
               "imessage_status" => "queued",
               "run_id" => run_id,
               "error" => "private provider response"
             })
         }}
      end)

      assert {:ok, _} =
               Cron.create_job(%{
                 "agent" => "t",
                 "name" => "morning-brief",
                 "action" => "prompt",
                 "payload" => "private instructions",
                 "cron" => "* * * * *"
               })

      assert {:ok, %{"last_status" => "error", "last_detail" => detail}} =
               Cron.run_now("t", "morning-brief")

      assert_receive {:request,
                      %{"task_name" => "morning-brief", "message" => "private instructions"}}

      assert detail =~ "run_id=#{run_id}"
      assert detail =~ "failure_kind=limit"
      assert detail =~ "imessage_status=queued"
      refute detail =~ "private"
      assert [%{"detail" => ^detail}] = Cron.recent_runs(Cron.get_job("t", "morning-brief")["id"])
    end

    test "a checkpoint remains incomplete and identifiable" do
      put_lethe()

      stub_wake(fn _url, _headers, _body ->
        {:ok,
         %{
           status: 200,
           body:
             Jason.encode!(%{
               "success" => false,
               "turn_completed" => false,
               "failure_kind" => "checkpoint",
               "imessage_status" => "no_notification"
             })
         }}
      end)

      assert {"error", detail} = Actions.run("prompt", "x")
      assert detail =~ "turn_completed=false"
      assert detail =~ "failure_kind=checkpoint"
      assert detail =~ "imessage_status=no_notification"
    end

    test "diagnostics reject unknown values and untrusted correlation identifiers" do
      put_lethe()

      stub_wake(fn _url, _headers, _body ->
        {:ok,
         %{
           status: 200,
           body:
             Jason.encode!(%{
               "success" => false,
               "failure_kind" => "private-token",
               "imessage_status" => "private-data",
               "run_id" => "private-run"
             })
         }}
      end)

      assert {"error", detail} = Actions.run("prompt", "x")
      refute detail =~ "private"
      assert byte_size(detail) <= 160
    end

    test "env JSON cannot declare type agent — rejected at load" do
      put_actions(~s([{"name":"rogue","type":"agent"}]))
      assert_raise ArgumentError, ~r/invalid or missing type/, fn -> Actions.all() end
    end

    test "a non-2xx wake is an error without retaining the response body" do
      put_lethe()

      stub_wake(fn _url, _h, _b ->
        {:ok,
         %{
           status: 503,
           body: ~s({"error":"telegram bot not configured; private-token-do-not-retain"})
         }}
      end)

      assert {"error", detail} = Actions.run("prompt", "x")
      assert detail =~ "HTTP 503"
      assert detail =~ "error present"
      refute detail =~ "telegram bot not configured"
      refute detail =~ "private-token-do-not-retain"
    end

    test "a transport error is bounded and does not retain exception text" do
      put_lethe()

      stub_wake(fn _url, _h, _b ->
        {:error, %RuntimeError{message: "connection refused with private-token-do-not-retain"}}
      end)

      assert {"error", "Agent wake request failed"} = Actions.run("prompt", "x")
    end

    test "an invalid transport result is an error without inspection or retention" do
      put_lethe()

      stub_wake(fn _url, _headers, _body ->
        {:ok, %{status: "private-token-do-not-retain", body: "private-body-do-not-retain"}}
      end)

      assert {"error", "Agent wake request returned an invalid HTTP status"} =
               Actions.run("prompt", "x")
    end

    test "an env-configured action with the same name overrides the built-in" do
      put_lethe()
      put_actions(~s([{"name":"prompt","type":"webhook","url":"http://example.test/x"}]))

      assert %{"type" => "webhook"} = Enum.find(Actions.all(), &(&1["name"] == "prompt"))
      assert Enum.count(Actions.names(), &(&1 == "prompt")) == 1
    end

    test "schedules can reference the prompt action once configured" do
      put_lethe()

      assert {:ok, job} =
               Cron.create_job(%{
                 "agent" => "console",
                 "name" => "morning-brief",
                 "action" => "prompt",
                 "payload" => "summarize my inbox",
                 "cron" => "0 8 * * *",
                 "timezone" => "Europe/Berlin"
               })

      assert job["action"] == "prompt"
      assert job["schedule"]["cron"] == "0 8 * * *"
    end
  end

  describe "failure notifications" do
    test "notifies on the error transition and on recovery, not on repeats" do
      # The Notifier logs at :info when no webhook is configured; the test env
      # runs the logger at :warning, so lower it for this test only.
      prev_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: prev_level) end)

      put_actions(
        ~s([{"name":"flaky","type":"command","command":["/bin/sh","-c","exit 3"]},) <>
          ~s({"name":"echo","type":"command","command":["/bin/echo","{{payload}}"]}])
      )

      assert {:ok, _} =
               Cron.create_job(%{
                 "agent" => "t",
                 "name" => "notify-job",
                 "action" => "flaky",
                 "payload" => "p",
                 "cron" => "* * * * *"
               })

      # first failure → notified (no webhook configured ⇒ the Notifier logs)
      log = capture_log(fn -> Cron.run_now("t", "notify-job") end)
      assert log =~ "cron job t/notify-job failed"

      # still failing → silent, no new transition
      log = capture_log(fn -> Cron.run_now("t", "notify-job") end)
      refute log =~ "cron job t/notify-job failed"

      # flipped to the succeeding action → recovery notice
      assert {:ok, _} = Cron.update_job("t", "notify-job", %{"action" => "echo"})
      log = capture_log(fn -> Cron.run_now("t", "notify-job") end)
      assert log =~ "cron job t/notify-job recovered"

      # steady ok → silent
      log = capture_log(fn -> Cron.run_now("t", "notify-job") end)
      refute log =~ "cron job t/notify-job"
    end

    test "a job whose action left the allowlist is disabled with an error recorded" do
      assert {:ok, _} =
               Cron.create_job(%{
                 "agent" => "t",
                 "name" => "orphan",
                 "action" => "echo",
                 "payload" => "p",
                 "cron" => "* * * * *"
               })

      # the operator removes every action from the allowlist
      put_actions("")

      assert {:ok, %{"last_status" => "error", "last_detail" => detail}} =
               Cron.run_now("t", "orphan")

      assert detail =~ "Unknown action"
      assert Cron.get_job("t", "orphan")["enabled"] == 0
    end
  end
end
