defmodule MingaAgent.DraftSnapshotTest do
  use ExUnit.Case, async: true

  alias MingaAgent.DraftSnapshot

  test "checks record shape, inline bytes, and the exact cursor in that order" do
    draft = %{
      "version" => 1,
      "text" => "界",
      "cursor" => [0, 1],
      "paste_blocks" => [[String.duplicate("x", 1_048_576), false]],
      "attachments" => []
    }

    assert DraftSnapshot.decode(draft) == {:error, :draft_too_large}

    malformed = %{draft | "cursor" => [0]}
    assert DraftSnapshot.decode(malformed) == {:error, :invalid_draft_snapshot}

    draft = %{draft | "paste_blocks" => []}
    assert DraftSnapshot.decode(draft) == {:error, :invalid_draft_snapshot}

    valid = %{draft | "cursor" => [0, 3]}
    assert {:ok, %DraftSnapshot{cursor: {0, 3}}} = DraftSnapshot.decode(valid)
  end

  test "rejects invalid UTF-8 beyond the cursor's line" do
    draft = %{
      "version" => 1,
      "text" => <<?a, ?\n, 255>>,
      "cursor" => [0, 0],
      "paste_blocks" => [],
      "attachments" => []
    }

    assert DraftSnapshot.decode(draft) == {:error, :invalid_draft_snapshot}
  end
end
