defmodule Mcp.KagiHttpTest do
  @moduledoc "Kagi /search + /extract over the stubbed :kagi_request seam (no network)."
  # async: false — toggles the global :kagi_api_key / :kagi_request app env.
  use ExUnit.Case, async: false

  alias Mcp.Kagi

  setup do
    prev_key = Application.get_env(:mcp, :kagi_api_key)
    prev_req = Application.get_env(:mcp, :kagi_request)

    on_exit(fn ->
      restore(:kagi_api_key, prev_key)
      restore(:kagi_request, prev_req)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, val), do: Application.put_env(:mcp, key, val)

  defp stub_request(fun), do: Application.put_env(:mcp, :kagi_request, fun)

  defp ok(status, body, headers \\ []) do
    fn _m, _u, _h, _b -> {:ok, %Finch.Response{status: status, headers: headers, body: body}} end
  end

  describe "search/extract over a stubbed transport" do
    setup do
      Application.put_env(:mcp, :kagi_api_key, "k-test")
      :ok
    end

    test "search parses a 2xx result body" do
      stub_request(ok(200, ~s({"data":[{"title":"Elixir","url":"https://elixir-lang.org"}]})))

      assert {:ok, %{"data" => [%{"title" => "Elixir"}]}} = Kagi.search(%{"query" => "elixir"})
    end

    test "search returns the decoded empty body when there are no results" do
      stub_request(ok(200, ~s({"data":[]})))
      assert {:ok, %{"data" => []}} = Kagi.search(%{"query" => "nothing"})
    end

    test "extract forwards the validated URLs and parses a 2xx body" do
      stub_request(ok(200, ~s({"data":{"markdown":"# Hi"}})))

      assert {:ok, %{"data" => %{"markdown" => "# Hi"}}} =
               Kagi.extract(%{"urls" => ["https://example.com"]})
    end

    test "a non-2xx status becomes a shaped error with the trace + envelope" do
      stub_request(
        ok(401, ~s({"error":[{"code":401,"message":"Unauthorized"}]}), [
          {"x-kagi-trace", "abc123"}
        ])
      )

      assert {:error, "Kagi /search 401 (trace abc123): [401] Unauthorized"} =
               Kagi.search(%{"query" => "q"})
    end

    test "a transport error is wrapped with the path" do
      stub_request(fn _m, _u, _h, _b ->
        {:error, %RuntimeError{message: "connection refused"}}
      end)

      assert {:error, "Kagi /search request failed: connection refused"} =
               Kagi.search(%{"query" => "q"})
    end

    test "the seam never fires for an invalid extract URL list" do
      stub_request(fn _m, _u, _h, _b -> flunk("transport must not be called") end)
      assert {:error, msg} = Kagi.extract(%{"urls" => ["http://insecure.example"]})
      assert msg =~ "HTTPS"
    end
  end

  test "search/extract fail closed (no transport) when no API key is configured" do
    Application.delete_env(:mcp, :kagi_api_key)
    stub_request(fn _m, _u, _h, _b -> flunk("transport must not be called without a key") end)

    assert {:error, "KAGI_API_KEY is not set"} = Kagi.search(%{"query" => "q"})
    assert {:error, "KAGI_API_KEY is not set"} = Kagi.extract(%{"urls" => ["https://a.example"]})
  end
end
