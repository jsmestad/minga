defmodule MingaAgent.Session.FileChangeTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.FileChange
  alias MingaAgent.Tool.Output.Reference

  @path "/file"

  test "cumulative attribution compares content across captures and refuses intervening edits" do
    original = reference("original", "original")
    first = change("first", original, reference("first-after", "first edit"))
    last = reference("second-after", "second edit")
    second = change("second", reference("second-before", "first edit"), last)
    lineage = [second, first]

    assert {:ok, ^original, ^last} = FileChange.cumulative_sides(lineage, @path)

    intervening =
      change("third", reference("third-before", "human edits"), reference("third-after", "third"))

    assert {:error, :discontinuous_file_change} =
             FileChange.cumulative_sides([intervening | lineage], @path)

    deletion = change("delete", reference("delete-before", "second edit"), :absent)
    assert {:ok, ^original, :absent} = FileChange.cumulative_sides([deletion | lineage], @path)
  end

  defp change(call, before_side, after_side) do
    %FileChange{
      identity: {"request", "checkpoint", call},
      path: @path,
      before: before_side,
      after: after_side
    }
  end

  defp reference(id, content) do
    {:ok, token} = Reference.token("cumulative-lineage", String.pad_trailing(id, 32, "_"))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "application/octet-stream",
        bytes: byte_size(content),
        sha256: Reference.digest(content)
      )

    reference
  end
end
