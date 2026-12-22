defmodule Mcp.DockerProvenanceTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../../", __DIR__)
  @script Path.join(@root, "scripts/docker-source-revision")
  @dockerignore Path.join(@root, ".dockerignore")
  @dockerfile Path.join(@root, "Dockerfile")
  @revision "0123456789abcdef0123456789abcdef01234567"
  @other_revision "fedcba9876543210fedcba9876543210fedcba98"

  test "Docker context allowlists only the Git files needed for provenance" do
    allowed_git_patterns =
      @dockerignore
      |> File.read!()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&String.starts_with?(&1, "!.git"))

    assert allowed_git_patterns == [
             "!.git/",
             "!.git/HEAD",
             "!.git/refs/",
             "!.git/refs/heads/",
             "!.git/refs/heads/**"
           ]

    dockerfile = File.read!(@dockerfile)
    assert dockerfile =~ "test ! -e .git/config"
    assert dockerfile =~ "test ! -e .git/objects"
    assert dockerfile =~ "test ! -e .git/logs"
  end

  test "resolves the checked-out loose branch ref" do
    git_dir = git_dir!()
    write!(git_dir, "HEAD", "ref: refs/heads/main\n")
    write!(git_dir, "refs/heads/main", "#{@revision}\n")

    assert run(git_dir, "unknown") == {"01234567\n", 0}
  end

  test "resolves a detached HEAD" do
    git_dir = git_dir!()
    write!(git_dir, "HEAD", "#{@revision}\n")

    assert run(git_dir, "unknown") == {"01234567\n", 0}
  end

  test "uses a valid caller revision when Git metadata is unavailable" do
    missing_git_dir = Path.join(tmp_dir!(), "missing")

    assert run(missing_git_dir, String.upcase(@revision)) == {"01234567\n", 0}
  end

  test "accepts a caller revision that matches the checkout" do
    git_dir = git_dir!()
    write!(git_dir, "HEAD", "ref: refs/heads/main\n")
    write!(git_dir, "refs/heads/main", "#{@revision}\n")

    assert run(git_dir, "01234567") == {"01234567\n", 0}
    assert run(git_dir, @revision) == {"01234567\n", 0}
  end

  test "rejects a caller revision that disagrees with the checkout" do
    git_dir = git_dir!()
    write!(git_dir, "HEAD", "ref: refs/heads/main\n")
    write!(git_dir, "refs/heads/main", "#{@revision}\n")

    {output, status} = run(git_dir, @other_revision)

    assert status != 0
    assert output =~ "VCS_REF does not match"
  end

  test "rejects malformed caller revisions and unsafe symbolic refs" do
    assert {output, status} = run(Path.join(tmp_dir!(), "missing"), "not-a-revision")
    assert status != 0
    assert output =~ "VCS_REF must be"

    git_dir = git_dir!()
    write!(git_dir, "HEAD", "ref: refs/heads/../../config\n")

    assert {output, status} = run(git_dir, "unknown")
    assert status != 0
    assert output =~ "unsafe symbolic HEAD ref"
  end

  test "returns unknown only when neither source can identify the revision" do
    assert run(Path.join(tmp_dir!(), "missing"), "unknown") == {"unknown\n", 0}
  end

  defp run(git_dir, requested) do
    System.cmd("sh", [@script, git_dir, requested], stderr_to_stdout: true)
  end

  defp git_dir! do
    dir = Path.join(tmp_dir!(), ".git")
    File.mkdir_p!(dir)
    dir
  end

  defp tmp_dir! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "mcp-docker-provenance-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp write!(git_dir, relative, contents) do
    path = Path.join(git_dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end
end
