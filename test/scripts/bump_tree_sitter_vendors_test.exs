defmodule Minga.Scripts.BumpTreeSitterVendorsTest do
  # Runs the Ruby bump script's functions in a Ruby process, an OS process.
  use ExUnit.Case, async: false

  @moduletag :heavy

  @script Path.join([File.cwd!(), "scripts", "bump-tree-sitter-vendors.rb"])
  @ls_remote Path.join([
               File.cwd!(),
               "test",
               "fixtures",
               "tree_sitter_vendors",
               "ls_remote_tree_sitter.txt"
             ])

  test "the newest version tag is read from real git ls-remote output" do
    assert ruby("puts latest_semver_tag(File.read(ARGV[0]))", [@ls_remote]) == "v0.27.2"
  end

  test "output with no version tags has no newest tag" do
    assert ruby(~S|p latest_semver_tag("abc\trefs/tags/nightly\n")|) == "nil"
  end

  test "a release is newer only when its version is higher" do
    assert ruby(~S"""
           p [
             newer?("v0.27.2", "v0.26.8"),
             newer?("0.22.0", "0.17"),
             newer?("v0.26.14", "v0.26.0"),
             newer?("v0.26.8", "v0.26.8"),
             newer?("v0.26.8", "v0.27.2")
           ]
           """) == "[true, true, true, false, false]"
  end

  defp ruby(code, args \\ []) do
    {output, 0} =
      System.cmd("ruby", ["-r", @script, "-e", code, "--" | args], stderr_to_stdout: true)

    String.trim(output)
  end
end
