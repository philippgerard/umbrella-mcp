defmodule Mcp.BeeperBridgeCiScopeTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @workflow_path Path.join(@root, ".github/workflows/beeper-bridge-ci.yml")
  @main_workflow_path Path.join(@root, ".github/workflows/ci.yml")
  @release_workflow_path Path.join(@root, ".github/workflows/beeper-bridge-release.yml")
  @checkout_v7_sha "3d3c42e5aac5ba805825da76410c181273ba90b1"
  @zero_sha String.duplicate("0", 40)

  setup do
    repo =
      Path.join(
        System.tmp_dir!(),
        "mcp-beeper-bridge-ci-scope-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(repo) end)

    git!(repo, ["init", "--quiet"])
    git!(repo, ["config", "user.email", "ci-scope@example.com"])
    git!(repo, ["config", "user.name", "CI Scope Test"])

    {:ok, repo: repo}
  end

  test "the cheap changes job is pinned, secretless, and gates macOS allocation" do
    workflow = File.read!(@workflow_path)
    changes = job_block(workflow, "changes")
    bridge = job_block(workflow, "beeper_bridge")

    assert workflow =~ "name: Beeper Bridge CI"

    assert workflow =~
             "group: beeper-bridge-ci-${{ github.event_name }}-${{ github.event_name == 'pull_request' && github.ref || github.sha }}"

    assert workflow =~ "cancel-in-progress: ${{ github.event_name == 'pull_request' }}"
    assert changes =~ "runs-on: ubuntu-latest"
    assert changes =~ "fetch-depth: 0"
    assert changes =~ "persist-credentials: false"
    assert changes =~ "PR_BASE_SHA: ${{ github.event.pull_request.base.sha }}"
    assert changes =~ "PR_HEAD_SHA: ${{ github.event.pull_request.head.sha }}"
    assert changes =~ "PUSH_BASE_SHA: ${{ github.event.before }}"
    assert changes =~ "PUSH_HEAD_SHA: ${{ github.sha }}"
    assert changes =~ "git diff --no-renames --name-only -z"
    assert changes =~ ~s|>"$changed_paths"|
    assert changes =~ ~s|done <"$changed_paths"|
    refute changes =~ "done < <(git diff"
    assert changes =~ ~s|diff_revisions=("${base_sha}...${head_sha}")|
    assert changes =~ ~s|diff_revisions=("$base_sha" "$head_sha")|
    refute changes =~ "paths-filter"
    refute changes =~ "secrets."

    uses =
      Regex.scan(~r/^\s*- uses: ([^\s#]+)/m, changes, capture: :all_but_first)
      |> List.flatten()

    assert uses != []
    assert Enum.all?(uses, &Regex.match?(~r/@[0-9a-f]{40}\z/, &1))

    assert bridge =~ "needs: changes"
    assert bridge =~ "if: needs.changes.outputs.beeper_bridge == 'true'"
    assert bridge =~ "runs-on: macos-15"

    bridge_header = bridge |> String.split("\n    steps:\n", parts: 2) |> hd()
    refute bridge_header =~ ~r/\$\{\{\s*runner\./

    path_setup = step_run_block(workflow, "beeper_bridge", "Configure native build path")
    assert path_setup =~ "set -euo pipefail"
    assert path_setup =~ ~s|"${RUNNER_TEMP:?}/UmbrellaBeeperBridgeApp-derived-data"|
    assert path_setup =~ ~s|>>"${GITHUB_ENV:?}"|

    assert bridge =~ ~s|"NSPrivacyCollectedDataTypes": []|
    assert bridge =~ ~s|"NSPrivacyTracking": False|
    assert bridge =~ ~s|"NSPrivacyTrackingDomains": []|
    assert bridge =~ ~s|"Contents/Resources/AppIcon.icns"|
    assert bridge =~ ~s|assert info["CFBundleIconFile"] == "AppIcon"|
    assert bridge =~ ~s|["iconutil", "--convert", "iconset"|
    assert bridge =~ "expected_icon_files"
    assert bridge =~ "chr(64)"
  end

  test "web and MCP CI remains independent from the native app workflow" do
    workflow = File.read!(@main_workflow_path)

    refute workflow =~ "beeper_bridge"
    refute workflow =~ "Beeper Bridge CI"
  end

  test "all workflows use the immutable Node 24 checkout release" do
    for path <- [@main_workflow_path, @workflow_path, @release_workflow_path] do
      checkout_shas =
        path
        |> File.read!()
        |> then(&Regex.scan(~r/actions\/checkout@([0-9a-f]{40})/, &1, capture: :all_but_first))
        |> List.flatten()

      assert checkout_shas != []
      assert Enum.uniq(checkout_shas) == [@checkout_v7_sha]
    end
  end

  test "the detector runs only for bridge implementation, project, and test inputs", %{
    repo: repo
  } do
    script = detection_script(File.read!(@workflow_path))
    root = commit_file!(repo, "README.md", "root\n")

    refute run_scope!(repo, script, :push, @zero_sha, root)

    {last, results} =
      Enum.reduce(
        [
          {".github/workflows/beeper-bridge-ci.yml", true},
          {".github/workflows/beeper-bridge-release.yml", true},
          {"clients/beeper_bridge/README.md", false},
          {"clients/beeper_bridge/docs/Operations.md", false},
          {"docs/wiki/Testing-and-Contributing.md", false},
          {"apps/mcp/lib/unrelated.ex", false},
          {"clients/beeper_bridge/Package.swift", true},
          {"clients/beeper_bridge/Package.resolved", true},
          {"clients/beeper_bridge/AppHost/Info.plist", true},
          {"clients/beeper_bridge/Sources/UmbrellaBeeperBridge/Bridge.swift", true},
          {"clients/beeper_bridge/Tests/UmbrellaBeeperBridgeTests/BridgeTests.swift", true},
          {"clients/beeper_bridge/UmbrellaBeeperBridgeApp.xcodeproj/project.pbxproj", true}
        ],
        {root, []},
        fn {path, expected}, {base, results} ->
          head = commit_file!(repo, path, "#{path}\n")
          actual = run_scope!(repo, script, :push, base, head)
          {head, [{path, expected, actual} | results]}
        end
      )

    assert Enum.all?(results, fn {_path, expected, actual} -> expected == actual end),
           inspect(Enum.reverse(results))

    rename_head =
      move_file!(
        repo,
        "clients/beeper_bridge/Sources/UmbrellaBeeperBridge/Bridge.swift",
        "apps/mcp/lib/moved_bridge.ex"
      )

    assert run_scope!(repo, script, :push, last, rename_head)

    pr_head =
      commit_file!(
        repo,
        "clients/beeper_bridge/Sources/UmbrellaBeeperBridge/PullRequest.swift",
        "pull request\n"
      )

    assert run_scope!(repo, script, :pull_request, rename_head, pr_head)
  end

  test "a divergent PR ignores bridge changes made only on its base branch", %{repo: repo} do
    script = detection_script(File.read!(@workflow_path))
    common = commit_file!(repo, "README.md", "common\n")

    git!(repo, ["checkout", "--quiet", "-b", "unrelated-pr", common])
    pr_head = commit_file!(repo, "docs/wiki/Home.md", "unrelated pull request\n")

    git!(repo, ["checkout", "--quiet", "-b", "advanced-base", common])

    base_head =
      commit_file!(
        repo,
        "clients/beeper_bridge/Sources/UmbrellaBeeperBridge/BaseOnly.swift",
        "base only\n"
      )

    refute run_scope!(repo, script, :pull_request, base_head, pr_head)
  end

  defp detection_script(workflow) do
    changes = job_block(workflow, "changes")
    marker = "        run: |\n"
    [_before, after_marker] = String.split(changes, marker, parts: 2)

    after_marker
    |> String.split("\n")
    |> Enum.take_while(&(&1 == "" or String.starts_with?(&1, "          ")))
    |> Enum.map(fn
      "" -> ""
      "          " <> line -> line
    end)
    |> Enum.join("\n")
  end

  defp run_scope!(repo, script, event, base, head) do
    output = Path.join(repo, "github-output")
    File.rm(output)

    {pr_base, pr_head, push_base, push_head} =
      case event do
        :pull_request -> {base, head, head, head}
        :push -> {head, head, base, head}
      end

    {log, status} =
      System.cmd("bash", ["-c", script],
        cd: repo,
        stderr_to_stdout: true,
        env: [
          {"EVENT_NAME", Atom.to_string(event)},
          {"PR_BASE_SHA", pr_base},
          {"PR_HEAD_SHA", pr_head},
          {"PUSH_BASE_SHA", push_base},
          {"PUSH_HEAD_SHA", push_head},
          {"RUNNER_TEMP", repo},
          {"GITHUB_OUTPUT", output}
        ]
      )

    assert status == 0, log

    output
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&String.split(&1, "=", parts: 2))
    |> Map.new(fn [key, value] -> {key, value} end)
    |> Map.fetch!("beeper_bridge")
    |> Kernel.==("true")
  end

  defp commit_file!(repo, relative, contents) do
    path = Path.join(repo, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    git!(repo, ["add", "--", relative])
    git!(repo, ["commit", "--quiet", "-m", "change #{relative}"])
    git!(repo, ["rev-parse", "HEAD"]) |> String.trim()
  end

  defp move_file!(repo, from, to) do
    File.mkdir_p!(Path.dirname(Path.join(repo, to)))
    git!(repo, ["mv", "--", from, to])
    git!(repo, ["commit", "--quiet", "-m", "move #{from} out of bridge scope"])
    git!(repo, ["rev-parse", "HEAD"]) |> String.trim()
  end

  defp git!(repo, args) do
    case System.cmd("git", args, cd: repo, stderr_to_stdout: true) do
      {output, 0} -> output
      {output, status} -> flunk("git #{Enum.join(args, " ")} failed (#{status}): #{output}")
    end
  end

  defp step_run_block(workflow, job, step_name) do
    block = job_block(workflow, job)
    marker = "      - name: #{step_name}\n"
    [_before, after_step] = String.split(block, marker, parts: 2)
    [_before_run, after_run] = String.split(after_step, "        run: |\n", parts: 2)

    after_run
    |> String.split("\n")
    |> Enum.take_while(&(&1 == "" or String.starts_with?(&1, "          ")))
    |> Enum.map(fn
      "" -> ""
      "          " <> line -> line
    end)
    |> Enum.join("\n")
  end

  defp job_block(workflow, job) do
    regex = Regex.compile!("(?ms)^  #{Regex.escape(job)}:\\n.*?(?=^  [a-zA-Z0-9_]+:\\n|\\z)")

    case Regex.run(regex, workflow) do
      [block] -> block
      nil -> flunk("missing #{job} job in #{@workflow_path}")
    end
  end
end
