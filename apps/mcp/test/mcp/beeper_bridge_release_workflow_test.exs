defmodule Mcp.BeeperBridgeReleaseWorkflowTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @codeowners_path Path.join(@root, ".github/CODEOWNERS")
  @workflow_path Path.join(@root, ".github/workflows/beeper-bridge-release.yml")
  @validator_path Path.join(@root, "clients/beeper_bridge/scripts/validate-release-version.sh")

  test "release is manual, main-only, namespaced, and app-change scoped" do
    workflow = File.read!(@workflow_path)
    prepare = job_block(workflow, "prepare")

    assert workflow =~ "on:\n  workflow_dispatch:"
    refute workflow =~ ~r/^\s+push:\s*$/m
    refute workflow =~ ~r/^\s+pull_request:\s*$/m
    assert workflow =~ "group: beeper-bridge-release"
    assert workflow =~ "cancel-in-progress: false"

    owner_gate =
      "if: github.ref == 'refs/heads/main' && github.actor == github.repository_owner && github.triggering_actor == github.repository_owner"

    assert prepare =~ owner_gate

    for job <- ["build_unsigned", "sign_and_notarize", "draft_release"] do
      downstream = job_block(workflow, job)
      assert downstream =~ owner_gate
      refute downstream =~ "always()"
    end

    assert prepare =~ "permissions:\n      actions: read\n      contents: read"
    assert prepare =~ "fetch-depth: 0"
    assert prepare =~ "persist-credentials: false"
    assert prepare =~ ~s(tag="beeper-bridge-v${version}")
    assert prepare =~ ~s(git rev-parse --verify "${tag}^{commit}")
    assert prepare =~ "git merge-base --is-ancestor \"$commit\" \"$GITHUB_SHA\""
    assert prepare =~ ~s|--workflow "Beeper Bridge CI"|
    assert prepare =~ "--branch main"
    assert prepare =~ "--json conclusion,databaseId,headBranch,headSha,status"
    assert prepare =~ ~s|run.get("headBranch") == "main"|
    assert prepare =~ "the bridge tag commit has no successful main Beeper Bridge CI run"
    assert prepare =~ ~s|gh run view "$native_run_id" --json jobs|
    assert prepare =~ "macOS Beeper bridge · package · app bundle"
    assert prepare =~ "the bridge tag commit did not run a successful native macOS job"
    assert prepare =~ "bridge version must increase"
    assert prepare =~ "git tag --list 'beeper-bridge-v*' --sort=-v:refname >\"$release_tags\""
    assert prepare =~ ~s|done <"$release_tags"|
    assert prepare =~ "bridge release commit predates the latest bridge release"
    refute prepare =~ "done < <(git tag"
    assert prepare =~ "build_version=\"$((10#$version_major + 1))"
    assert prepare =~ "git diff --quiet --no-renames"
    assert prepare =~ "no bridge application code changed since the prior bridge release"
    assert prepare =~ "diff_status=$?"
    assert prepare =~ "bridge application diff failed"

    scope =
      prepare
      |> String.split("git diff --quiet", parts: 2)
      |> List.last()
      |> String.split("; then", parts: 2)
      |> List.first()

    for path <- [
          "clients/beeper_bridge/AppHost",
          "clients/beeper_bridge/Package.swift",
          "clients/beeper_bridge/Package.resolved",
          "clients/beeper_bridge/Sources",
          "clients/beeper_bridge/UmbrellaBeeperBridgeApp.xcodeproj"
        ] do
      assert scope =~ path
    end

    refute scope =~ "clients/beeper_bridge/README.md"
    refute scope =~ "clients/beeper_bridge/Tests"
    refute scope =~ "docs/"
    refute scope =~ "apps/mcp"
  end

  test "the repository owner reviews every workflow, the release validator, and CODEOWNERS" do
    rules =
      @codeowners_path
      |> File.read!()
      |> String.split("\n", trim: true)

    for path <- [
          "/.github/CODEOWNERS",
          "/.github/workflows/",
          "/clients/beeper_bridge/scripts/validate-release-version.sh"
        ] do
      assert "#{path} @philippgerard" in rules
    end

    refute Enum.any?(rules, &String.starts_with?(&1, "/.github/workflows/beeper-bridge-"))
  end

  test "unsigned build, protected signing, and draft publication keep authority separate" do
    workflow = File.read!(@workflow_path)
    unsigned = job_block(workflow, "build_unsigned")
    signing = job_block(workflow, "sign_and_notarize")
    release = job_block(workflow, "draft_release")

    assert unsigned =~ "needs: prepare"
    assert signing =~ "needs: [prepare, build_unsigned]"
    assert release =~ "needs: [prepare, sign_and_notarize]"

    assert unsigned =~ "runs-on: macos-15"
    assert unsigned =~ "Checkout immutable bridge release commit"
    assert unsigned =~ "CODE_SIGNING_ALLOWED=NO"
    assert unsigned =~ "CODE_SIGNING_REQUIRED=NO"
    assert unsigned =~ "ARCHS='arm64 x86_64'"
    assert unsigned =~ "CURRENT_PROJECT_VERSION=\"$RELEASE_BUILD\""
    assert unsigned =~ "swift test --package-path clients/beeper_bridge"
    assert unsigned =~ ~s|["iconutil", "--convert", "iconset"|
    assert unsigned =~ "expected_icon_files"
    assert unsigned =~ "chr(64)"
    assert unsigned =~ "retention-days: 30"
    refute unsigned =~ "secrets."
    refute unsigned =~ "contents: write"

    assert signing =~ "environment:\n      name: beeper-bridge-release"
    assert signing =~ "permissions:\n      contents: read"
    refute signing =~ "actions/checkout@"
    refute signing =~ "swift build"
    refute signing =~ "swift test"
    assert signing =~ "xcodebuild \\\n            -exportArchive"

    for secret <- [
          "APPLE_CERTIFICATE",
          "APPLE_CERTIFICATE_PASSWORD",
          "APPLE_ID",
          "APPLE_PASSWORD",
          "APPLE_PROVISIONING_PROFILE",
          "APPLE_TEAM_ID"
        ] do
      assert signing =~ "secrets.#{secret}"
      refute unsigned =~ secret
      refute release =~ secret
    end

    for retired_secret <- [
          "APPLE_NOTARY_ISSUER_ID",
          "APPLE_NOTARY_KEY",
          "APPLE_NOTARY_KEY_ID"
        ] do
      refute workflow =~ retired_secret
    end

    assert release =~ "permissions:\n      contents: write"
    assert release =~ "gh release create"
    assert release =~ "--draft"
    assert release =~ "--verify-tag"
    assert release =~ "bridge release tag moved after the artifact was built"
    assert release =~ "bridge release tag moved while the draft was created"
    refute release =~ "environment:"

    for job <- [job_block(workflow, "prepare"), unsigned, signing, release] do
      header = job |> String.split("\n    steps:\n", parts: 2) |> hd()
      refute header =~ ~r/\$\{\{\s*runner\./
    end

    unsigned_paths =
      step_run_block(workflow, "build_unsigned", "Configure unsigned build paths")

    assert unsigned_paths =~ "set -euo pipefail"
    assert unsigned_paths =~ ~s|"${RUNNER_TEMP:?}/UmbrellaBeeperBridgeApp.xcarchive"|
    assert unsigned_paths =~ ~s|"${RUNNER_TEMP:?}/bridge-release-input"|
    assert unsigned_paths =~ ~s|>>"${GITHUB_ENV:?}"|

    signing_paths = step_run_block(workflow, "sign_and_notarize", "Configure signing paths")
    assert signing_paths =~ "set -euo pipefail"
    assert signing_paths =~ ~s|"${RUNNER_TEMP:?}/bridge-release-evidence"|
    assert signing_paths =~ ~s|"${RUNNER_TEMP:?}/bridge-release-input"|
    assert signing_paths =~ ~s|"${RUNNER_TEMP:?}/bridge-release-output"|
    assert signing_paths =~ ~s|>>"${GITHUB_ENV:?}"|
  end

  test "the signed artifact gates Developer ID, exact entitlements, notarization, and integrity" do
    signing = @workflow_path |> File.read!() |> job_block("sign_and_notarize")

    for witness <- [
          "Developer ID Application:",
          "ProvisionsAllDevices",
          "ApplicationIdentifierPrefix",
          "application-prefix",
          "embedded.provisionprofile",
          "com.apple.application-identifier",
          "com.apple.developer.team-identifier",
          "com.apple.security.app-sandbox",
          "com.apple.security.network.client",
          "keychain-access-groups",
          "get-task-allow",
          "archive link or special entry",
          "duplicate archive member",
          "extracted link or special entry",
          "expected_app_files",
          "SIGNED_APP_PATH",
          "COPYFILE_DISABLE=1",
          "Contents/Resources/AppIcon.icns",
          ~s|cmp -s "$unsigned_icon" "$signed_icon"|,
          ~s|plutil -extract CFBundleIconFile|,
          "NSPrivacyCollectedDataTypes",
          "NSPrivacyTrackingDomains",
          ~s|cmp -s "$unsigned_privacy" "$signed_privacy"|,
          "codesign --verify --deep --strict --all-architectures",
          "openssl x509 -checkend 2592000",
          "timedelta(days=30)",
          "Runtime Version=",
          "Timestamp=",
          "xcrun notarytool submit",
          ~s(--apple-id "$APPLE_ID"),
          ~s(--password "$APPLE_PASSWORD"),
          ~s(--team-id "$APPLE_TEAM_ID"),
          "assert result[\"status\"] == \"Accepted\"",
          "assert log.get(\"issues\") in (None, [])",
          "xcrun stapler validate",
          "spctl --assess",
          "hdiutil verify",
          "hdiutil attach -nobrowse -readonly",
          "shasum -a 256"
        ] do
      assert signing =~ witness
    end

    assert signing =~ "security import \"$certificate\""
    refute signing =~ "security import \"$certificate\" -A"
    assert signing =~ ~s|release_entitlements="$RUNNER_TEMP/release-entitlements.plist"|
    assert signing =~ ~s|with (temp / "release-entitlements.plist").open("wb") as handle:|
    assert signing =~ "plistlib.dump(release_entitlements, handle, sort_keys=True)"

    assert signing =~
             ~s|"$release_entitlements" \\\n              "$RUNNER_TEMP/effective-entitlements.plist"|

    release_entitlements =
      signing
      |> String.split("release_entitlements = {", parts: 2)
      |> List.last()
      |> String.split("}", parts: 2)
      |> List.first()

    assert Regex.scan(~r/"([^"]+)":/, release_entitlements, capture: :all_but_first) == [
             ["com.apple.application-identifier"],
             ["com.apple.developer.team-identifier"],
             ["com.apple.security.app-sandbox"],
             ["com.apple.security.network.client"],
             ["keychain-access-groups"]
           ]

    assert release_entitlements =~ ~s|"com.apple.application-identifier": application_id|
    assert release_entitlements =~ ~s|"com.apple.developer.team-identifier": team_id|
    assert release_entitlements =~ ~s|"com.apple.security.app-sandbox": True|
    assert release_entitlements =~ ~s|"com.apple.security.network.client": True|
    assert release_entitlements =~ ~s|"keychain-access-groups": [application_id]|

    resign =
      signing
      |> String.split("codesign --force", parts: 2)
      |> List.last()
      |> String.split("codesign --verify", parts: 2)
      |> List.first()

    for witness <- [
          ~s|--sign "$identity_hash"|,
          "--timestamp",
          "--options runtime",
          ~s|--entitlements "$release_entitlements"|,
          ~s|--keychain "$keychain"|,
          ~s|"$app"|
        ] do
      assert resign =~ witness
    end

    refute resign =~ "--deep"
    refute resign =~ "--preserve-metadata"

    {generation_offset, _length} = :binary.match(signing, "release_entitlements = {")
    {export_offset, _length} = :binary.match(signing, "xcodebuild \\")
    {resign_offset, _length} = :binary.match(signing, "codesign --force")

    {effective_entitlements_offset, _length} =
      :binary.match(signing, ~s|codesign --display --entitlements :- "$app"|)

    assert generation_offset < export_offset
    assert export_offset < resign_offset
    assert resign_offset < effective_entitlements_offset
    assert length(Regex.scan(~r/--apple-id "\$APPLE_ID"/, signing)) == 2
    assert length(Regex.scan(~r/--password "\$APPLE_PASSWORD"/, signing)) == 2
    assert length(Regex.scan(~r/--team-id "\$APPLE_TEAM_ID"/, signing)) == 2
    refute signing =~ ~s(--key "$notary_key")
    refute signing =~ "--key-id"
    refute signing =~ "--issuer"
    assert signing =~ ~s(entitlements["com.apple.application-identifier"] == application_id)
    refute signing =~ ~s(entitlements["application-identifier"])
    assert signing =~ "if grep -q '^Timestamp=none$'"
    assert signing =~ "grep -q '^Identifier=dev.umbrella.beeper-bridge$'"
    refute signing =~ "! grep -q '^Timestamp=none$'"
    refute signing =~ ~s|assert log.get("issues", []) == []|
    assert signing =~ "name: beeper-bridge-release-evidence"
    assert signing =~ "xcodebuild -version"
  end

  test "the archive handoff accepts its exact app shape and rejects unsafe member types" do
    workflow = File.read!(@workflow_path)
    script = step_run_block(workflow, "sign_and_notarize", "Verify unsigned archive transfer")

    root =
      Path.join(
        System.tmp_dir!(),
        "mcp-beeper-release-archive-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    for {kind, expected_marker} <- [
          {"symlink", "archive link or special entry"},
          {"hardlink", "archive link or special entry"},
          {"fifo", "archive link or special entry"},
          {"duplicate", "duplicate archive member"}
        ] do
      {output, status} = run_archive_handoff!(root, script, kind)
      assert status != 0
      assert output =~ expected_marker
    end

    {output, status} = run_archive_handoff!(root, script, "valid")
    assert status == 0, output
    assert output =~ "UmbrellaBeeperBridgeApp.xcarchive.tar.gz: OK"
  end

  test "all external actions are pinned to immutable commits" do
    workflow = File.read!(@workflow_path)

    uses =
      workflow
      |> then(&Regex.scan(~r/^[ \t]*(?:- )?uses: ([^ \t#\r\n]+)/m, &1, capture: :all_but_first))
      |> List.flatten()

    assert uses != []
    assert Enum.all?(uses, &Regex.match?(~r/@[0-9a-f]{40}\z/, &1))
  end

  test "release versions are strict numeric triples without leading zeroes" do
    for version <- ["0.1.0", "1.0.0", "9998.99.99"] do
      assert {^version, 0} = run_validator(version)
    end

    for version <- [
          "",
          "v1.0.0",
          "1",
          "1.0",
          "1.0.0.1",
          "01.0.0",
          "1.00.0",
          "9999.0.0",
          "1.100.0",
          "1.0.100",
          "1.0.x",
          "1.0.0;id"
        ] do
      assert {_message, status} = run_validator(version)
      assert status != 0
    end
  end

  test "release lineage rejects rollback and requires a fresh application delta" do
    root =
      Path.join(
        System.tmp_dir!(),
        "mcp-beeper-release-lineage-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    git!(root, ["init", "--quiet"])
    git!(root, ["config", "user.email", "release-scope@example.com"])
    git!(root, ["config", "user.name", "Release Scope Test"])

    validator = Path.join(root, "clients/beeper_bridge/scripts/validate-release-version.sh")
    File.mkdir_p!(Path.dirname(validator))
    File.cp!(@validator_path, validator)

    first = commit_file!(root, "clients/beeper_bridge/Sources/App.swift", "version one\n")
    second = commit_file!(root, "clients/beeper_bridge/Sources/App.swift", "version two\n")
    git!(root, ["tag", "beeper-bridge-v2.0.0", second])

    script = release_lineage_script()

    {downgrade, downgrade_status} = run_lineage(root, script, "1.5.0", first)
    assert downgrade_status != 0
    assert downgrade =~ "bridge version must increase from 2.0.0"

    {rollback, rollback_status} = run_lineage(root, script, "3.0.0", first)
    assert rollback_status != 0
    assert rollback =~ "bridge release commit predates the latest bridge release"

    docs_only = commit_file!(root, "README.md", "no native change\n")
    {unchanged, unchanged_status} = run_lineage(root, script, "3.0.0", docs_only)
    assert unchanged_status != 0
    assert unchanged =~ "no bridge application code changed since the prior bridge release"

    third = commit_file!(root, "clients/beeper_bridge/Sources/App.swift", "version three\n")
    {fresh, fresh_status} = run_lineage(root, script, "3.0.0", third)
    assert fresh_status == 0, fresh
  end

  defp run_validator(version) do
    case System.cmd("bash", [@validator_path, version], stderr_to_stdout: true) do
      {output, status} -> {String.trim(output), status}
    end
  end

  defp release_lineage_script do
    workflow = File.read!(@workflow_path)
    step = step_run_block(workflow, "prepare", "Validate bridge tag and release scope")
    [_before, lineage_and_outputs] = String.split(step, "release_tags=", parts: 2)

    [lineage, _outputs] =
      String.split(lineage_and_outputs, "\n{\n  printf 'version=%s", parts: 2)

    "set -euo pipefail\nrelease_tags=" <> lineage
  end

  defp run_lineage(repo, script, version, commit) do
    System.cmd("bash", ["-c", script],
      cd: repo,
      stderr_to_stdout: true,
      env: [
        {"RUNNER_TEMP", repo},
        {"version", version},
        {"tag", "beeper-bridge-v#{version}"},
        {"commit", commit}
      ]
    )
  end

  defp commit_file!(repo, relative, contents) do
    path = Path.join(repo, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    git!(repo, ["add", "--", relative])
    git!(repo, ["commit", "--quiet", "-m", "change #{relative}"])
    repo |> git!(["rev-parse", "HEAD"]) |> String.trim()
  end

  defp git!(repo, args) do
    case System.cmd("git", args,
           cd: repo,
           stderr_to_stdout: true,
           env: [
             {"GIT_CONFIG_GLOBAL", "/dev/null"},
             {"GIT_CONFIG_SYSTEM", "/dev/null"},
             {"GIT_TERMINAL_PROMPT", "0"}
           ]
         ) do
      {output, 0} -> output
      {output, status} -> flunk("git #{Enum.join(args, " ")} failed (#{status}): #{output}")
    end
  end

  defp run_archive_handoff!(root, script, kind) do
    input = Path.join(root, "input-#{kind}")
    runner = Path.join(root, "runner-#{kind}")
    archive = Path.join(input, "UmbrellaBeeperBridgeApp.xcarchive.tar.gz")
    File.mkdir_p!(input)
    File.mkdir_p!(runner)

    python = ~S'''
    import io
    import plistlib
    import sys
    import tarfile

    archive_path, kind = sys.argv[1:]
    root = "UmbrellaBeeperBridgeApp.xcarchive"
    app = f"{root}/Products/Applications/UmbrellaBeeperBridgeApp.app"

    directories = [
        f"{root}/Products",
        f"{root}/Products/Applications",
        app,
        f"{app}/Contents",
        f"{app}/Contents/MacOS",
        f"{app}/Contents/Resources",
    ]
    files = [
        f"{root}/Info.plist",
        f"{app}/Contents/Info.plist",
        f"{app}/Contents/MacOS/UmbrellaBeeperBridgeApp",
        f"{app}/Contents/PkgInfo",
        f"{app}/Contents/Resources/AppIcon.icns",
        f"{app}/Contents/Resources/PrivacyInfo.xcprivacy",
    ]

    with tarfile.open(archive_path, "w:gz") as archive:
        for name in directories:
            member = tarfile.TarInfo(name)
            member.type = tarfile.DIRTYPE
            member.mode = 0o755
            archive.addfile(member)

        for name in files:
            if name.endswith("PrivacyInfo.xcprivacy"):
                content = plistlib.dumps({
                    "NSPrivacyCollectedDataTypes": [],
                    "NSPrivacyTracking": False,
                    "NSPrivacyTrackingDomains": [],
                })
            else:
                content = b"fixture"
            member = tarfile.TarInfo(name)
            member.mode = 0o644
            member.size = len(content)
            archive.addfile(member, io.BytesIO(content))

        if kind != "valid":
            bad = tarfile.TarInfo(f"{app}/Contents/unsafe")
            if kind == "symlink":
                bad.type = tarfile.SYMTYPE
                bad.linkname = "/tmp/target"
            elif kind == "hardlink":
                bad.type = tarfile.LNKTYPE
                bad.linkname = f"{root}/Info.plist"
            elif kind == "fifo":
                bad.type = tarfile.FIFOTYPE
            elif kind == "duplicate":
                bad = tarfile.TarInfo(f"{root}/Info.plist")
                bad.size = 0
            else:
                raise AssertionError(kind)
            archive.addfile(bad)
    '''

    {_output, 0} =
      System.cmd("python3", ["-c", python, archive, kind], stderr_to_stdout: true)

    digest =
      archive |> File.read!() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

    File.write!(
      Path.join(input, "UmbrellaBeeperBridgeApp.xcarchive.tar.gz.sha256"),
      "#{digest}  UmbrellaBeeperBridgeApp.xcarchive.tar.gz\n"
    )

    System.cmd("bash", ["-c", script],
      stderr_to_stdout: true,
      env: [{"INPUT_PATH", input}, {"RUNNER_TEMP", runner}]
    )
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
