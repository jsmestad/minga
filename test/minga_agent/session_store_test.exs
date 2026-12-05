defmodule MingaAgent.SessionStoreTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStores
  alias MingaAgent.ArtifactSupervisor
  alias MingaAgent.Branch
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.Session.FileChange
  alias MingaAgent.Session.JobLedger
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Attachment
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.SessionStore
  alias MingaAgent.TranscriptEntry
  alias MingaAgent.ToolCall
  alias MingaAgent.TurnUsage
  alias ReqLLM.Context

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  # A session that started and was never prompted: its transcript holds only the start notice.
  defp never_prompted(id) do
    %{
      sample_data(id)
      | messages: [{:system, "Session started", :info}],
        message_ids: [10],
        pinned_ids: MapSet.new(),
        branches: []
    }
  end

  defp sample_data(id \\ "test-session-1") do
    %{
      id: id,
      timestamp: DateTime.to_iso8601(DateTime.utc_now()),
      last_message_at: DateTime.to_iso8601(DateTime.utc_now()),
      title: "Hello, how are you?",
      model_name: "claude-sonnet-4",
      provider_name: "native",
      messages: [
        {:system, "Session started", :info},
        {:user, "Hello, how are you?"},
        {:assistant, "I'm doing great!"},
        {:tool_call,
         %ToolCall{
           id: "tc1",
           name: "read_file",
           args: %{"path" => "lib/foo.ex"},
           status: :complete,
           result: "defmodule Foo do\nend",
           is_error: false,
           collapsed: true,
           auto_approved_scope: :session,
           started_at: nil,
           duration_ms: 42
         }},
        {:thinking, "Let me think about this...", true},
        {:usage, %TurnUsage{input: 100, output: 50, cache_read: 200, cache_write: 0, cost: 0.003}}
      ],
      message_ids: [10, 20, 30, 40, 50, 60],
      pinned_ids: MapSet.new([20, 50]),
      usage: %TurnUsage{input: 100, output: 50, cache_read: 200, cache_write: 0, cost: 0.003},
      continuation: Continuation.new(),
      branches: [
        Branch.new(
          "branch-1",
          [TranscriptEntry.new(8, {:user, "branch prompt"})],
          ~U[2026-01-01 00:00:00Z]
        )
      ],
      memory: "- [2026-01-01 00:00 UTC] Use concise answers\n"
    }
  end

  describe "persisted tool sources" do
    test "restores each reused call ID from its own committed receipt", %{tmp_dir: dir} do
      first = %FileChange{
        identity: {"request-one", "checkpoint-one", "call"},
        path: Path.join(dir, "one/review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      second = %FileChange{
        first
        | identity: {"request-two", "checkpoint-two", "call"},
          path: Path.join(dir, "two/review.txt")
      }

      first_source = %{identity: first.identity, path: first.path}
      second_source = %{identity: second.identity, path: second.path}
      first_tool = completed_source_tool(first_source, "first edit")
      second_tool = completed_source_tool(second_source, "second edit")

      unlinked = %FileChange{first | identity: {"request-three", "checkpoint-three", "call"}}

      unlinked_tool =
        ToolCall.new("call", "write_file", %{"path" => "review.txt"}, unlinked.identity)
        |> ToolCall.complete("old unlinked edit")

      branch =
        Branch.new(
          "earlier",
          [TranscriptEntry.new(10, {:tool_call, first_tool})],
          ~U[2026-01-01 00:00:00Z]
        )

      data =
        sample_data("source-reuse")
        |> Map.merge(%{
          messages: [
            {:tool_call, first_tool},
            {:tool_call, second_tool},
            {:tool_call, unlinked_tool}
          ],
          message_ids: [10, 20, 30],
          pinned_ids: MapSet.new([10]),
          branches: [branch],
          file_changes: [unlinked, second, first]
        })

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, restored} = SessionStore.load(data.id, dir)

      assert [
               {:tool_call, %ToolCall{source: ^first_source, result: "first edit"}},
               {:tool_call, %ToolCall{source: ^second_source, result: "second edit"}},
               {:tool_call, %ToolCall{source: nil, result: "old unlinked edit"}}
             ] = restored.messages

      assert [restored_branch] = restored.branches
      assert [{:tool_call, %ToolCall{source: ^first_source}}] = Branch.messages(restored_branch)
      assert restored.message_ids == [10, 20, 30]
      assert restored.file_changes == [unlinked, second, first]
    end

    test "unverified sources stay unlinked without dropping committed changes", %{tmp_dir: dir} do
      receipt = %FileChange{
        identity: {"request", "checkpoint", "call"},
        path: Path.join(dir, "one/review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      other_path = Path.join(dir, "two/review.txt")
      other_identity = {"other-request", "other-checkpoint", "call"}
      source = %{identity: receipt.identity, path: receipt.path}

      cases = [
        {"missing", [], source},
        {"unverified", [%FileChange{receipt | source_verified?: false}], source},
        {"wrong-identity", [%FileChange{receipt | identity: other_identity}], source},
        {"wrong-path", [%FileChange{receipt | path: other_path}], source},
        {"duplicate", [receipt, receipt], source},
        {"ambiguous", [receipt, %FileChange{receipt | path: other_path}], source},
        {"deleted", [%FileChange{receipt | before: :unavailable, after: :absent}], source}
      ]

      for {id, changes, offered_source} <- cases do
        tool = completed_source_tool(offered_source, "completed edit")

        branch =
          Branch.new(
            "earlier",
            [TranscriptEntry.new(10, {:tool_call, tool})],
            ~U[2026-01-01 00:00:00Z]
          )

        data =
          sample_data("source-" <> id)
          |> Map.merge(%{
            messages: [{:tool_call, tool}],
            message_ids: [10],
            pinned_ids: MapSet.new(),
            branches: [branch],
            file_changes: changes
          })

        assert :ok = SessionStore.save(data, dir)
        assert {:ok, restored} = SessionStore.load(data.id, dir)
        key = receipt.identity

        assert [
                 {:tool_call,
                  %ToolCall{source: nil, invocation_key: ^key, result: "completed edit"}}
               ] =
                 restored.messages

        assert [restored_branch] = restored.branches
        assert [{:tool_call, %ToolCall{source: nil}}] = Branch.messages(restored_branch)
        assert restored.file_changes == changes
      end
    end

    test "old versioned records preserve file changes without trusting source metadata", %{
      tmp_dir: dir
    } do
      receipt = %FileChange{
        identity: {"request", "checkpoint", "call"},
        path: Path.join(dir, "review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      source = %{identity: receipt.identity, path: receipt.path}

      data =
        sample_data("legacy-source")
        |> Map.merge(%{
          messages: [{:tool_call, completed_source_tool(source, "completed edit")}],
          message_ids: [10],
          pinned_ids: MapSet.new(),
          branches: [],
          file_changes: [receipt]
        })

      assert :ok = SessionStore.save(data, dir)
      legacy = read_saved_record(dir, data.id) |> Map.put("version", 5)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      File.write!(path, JSON.encode!(legacy))

      assert {:ok, restored} = SessionStore.load(data.id, dir)

      assert [{:tool_call, %ToolCall{source: nil, invocation_key: nil, result: "completed edit"}}] =
               restored.messages

      assert restored.file_changes == [receipt]
      assert :ok = SessionStore.save(restored, dir)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{source: nil}}]}} =
               SessionStore.load(data.id, dir)
    end

    test "legacy import strips source metadata from active and frozen history", %{tmp_dir: dir} do
      receipt = %FileChange{
        identity: {"request", "checkpoint", "call"},
        path: Path.join(dir, "review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      tool = %{
        "type" => "tool_call",
        "id" => "call",
        "name" => "write_file",
        "status" => "complete",
        "result" => "completed edit",
        "invocation_key" => Tuple.to_list(receipt.identity),
        "source" => %{"identity" => Tuple.to_list(receipt.identity), "path" => receipt.path}
      }

      legacy = %{
        "version" => 1,
        "id" => "legacy-import-source",
        "timestamp" => "2026-01-01T00:00:00Z",
        "model_name" => "test-model",
        "messages" => [tool],
        "branches" => [
          %{
            "name" => "earlier",
            "messages" => [Map.put(tool, "invocation_key", "unknown-format")],
            "created_at" => "2026-01-01T00:00:00Z"
          }
        ],
        "file_changes" => [FileChange.encode(receipt)],
        "usage" => %{}
      }

      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      path = Path.join(sessions_dir, "legacy-import-source.json")
      original = JSON.encode!(legacy)
      File.write!(path, original)

      assert {:ok, imported} = SessionStore.load_legacy("legacy-import-source", dir)

      assert [{:tool_call, %ToolCall{source: nil, invocation_key: nil, result: "completed edit"}}] =
               imported.messages

      assert [branch] = imported.branches
      assert [{:tool_call, %ToolCall{source: nil, invocation_key: nil}}] = Branch.messages(branch)

      assert :ok = SessionStore.save(%{imported | id: "imported-source"}, dir)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{source: nil}}]}} =
               SessionStore.load("imported-source", dir)

      assert File.read!(path) == original
    end
  end

  defp completed_source_tool(source, result) do
    ToolCall.new("call", "write_file", %{"path" => "review.txt"}, source.identity)
    |> ToolCall.complete(result)
    |> ToolCall.bind_source(source)
  end

  test "saves checklist facts without changing the conversation or its unsent draft", %{
    tmp_dir: dir
  } do
    data = sample_data("checklist-with-draft")
    draft = draft_snapshot("Unsent alongside the checklist")

    tasks = [
      %{
        "id" => "review",
        "description" => "Review",
        "status" => "blocked",
        "note" => "Waiting for a decision"
      }
    ]

    assert {:ok, checklist} = MingaAgent.Checklist.replace(MingaAgent.Checklist.new(), 0, tasks)

    assert :ok = SessionStore.save(data, dir)
    assert {:ok, previous} = SessionStore.load(data.id, dir)
    refute Map.has_key?(previous, :checklist)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
    assert :ok = SessionStore.save(Map.put(data, :checklist, checklist), dir)
    assert {:ok, restored} = SessionStore.load(data.id, dir)
    assert Map.delete(restored, :checklist) == previous

    assert MingaAgent.Checklist.snapshot(restored.checklist) ==
             MingaAgent.Checklist.snapshot(checklist)

    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
  end

  test "rename only acknowledges a durable name and leaves the draft and transcript intact", %{
    tmp_dir: dir
  } do
    data = sample_data()
    draft = draft_snapshot("Keep this draft")
    assert :ok = SessionStore.save(data, dir)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
    path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
    before = File.read!(path)
    refused = [fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}]

    assert {:error, :disk_full} =
             SessionStore.rename_conversation(data.id, "Rejected", dir, refused)

    assert File.read!(path) == before

    interrupted = [fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}]

    assert {:ok, "Review"} =
             SessionStore.rename_conversation(data.id, "Review", dir, interrupted)

    assert {:ok, %{title: "Review"}} = SessionStore.load(data.id, dir)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
    after_rename = path |> File.read!() |> JSON.decode!()

    assert pop_in(after_rename, ["conversation", "custom_title"]) ==
             {"Review", JSON.decode!(before)}
  end

  test "rename rejects malformed, unknown, and duplicate artifact options after ID and title validation",
       %{tmp_dir: dir} do
    duplicates = [fault_injector: nil, fault_injector: nil]

    for opts <- [[:not_a_keyword], [unknown: nil], duplicates] do
      assert {:error, :invalid_artifact_options} =
               SessionStore.rename_conversation("valid-id", "Review", dir, opts)
    end

    assert {:error, :invalid_session_id} =
             SessionStore.rename_conversation("..", "", dir, duplicates)

    assert {:error, :invalid_session_title} =
             SessionStore.rename_conversation("valid-id", "", dir, duplicates)
  end

  test "queue save refuses before rename and confirms the exact queue after rename", %{
    tmp_dir: dir
  } do
    data = sample_data()
    draft = draft_snapshot("Unsubmitted input")
    assert :ok = SessionStore.save(data, dir)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)

    inputs =
      {3, [{1, 1, "Steer", [], nil}], [{2, 1, "Queue next", [], nil}],
       [{2, "queue-submission-token01", :follow_up, 2}]}

    candidate = Map.put(data, :pending_inputs, inputs)

    refused = [
      confirm_queue_commit: true,
      fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}
    ]

    assert {:error, :disk_full} = SessionStore.save(candidate, dir, refused)
    assert {:ok, previous} = SessionStore.load(data.id, dir)
    refute Map.get(previous, :pending_inputs)

    interrupted = [
      confirm_queue_commit: true,
      fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}
    ]

    assert :ok = SessionStore.save(candidate, dir, interrupted)
    assert {:ok, %{pending_inputs: ^inputs}} = SessionStore.load(data.id, dir)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
  end

  describe "draft snapshots" do
    test "selection capture rejects stale writes and keeps exact bytes after interrupted publication",
         %{tmp_dir: dir} do
      id = "selection-draft"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      draft = draft_snapshot("Already typed")
      text = "selected 日本語\n"
      selection = {:selection, "note.ex", "note.ex selection", text}

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir, opts)

      assert {:error, {:stale_draft_revision, 1}} =
               SessionStore.attach_text(id, 0, draft, selection, dir, opts)

      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :refused}}] ++ opts

      assert {:error, :refused} =
               SessionStore.attach_text(id, 1, draft, selection, dir, refused)

      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      uncertain = [fault_injector: %{after_session_snapshot_rename: {:error, :uncertain}}] ++ opts

      assert {:ok, 2, attachment} =
               SessionStore.attach_text(id, 1, draft, selection, dir, uncertain)

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, 2, %DraftSnapshot{text: "Already typed", attachments: [^attachment]}} =
               SessionStore.read_presentation(id, dir, opts)

      identity = DraftAttachment.identity(attachment)

      assert {:ok, ^attachment, ^text} =
               SessionStore.read_draft_attachment(id, identity, dir, opts)

      assert {:error, :attachment_not_in_draft} =
               SessionStore.read_draft_attachment("other-record", identity, dir, opts)

      assert {:ok, 3} = SessionStore.save_attachment_removal(id, 2, draft, dir, uncertain)
      assert {:ok, 3, ^draft} = SessionStore.read_presentation(id, dir, opts)

      assert {:error, {:stale_draft_revision, 3}} =
               SessionStore.attach_text(id, 2, draft, selection, dir, opts)

      assert {:error, :attachment_not_in_draft} =
               SessionStore.read_draft_attachment(id, identity, dir, opts)

      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)
      assert {:error, :enoent} = SessionStore.load(id, dir, opts)
    end

    test "attached admission consumes the draft only once when directory sync is interrupted", %{
      tmp_dir: dir
    } do
      id = "selection-admission"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      draft = draft_snapshot("Explain this")
      selection = {:selection, "note.ex", "note.ex", "selected text"}

      assert {:ok, 1, attachment} =
               SessionStore.attach_text(id, 0, draft, selection, dir, opts)

      admission = sample_data(id)
      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}] ++ opts
      assert {:error, :disk_full} = SessionStore.save_submitted_draft(admission, 1, dir, refused)

      assert {:ok, 1, %DraftSnapshot{attachments: [^attachment]}} =
               SessionStore.read_presentation(id, dir, opts)

      assert {:error, :enoent} = SessionStore.load(id, dir, opts)

      interrupted =
        [fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}] ++ opts

      assert :ok = SessionStore.save_submitted_draft(admission, 1, dir, interrupted)
      assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir, opts)

      assert {:ok, %{messages: [_, {:user, "Hello, how are you?"} | _]}} =
               SessionStore.load(id, dir, opts)

      assert {:error, {:stale_draft_revision, 2}} =
               SessionStore.save_submitted_draft(admission, 1, dir, opts)
    end

    test "queue admission transfers the captured artifact from the exact consumed draft", %{
      tmp_dir: dir
    } do
      id = "queue-attachment-admission"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      prior = draft_snapshot("Explain this")
      selected_text = "original captured text"

      assert {:ok, 1, {:selection, _, _, _, {:snapshot, _ref}} = attachment} =
               SessionStore.attach_text(
                 id,
                 0,
                 prior,
                 {:selection, "note.ex", "note.ex", selected_text},
                 dir,
                 opts
               )

      content = [ReqLLM.Message.ContentPart.text(selected_text)]

      inputs =
        {2, [{1, 1, content, [attachment], prior.text}], [],
         [{1, "queue-submission-token01", :steering, 2}]}

      candidate = Map.put(sample_data(id), :pending_inputs, inputs)

      refused = [
        {:fault_injector, %{before_session_snapshot_rename: {:error, :disk_full}}} | opts
      ]

      assert {:error, :disk_full} = SessionStore.save_queued_draft(candidate, 1, dir, refused)

      assert {:ok, 1, %DraftSnapshot{attachments: [^attachment]}} =
               SessionStore.read_presentation(id, dir, opts)

      assert :ok = SessionStore.save_queued_draft(candidate, 1, dir, opts)
      assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, %{pending_inputs: ^inputs}} = SessionStore.load(id, dir, opts)
      assert {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      assert {:ok, ^selected_text} = DraftAttachment.read_text(store, attachment)
    end

    test "draft-only records do not impersonate a conversation and survive its first save", %{
      tmp_dir: dir
    } do
      data = sample_data("draft-before-first-turn")
      draft = draft_snapshot("Unsent")

      assert {:ok, 0, nil} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert {:error, :enoent} = SessionStore.load(data.id, dir)
      assert SessionStore.list(dir) == []
      assert {:ok, :draft_only} = SessionStore.load_recoverable(data.id, dir)
      record_id = data.id
      assert [{:draft_only, ^record_id, timestamp}] = SessionStore.list_recoverable(dir)
      assert {:ok, _time, 0} = DateTime.from_iso8601(timestamp)

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, saved} = SessionStore.load(data.id, dir)
      assert saved.messages == data.messages
      assert saved.message_ids == data.message_ids
      assert [{:conversation, %{id: ^record_id}}] = SessionStore.list_recoverable(dir)
    end

    test "a conversation never prompted is not listed unless it holds a draft, and stays on disk",
         %{
           tmp_dir: dir
         } do
      prompted = sample_data("prompted")
      empty = never_prompted("never-prompted")
      drafted = never_prompted("never-prompted-draft")

      for data <- [prompted, empty, drafted], do: assert(:ok = SessionStore.save(data, dir))

      assert {:ok, 1} =
               SessionStore.save_presentation(drafted.id, 0, draft_snapshot("Unsent"), dir)

      listed = for {:conversation, %{id: id}} <- SessionStore.list_recoverable(dir), do: id
      assert Enum.sort(listed) == ["never-prompted-draft", "prompted"]

      # Left out of the list, never deleted.
      assert {:ok, _record} = SessionStore.load("never-prompted", dir)
    end

    test "conversation and draft writes preserve each other and reject conflicting retries", %{
      tmp_dir: dir
    } do
      data = sample_data("conversation-first")
      draft = draft_snapshot("Recovered\n界")
      replacement = draft_snapshot("Do not overwrite")

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)

      assert {:error, {:stale_draft_revision, 1}} =
               SessionStore.save_presentation(data.id, 0, replacement, dir)

      assert {:ok, saved} = SessionStore.load(data.id, dir)
      assert saved.messages == data.messages
      assert saved.pinned_ids == data.pinned_ids

      assert {:ok, 2} = SessionStore.save_presentation(data.id, 1, nil, dir)
      assert {:ok, 2, nil} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, ^saved} = SessionStore.load(data.id, dir)
    end

    test "adding a draft to an older conversation preserves its on-disk payload", %{tmp_dir: dir} do
      data = sample_data("existing-version-five")
      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

      legacy =
        path
        |> File.read!()
        |> JSON.decode!()
        |> Map.merge(%{"version" => 5, "remote_token" => "existing-token"})

      File.write!(path, JSON.encode!(legacy))

      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      assert {:ok, 0, nil} = SessionStore.read_presentation(data.id, dir)

      draft = %DraftSnapshot{
        text: "Draft\n界",
        cursor: {1, 3},
        paste_blocks: [{"First\nSecond", true}],
        attachments: [{:file, "src/a.ex", "A", "observed-revision", :live}]
      }

      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert {:ok, ^loaded} = SessionStore.load(data.id, dir)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
      assert %{"conversation" => ^legacy} = path |> File.read!() |> JSON.decode!()

      assert {:ok, "existing-token"} =
               SessionStore.establish_remote_token(data.id, "candidate", dir)
    end

    test "automatic pruning keeps old records with drafts until the draft is cleared", %{
      tmp_dir: dir
    } do
      data = %{sample_data("old-unsent") | timestamp: "2025-01-01T00:00:00Z"}
      draft = draft_snapshot("Keep this unsent draft")
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert SessionStore.prune(30, dir) == 0
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, 2} = SessionStore.save_presentation(data.id, 1, nil, dir)
      assert SessionStore.prune(30, dir) == 1
      assert {:error, :enoent} = SessionStore.load(data.id, dir)
    end

    test "an unsupported draft version cannot be silently discarded by either writer", %{
      tmp_dir: dir
    } do
      data = sample_data("future-draft")
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft_snapshot("First"), dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

      future =
        path
        |> File.read!()
        |> JSON.decode!()
        |> put_in(["presentation", "draft", "version"], 999)
        |> JSON.encode!()

      File.write!(path, future)

      assert {:error, {:unknown_draft_version, 999}} =
               SessionStore.read_presentation(data.id, dir)

      assert {:error, {:unknown_draft_version, 999}} = SessionStore.save(data, dir)

      assert {:error, {:unknown_draft_version, 999}} =
               SessionStore.save_presentation(data.id, 1, draft_snapshot("Replacement"), dir)

      assert File.read!(path) == future
    end

    test "a draft outside the envelope cannot become a read or pin authority", %{tmp_dir: dir} do
      id = "misplaced-draft"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {sent, sent_delivery} = store_output(store, "sent", "committed", "text/plain")
      {unsent, unsent_delivery} = store_output(store, "unsent", "not committed", "text/plain")
      data = data_with_output(id, sent, Continuation.new())
      assert :ok = SessionStore.save(data, dir, opts)
      assert :ok = ArtifactStore.release(store, sent_delivery)

      draft = captured_draft(unsent.reference)
      {:ok, draft_payload} = DraftSnapshot.encode(draft)
      path = Path.join(SessionStore.sessions_dir(dir), "#{id}.json")
      %{"version" => 6} = conversation = path |> File.read!() |> JSON.decode!()

      corrupt =
        JSON.encode!(
          Map.put(conversation, "presentation", %{"revision" => 1, "draft" => draft_payload})
        )

      File.write!(path, corrupt)

      assert {:error, :invalid_draft_snapshot} = SessionStore.read_presentation(id, dir, opts)
      assert {:error, :invalid_draft_snapshot} = SessionStore.save(data, dir, opts)

      assert {:error, :invalid_draft_snapshot} =
               SessionStore.save_presentation(id, 0, draft, dir, opts)

      assert File.read!(path) == corrupt

      assert :ok = ArtifactStore.release(store, unsent_delivery)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "committed"}} =
               ArtifactStore.fetch(store, sent.reference, sent.selection)

      assert {:error, :expired} = ArtifactStore.fetch(store, unsent.reference, unsent.selection)
    end

    test "an envelope cannot hide invalid nested conversation authority", %{tmp_dir: dir} do
      data = sample_data("nested-conversation-authority")
      draft = draft_snapshot("Keep this draft")
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      valid = path |> File.read!() |> JSON.decode!()

      bad_generation =
        put_in(valid, ["conversation", "artifact_generation"], String.duplicate("0", 64))

      misplaced_draft = put_in(valid, ["conversation", "presentation"], valid["presentation"])

      for {record, reason} <- [
            {bad_generation, :invalid_session_record},
            {misplaced_draft, :invalid_draft_snapshot}
          ] do
        corrupt = JSON.encode!(record)
        File.write!(path, corrupt)

        assert {:error, ^reason} = SessionStore.load_recoverable(data.id, dir)
        assert {:error, ^reason} = SessionStore.read_presentation(data.id, dir)
        assert {:error, ^reason} = SessionStore.save_presentation(data.id, 1, draft, dir)
        assert {:error, ^reason} = SessionStore.save_submitted_draft(data, 1, dir, [])
        assert File.read!(path) == corrupt
      end
    end

    test "invalid UTF-8 coordinates and oversized pasted drafts cannot replace durable text", %{
      tmp_dir: dir
    } do
      id = "draft-boundaries"
      original = draft_snapshot("Unsent")
      assert {:ok, 1} = SessionStore.save_presentation(id, 0, original, dir)

      bad_cursor = %DraftSnapshot{draft_snapshot("界") | cursor: {0, 1}}

      assert {:error, :invalid_draft_snapshot} =
               SessionStore.save_presentation(id, 1, bad_cursor, dir)

      too_large = %DraftSnapshot{
        original
        | paste_blocks: [{String.duplicate("x", 1_048_576), false}]
      }

      assert {:error, :draft_too_large} = SessionStore.save_presentation(id, 1, too_large, dir)
      assert {:ok, 1, ^original} = SessionStore.read_presentation(id, dir)
    end

    test "checklist-only evidence remains pinned across ordinary draft writes", %{tmp_dir: dir} do
      id = "checklist-evidence"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "check-result", "verified evidence", "text/plain")

      tasks = [
        %{
          "id" => "check",
          "description" => "Record verified evidence",
          "status" => "done",
          "result_ref" => output.reference
        }
      ]

      assert {:ok, checklist} = MingaAgent.Checklist.replace(MingaAgent.Checklist.new(), 0, tasks)
      data = Map.put(sample_data(id), :checklist, checklist)

      assert :ok = SessionStore.save(data, dir, opts)
      assert :ok = ArtifactStore.release(store, delivery)

      assert {:ok, 1} =
               SessionStore.save_presentation(id, 0, draft_snapshot("Keep editing"), dir, opts)

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "verified evidence"}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert {:ok, %{checklist: restored}} = SessionStore.load(id, dir, opts)
      assert MingaAgent.Checklist.references(restored) == [output.reference]
    end

    test "draft and conversation pins reconcile together after uncertain draft rename", %{
      tmp_dir: dir
    } do
      id = "draft-pin-renamed"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {conversation, conversation_delivery} =
        store_output(store, "conversation", "sent", "text/plain")

      {original, original_delivery} = store_output(store, "original", "unsent A", "text/plain")
      {candidate, candidate_delivery} = store_output(store, "candidate", "unsent B", "text/plain")
      data = data_with_output(id, conversation, Continuation.new())

      assert :ok = SessionStore.save(data, dir, opts)

      assert {:ok, 1} =
               SessionStore.save_presentation(
                 id,
                 0,
                 captured_draft(original.reference),
                 dir,
                 opts
               )

      assert :ok = ArtifactStore.release(store, conversation_delivery)
      assert :ok = ArtifactStore.release(store, original_delivery)

      draft = captured_draft(candidate.reference)

      pre_rename =
        [fault_injector: %{before_session_snapshot_rename: {:error, :before_rename}}] ++ opts

      assert {:error, :before_rename} =
               SessionStore.save_presentation(id, 1, draft, dir, pre_rename)

      assert {:ok, 1, _original} = SessionStore.read_presentation(id, dir, opts)

      post_rename =
        [fault_injector: %{after_session_snapshot_rename: {:error, :after_rename}}] ++ opts

      assert {:error, :after_rename} =
               SessionStore.save_presentation(id, 1, draft, dir, post_rename)

      assert :ok = ArtifactStore.release(store, candidate_delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)
      assert {:ok, 2} = SessionStore.save_presentation(id, 1, draft, dir, opts)
      assert {:ok, 2, ^draft} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "sent"}} =
               ArtifactStore.fetch(store, conversation.reference, conversation.selection)

      assert {:ok, %{bytes: "unsent B"}} =
               ArtifactStore.fetch(store, candidate.reference, candidate.selection)

      assert {:error, :expired} =
               ArtifactStore.fetch(store, original.reference, original.selection)
    end
  end

  defp draft_snapshot(text) do
    %DraftSnapshot{text: text, cursor: {0, 0}, paste_blocks: [], attachments: []}
  end

  defp captured_draft(reference) do
    %DraftSnapshot{
      text: "Retain selected text",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: [
        {:selection, "src/demo.ex", "Current selection", reference.sha256, {:snapshot, reference}}
      ]
    }
  end

  # ── Save/Load round-trip ───────────────────────────────────────────────────

  test "v6 persists every terminal outcome and known reason without losing output or identity",
       %{tmp_dir: dir} do
    {:ok, range} = Range.new(:full, :bytes, 0, 5, 5)
    {:ok, output} = Output.new("bytes", :complete, range)

    operations = [
      &ToolCall.complete(&1, "bytes", output),
      &ToolCall.error(&1, "bytes", output),
      &ToolCall.deny(&1, "bytes", output),
      &ToolCall.cancel(&1, "bytes", output),
      &ToolCall.expire_approval(&1, "bytes", output)
    ]

    calls =
      operations
      |> Enum.with_index(1)
      |> Enum.map(fn {operation, index} ->
        ToolCall.new("call-#{index}", "shell")
        |> operation.()
        |> ToolCall.set_collapsed(false)
      end)

    messages = Enum.map(calls, &{:tool_call, &1})

    data = %{
      sample_data("outcomes-v6")
      | messages: messages,
        message_ids: [1, 2, 3, 4, 5],
        pinned_ids: MapSet.new([3])
    }

    assert :ok = SessionStore.save(data, dir)
    assert {:ok, loaded} = SessionStore.load(data.id, dir)
    assert loaded.message_ids == data.message_ids
    assert loaded.pinned_ids == data.pinned_ids

    for {{:tool_call, actual}, expected} <- Enum.zip(loaded.messages, calls) do
      assert actual.status == expected.status
      assert actual.terminal_reason == expected.terminal_reason
      assert actual.result == expected.result
      assert actual.output == expected.output
      assert actual.duration_ms == expected.duration_ms
      refute actual.collapsed
      assert actual.started_at == nil
    end
  end

  test "v5 keeps legacy error truth and retained-output and generation validation",
       %{tmp_dir: dir} do
    calls = [
      ToolCall.new("complete", "shell") |> ToolCall.complete("Tool rejected by user"),
      ToolCall.new("error", "shell") |> ToolCall.error("Tool approval timed out"),
      ToolCall.new("running", "shell")
    ]

    data = %{
      sample_data("legacy-v5")
      | messages: Enum.map(calls, &{:tool_call, &1}),
        message_ids: [1, 2, 3],
        pinned_ids: MapSet.new([2])
    }

    assert :ok = SessionStore.save(data, dir)
    path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

    record =
      path
      |> File.read!()
      |> JSON.decode!()
      |> Map.put("version", 5)
      |> Map.update!(
        "messages",
        &Enum.map(&1, fn message -> Map.delete(message, "terminal_reason") end)
      )

    File.write!(path, JSON.encode!(record))

    assert {:ok, loaded} = SessionStore.load(data.id, dir)

    assert Enum.map(loaded.messages, fn {:tool_call, tool} ->
             {tool.status, tool.terminal_reason}
           end) ==
             [{:complete, nil}, {:error, nil}, {:running, nil}]

    assert loaded.message_ids == [1, 2, 3]
    assert loaded.pinned_ids == MapSet.new([2])

    for invalid <- [
          Map.delete(record, "artifact_generation"),
          Map.put(record, "artifact_generation", "not-a-digest"),
          Map.update!(record, "messages", fn [first | rest] ->
            [Map.delete(first, "output") | rest]
          end),
          Map.update!(record, "messages", fn [first | rest] ->
            [Map.put(first, "output", %{"broken" => true}) | rest]
          end)
        ] do
      File.write!(path, JSON.encode!(invalid))
      assert {:error, :invalid_session_record} = SessionStore.load(data.id, dir)
    end
  end

  test "v6 refuses missing outcomes and invalid reason combinations", %{tmp_dir: dir} do
    data = sample_data("invalid-outcomes-v6")
    assert :ok = SessionStore.save(data, dir)
    path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
    record = path |> File.read!() |> JSON.decode!()

    for update <- [
          &Map.delete(&1, "terminal_reason"),
          &Map.put(&1, "status", "unknown"),
          &Map.put(&1, "terminal_reason", "approval_timeout")
        ] do
      invalid =
        Map.update!(record, "messages", fn messages ->
          Enum.map(messages, fn
            %{"type" => "tool_call"} = tool -> update.(tool)
            other -> other
          end)
        end)

      File.write!(path, JSON.encode!(invalid))
      assert {:error, :invalid_session_record} = SessionStore.load(data.id, dir)
    end
  end

  test "v6 rejects current tool results without a canonical matching outcome", %{tmp_dir: dir} do
    for metadata <- [
          %{},
          %{is_error: false},
          %{tool_outcome: :complete, is_error: true},
          %{tool_outcome: :denied, is_error: true, tool_outcome_reason: :approval_timeout}
        ] do
      result =
        Context.tool_result_message("shell", "call", "opaque legacy-looking text", metadata)

      assert {:ok, continuation} = Continuation.seed_messages(Continuation.new(), [result], 1)
      data = %{sample_data("invalid-result") | continuation: continuation}
      assert {:error, :invalid_tool_outcome} = SessionStore.save(data, dir)
    end
  end

  test "v5 result defaults are versioned and preserve terminal transcript truth and opaque metadata",
       %{tmp_dir: dir} do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "legacy-result-request", 1, "inspect")

    assistant =
      Context.assistant("", tool_calls: [ReqLLM.ToolCall.new("legacy-call", "shell", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        continuation,
        request.request_id,
        request.messages ++ [assistant],
        [%{tool_call_id: "legacy-call", name: "shell", arguments: %{}}]
      )

    current =
      Context.tool_result_message("shell", "legacy-call", "Tool rejected by user", %{
        tool_outcome: :complete,
        is_error: false
      })

    {:ok, current_continuation} =
      Continuation.complete_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "legacy-call",
        current
      )

    for {legacy_metadata, transcript_status, expected} <- [
          {%{}, :running, :complete},
          {%{}, :complete, :complete},
          {%{}, :error, :error},
          {%{is_error: true}, :complete, :error},
          {%{is_error: false}, :error, :complete},
          {%{minga_effect_status: :indeterminate}, :running, :error},
          {%{minga_effect_status: :not_executed}, :running, :error}
        ] do
      opaque = %{"provider-owned" => %{"blocks" => [1, "kept"]}}
      metadata = Map.merge(legacy_metadata, opaque)

      legacy_result =
        Context.tool_result_message("shell", "legacy-call", "Tool rejected by user", metadata)

      {:ok, legacy_continuation} =
        Continuation.complete_tool_effect(
          pending,
          request.request_id,
          checkpoint_id,
          "legacy-call",
          legacy_result
        )

      tool =
        ToolCall.restore(
          id: "legacy-call",
          name: "shell",
          status: transcript_status,
          is_error: transcript_status == :error,
          result: "preserved display text"
        )

      data = %{
        sample_data("legacy-result-default")
        | messages: [{:tool_call, tool}],
          message_ids: [1],
          pinned_ids: MapSet.new([1]),
          continuation: current_continuation
      }

      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

      legacy_record =
        path
        |> File.read!()
        |> JSON.decode!()
        |> Map.put("version", 5)
        |> Map.put("continuation", ContinuationCodec.encode(legacy_continuation))
        |> Map.update!(
          "messages",
          &Enum.map(&1, fn message -> Map.delete(message, "terminal_reason") end)
        )

      File.write!(path, JSON.encode!(legacy_record))

      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      [%{status: {:completed, restored_result}}] = loaded.continuation.tool_checkpoint.calls
      assert restored_result.metadata.tool_outcome == expected
      assert restored_result.metadata.is_error == (expected != :complete)
      assert restored_result.metadata["provider-owned"] == opaque["provider-owned"]
      assert Enum.map_join(restored_result.content, "", & &1.text) == "Tool rejected by user"
      assert [{:tool_call, %{status: ^transcript_status}}] = loaded.messages
      assert :ok = SessionStore.save(loaded, dir)
    end
  end

  describe "save and load round-trip" do
    test "round-trips a mixed transcript with its usage, branches, and identity", %{tmp_dir: dir} do
      data = sample_data()
      assert :ok = SessionStore.save(data, dir)

      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      assert loaded.id == data.id
      assert loaded.model_name == "claude-sonnet-4"
      assert loaded.messages == data.messages
      assert loaded.usage == data.usage
      assert loaded.title == "Hello, how are you?"
      assert loaded.provider_name == "native"
      assert [%Branch{name: "branch-1"} = branch] = loaded.branches
      assert Branch.messages(branch) == [{:user, "branch prompt"}]
      assert Branch.entry_ids(branch) == [8]
      assert loaded.message_ids == [10, 20, 30, 40, 50, 60]
      assert loaded.pinned_ids == MapSet.new([20, 50])
      assert loaded.memory =~ "Use concise answers"
    end

    test "the folder a conversation works in is written to its record and read back as written",
         %{tmp_dir: dir} do
      folders = [
        {{:project, "/work/minga"}, %{"kind" => "project", "root" => "/work/minga"}},
        {{:folder, "/work/notes"}, %{"kind" => "folder", "root" => "/work/notes"}},
        {{:unavailable, :none}, %{"kind" => "none"}},
        {{:unavailable, {:gone, :folder, "/work/gone"}},
         %{"kind" => "folder", "root" => "/work/gone"}}
      ]

      for {{working_folder, stored}, index} <- Enum.with_index(folders) do
        data = Map.put(sample_data("with-folder-#{index}"), :working_folder, working_folder)
        assert :ok = SessionStore.save(data, dir)

        path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
        assert JSON.decode!(File.read!(path))["working_folder"] == stored
        assert {:ok, %{stored_working_folder: ^stored}} = SessionStore.load(data.id, dir)
      end
    end

    test "loaded data that is saved again keeps the folder its record had", %{tmp_dir: dir} do
      data = Map.put(sample_data("loaded-then-saved"), :working_folder, {:folder, "/work/notes"})
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, loaded} = SessionStore.load(data.id, dir)

      assert :ok = SessionStore.save(loaded, dir)

      stored = %{"kind" => "folder", "root" => "/work/notes"}
      assert {:ok, %{stored_working_folder: ^stored}} = SessionStore.load(data.id, dir)
    end

    test "a record without a folder still loads, and says it has none", %{tmp_dir: dir} do
      data = sample_data("saved-before-folders")
      assert :ok = SessionStore.save(data, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      refute Map.has_key?(JSON.decode!(File.read!(path)), "working_folder")
      assert {:ok, %{stored_working_folder: nil} = loaded} = SessionStore.load(data.id, dir)
      assert loaded.id == data.id
    end

    test "a folder entry that does not read as a folder does not stop the record from loading",
         %{tmp_dir: dir} do
      data = Map.put(sample_data("unreadable-folder"), :working_folder, {:folder, "/work/notes"})
      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

      record =
        path
        |> File.read!()
        |> JSON.decode!()
        |> Map.put("working_folder", ["not", "a", "folder"])

      File.write!(path, JSON.encode!(record))

      assert {:ok, %{stored_working_folder: ["not", "a", "folder"]}} =
               SessionStore.load(data.id, dir)
    end

    test "persists a versioned secret-free executable selection", %{tmp_dir: dir} do
      selection = model_selection()
      data = Map.put(sample_data("selected-route"), :model_selection, selection)

      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      raw = File.read!(path)
      record = JSON.decode!(raw)

      assert record["version"] == 6

      assert record["model_selection"]["credential"] == %{
               "kind" => "api_key",
               "provider" => "test",
               "source" => "env"
             }

      refute Map.has_key?(record["model_selection"], "api_key")
      refute Map.has_key?(record["model_selection"], "access_token")

      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      assert %ModelSelection.Stored{} = loaded.model_selection
      assert ModelSelection.id(loaded.model_selection) == ModelSelection.id(selection)
    end

    test "loads version two model strings as deterministic correction intent", %{tmp_dir: dir} do
      data = sample_data("version-two-selection")
      assert :ok = SessionStore.save(data, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

      record =
        path
        |> File.read!()
        |> JSON.decode!()
        |> Map.put("version", 2)
        |> Map.delete("model_selection")
        |> Map.delete("selection_intent")
        |> Map.delete("artifact_generation")
        |> Map.update!("messages", &Enum.map(&1, fn message -> Map.delete(message, "output") end))

      File.write!(path, JSON.encode!(record))

      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      assert loaded.model_selection == nil

      assert loaded.selection_intent == %{
               "model" => data.model_name,
               "provider" => data.provider_name
             }

      assert {:ok, "Older conversation"} =
               SessionStore.rename_conversation(data.id, "Older conversation", dir, [])

      renamed = path |> File.read!() |> JSON.decode!()
      assert Map.pop(renamed, "custom_title") == {"Older conversation", record}
      assert {:ok, %{title: "Older conversation"}} = SessionStore.load(data.id, dir)

      legacy = record |> Map.put("version", 1) |> JSON.encode!()
      File.write!(path, legacy)

      assert {:error, :no_saved_conversation} =
               SessionStore.rename_conversation(data.id, "New", dir, [])

      assert File.read!(path) == legacy
    end

    test "version three and four executable snapshots retain their exact selection when upgraded",
         %{tmp_dir: dir} do
      resolve_opts = MingaAgent.Test.ModelSelectionFixture.resolver_opts()

      {:ok, selection} =
        MingaAgent.ModelResolver.resolve(
          MingaAgent.Test.ModelSelectionFixture.model_intent(),
          resolve_opts
        )

      for version <- [3, 4] do
        data = Map.put(sample_data("model-version-#{version}"), :model_selection, selection)
        assert :ok = SessionStore.save(data, dir)
        path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

        legacy =
          path
          |> File.read!()
          |> JSON.decode!()
          |> Map.put("version", version)
          |> Map.delete("artifact_generation")
          |> Map.update!(
            "messages",
            &Enum.map(&1, fn message -> Map.delete(message, "output") end)
          )

        File.write!(path, JSON.encode!(legacy))

        assert {:ok, loaded} = SessionStore.load(data.id, dir)
        assert ModelSelection.id(loaded.model_selection) == ModelSelection.id(selection)

        assert {:ok, executable} =
                 MingaAgent.ModelResolver.restore(loaded.model_selection, resolve_opts)

        assert :ok = SessionStore.save(Map.put(loaded, :model_selection, executable), dir)
        assert {:ok, upgraded} = SessionStore.load(data.id, dir)
        assert ModelSelection.id(upgraded.model_selection) == ModelSelection.id(selection)
      end
    end

    test "persists the exact active request for restart recovery", %{tmp_dir: dir} do
      data = sample_data()

      assert {:ok, request, continuation} =
               Continuation.begin_request(data.continuation, "request-in-flight", 21, [
                 ReqLLM.Context.user("continue this exact prompt")
               ])

      assert :ok = SessionStore.save(%{data | continuation: continuation}, dir)
      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      assert loaded.continuation.active_request == request
      assert loaded.continuation.active_request.messages == request.messages
    end

    test "distinguishes incomplete supported continuations from unknown versions" do
      encoded = ContinuationCodec.encode(Continuation.new())

      required_fields = [
        "provenance",
        "messages",
        "active_request",
        "tool_checkpoint",
        "boundaries",
        "branches",
        "revision",
        "durable_revision"
      ]

      for version <- [2, 3, 4], field <- required_fields do
        incomplete = Map.delete(%{encoded | "version" => version}, field)
        assert ContinuationCodec.decode(incomplete) == {:error, :invalid_continuation}
      end

      assert ContinuationCodec.decode(%{"version" => 99}) ==
               {:error, {:unknown_continuation_version, 99}}
    end

    test "rejects an out-of-range continuation history boundary" do
      encoded = ContinuationCodec.encode(Continuation.new())

      assert {:ok, history} =
               Continuation.seed_messages(Continuation.new(), [Context.user("fixture")], 1)

      [malformed_boundary] = ContinuationCodec.encode(history)["boundaries"]

      assert {:error, :invalid_continuation_boundaries} =
               encoded
               |> Map.put("boundaries", [malformed_boundary])
               |> ContinuationCodec.decode()
    end

    test "preserves user message attachments", %{tmp_dir: dir} do
      data = %{
        sample_data()
        | messages: [{:user, "see image", [%{filename: "chart.png", size_kb: 42}]}],
          message_ids: [10],
          pinned_ids: MapSet.new()
      }

      SessionStore.save(data, dir)

      {:ok, loaded} = SessionStore.load(data.id, dir)
      assert loaded.messages == [{:user, "see image", [%{filename: "chart.png", size_kb: 42}]}]
    end

    test "old notebook tool results remain readable as conversation history", %{tmp_dir: dir} do
      call =
        ToolCall.new("old-notebook", "notebook_read") |> ToolCall.complete("Historical notes")

      data = %{
        sample_data()
        | messages: [{:tool_call, call}],
          message_ids: [41],
          pinned_ids: MapSet.new()
      }

      assert :ok = SessionStore.save(data, dir)

      assert {:ok,
              %{
                messages: [{:tool_call, %{name: "notebook_read", result: "Historical notes"}}],
                message_ids: [41]
              }} = SessionStore.load(data.id, dir)
    end

    test "round-trips complete and incomplete typed output without reclassifying legacy text", %{
      tmp_dir: dir
    } do
      {:ok, complete_range} = Range.new(:full, :bytes, 0, 4, 4)
      {:ok, complete_output} = Output.new("done", :complete, complete_range)
      {:ok, incomplete_range} = Range.new(:captured_prefix, :bytes, 0, 7, :unknown)

      {:ok, incomplete_output} =
        Output.new("partial", {:incomplete, :interrupted}, incomplete_range)

      complete_call =
        ToolCall.new("complete-output", "read_file")
        |> ToolCall.complete("done", complete_output)

      incomplete_call =
        ToolCall.new("incomplete-output", "shell")
        |> ToolCall.error("partial [truncated]", incomplete_output)

      data = %{
        sample_data("typed-output-roundtrip")
        | messages: [{:tool_call, complete_call}, {:tool_call, incomplete_call}],
          message_ids: [1, 2],
          pinned_ids: MapSet.new()
      }

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, loaded} = SessionStore.load(data.id, dir)

      assert [
               {:tool_call, %ToolCall{result: "done", output: ^complete_output}},
               {:tool_call, %ToolCall{result: "partial [truncated]", output: ^incomplete_output}}
             ] = loaded.messages

      encoded =
        Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
        |> File.read!()
        |> JSON.decode!()

      assert encoded["version"] == 6
      assert encoded["artifact_generation"] == Reference.digest("")
    end

    test "continuation codec preserves output facts and finds refs in frozen branches and checkpoints" do
      text_output = retained_text_output("text-checkpoint", "full retained text")
      image_output = retained_image_output("image-branch", "never serialize these PNG bytes")

      frozen_result =
        Context.tool_result_message("read_file", "frozen-call", "image available", %{
          tool_outcome: :complete,
          is_error: false,
          output: image_output
        })

      assert {:ok, frozen} = Continuation.seed_messages(Continuation.new(), [frozen_result], 1)
      assert {:ok, frozen} = Continuation.branch_at(frozen, "inactive", 1)

      assert {:ok, continuation} =
               Continuation.restore(
                 [],
                 frozen.revision,
                 frozen.revision,
                 [],
                 frozen.branch_messages,
                 :lossless
               )

      assert {:ok, request, continuation} =
               Continuation.begin_request(continuation, "request-output", 1, "inspect")

      assistant = %ReqLLM.Message{
        role: :assistant,
        content: [],
        metadata: %{},
        tool_calls: [ReqLLM.ToolCall.new("current-call", "read_file", ~s({"path":"a"}))]
      }

      assert {:ok, checkpoint_id, continuation} =
               Continuation.checkpoint_tool_group(
                 continuation,
                 request.request_id,
                 request.messages ++ [assistant],
                 [
                   %{
                     tool_call_id: "current-call",
                     name: "read_file",
                     arguments: %{"path" => "a"}
                   }
                 ]
               )

      assert {:ok, continuation} =
               Continuation.admit_tool_effect(
                 continuation,
                 request.request_id,
                 checkpoint_id,
                 "current-call",
                 "read_file",
                 %{"path" => "a"}
               )

      current_result =
        Context.tool_result_message("read_file", "current-call", text_output.view, %{
          tool_outcome: :complete,
          is_error: false,
          output: text_output
        })

      assert {:ok, continuation} =
               Continuation.complete_tool_effect(
                 continuation,
                 request.request_id,
                 checkpoint_id,
                 "current-call",
                 current_result
               )

      encoded = ContinuationCodec.encode(continuation)
      json = JSON.encode!(encoded)

      actual_tokens =
        encoded |> ContinuationCodec.references() |> Enum.map(& &1.token) |> Enum.sort()

      [image_attachment] = image_output.attachments
      expected_tokens = Enum.sort([image_attachment.reference.token, text_output.reference.token])
      assert actual_tokens == expected_tokens

      refute json =~ "never serialize these PNG bytes"
      refute json =~ "payload_bytes"
      refute json =~ "#PID"

      assert {:ok, decoded} = ContinuationCodec.decode(JSON.decode!(json))
      assert decoded == continuation
    end

    test "rejects unknown legacy tool status instead of inventing a completion", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "bad-atoms.json"),
        JSON.encode!(%{
          "id" => "bad-atoms",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [
            %{"type" => "system", "text" => "bad level", "level" => "surprise"},
            %{"type" => "tool_call", "id" => "tc", "name" => "read_file", "status" => "surprise"}
          ],
          "usage" => %{}
        })
      )

      assert {:error, :legacy_import_required} = SessionStore.load("bad-atoms", dir)
      assert {:error, :invalid_session_record} = SessionStore.load_legacy("bad-atoms", dir)
    end

    test "rejects malformed preview payloads defensively", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      base_payload = %{
        "id" => "bad-preview",
        "timestamp" => "2026-01-01T00:00:00Z",
        "model_name" => "test-model",
        "messages" => [
          %{
            "type" => "tool_call",
            "id" => "tc",
            "name" => "shell",
            "args" => %{"command" => "mix test"},
            "status" => "complete",
            "result" => "ok",
            "is_error" => false,
            "collapsed" => true,
            "auto_approved_scope" => "session",
            "duration_ms" => 10,
            "preview" => %{"kind" => "shell", "summary" => "mix test", "lines" => ["$ mix test"]}
          }
        ],
        "usage" => %{}
      }

      File.write!(Path.join(sessions_dir, "bad-preview-kind.json"), JSON.encode!(base_payload))

      {:ok, loaded_kind} = SessionStore.load_legacy("bad-preview-kind", dir)

      [{:tool_call, tool_call_kind}] = loaded_kind.messages
      assert tool_call_kind.preview == nil

      bad_lines_payload =
        put_in(base_payload, ["messages", Access.at(0), "preview"], %{
          "kind" => "diff",
          "summary" => "lib/foo.ex",
          "lines" => ["-old", 123]
        })

      File.write!(
        Path.join(sessions_dir, "bad-preview-lines.json"),
        JSON.encode!(bad_lines_payload)
      )

      {:ok, loaded_lines} = SessionStore.load_legacy("bad-preview-lines", dir)

      [{:tool_call, tool_call_lines}] = loaded_lines.messages
      assert tool_call_lines.preview == nil
    end

    test "loads legacy branch snapshots that predate structural message IDs", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "legacy-branch.json"),
        JSON.encode!(%{
          "id" => "legacy-branch",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [
            %{"type" => "user", "text" => "question"},
            %{"type" => "assistant", "text" => "answer"}
          ],
          "message_ids" => [1, 2],
          "pinned_ids" => [2],
          "branches" => [
            %{
              "name" => "old-shape",
              "messages" => [
                %{"type" => "user", "text" => "question"},
                %{"type" => "assistant", "text" => "answer"}
              ],
              "created_at" => "2026-01-01T00:00:00Z"
            }
          ],
          "usage" => %{}
        })
      )

      source = File.read!(Path.join(sessions_dir, "legacy-branch.json"))
      assert {:error, :legacy_import_required} = SessionStore.load("legacy-branch", dir)

      assert {:ok,
              %{branches: [branch], message_ids: [prompt_id, reply_id], pinned_ids: pinned_ids}} =
               SessionStore.load_legacy("legacy-branch", dir)

      assert File.read!(Path.join(sessions_dir, "legacy-branch.json")) == source

      assert Branch.messages(branch) == [{:user, "question"}, {:assistant, "answer"}]
      assert Branch.entry_ids(branch) == [prompt_id, reply_id]
      assert pinned_ids == MapSet.new([reply_id])
    end

    test "version-one records require explicit legacy import", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      path = Path.join(sessions_dir, "version-one.json")

      File.write!(
        path,
        JSON.encode!(%{
          "id" => "version-one",
          "version" => 1,
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "question"}],
          "usage" => %{}
        })
      )

      assert {:error, :legacy_import_required} = SessionStore.load("version-one", dir)
      assert {:ok, 0, nil} = SessionStore.read_presentation("version-one", dir)

      assert {:error, :legacy_import_required} =
               SessionStore.save_presentation("version-one", 0, draft_snapshot("Unsent"), dir)

      assert {:ok, imported} = SessionStore.load_legacy("version-one", dir)
      assert imported.continuation.provenance == :legacy_reconstructed
      assert {:ok, original} = JSON.decode(File.read!(path))
      assert original["version"] == 1

      assert [%{id: "version-one", continuation_kind: :legacy_import_required}] =
               SessionStore.list(dir)
    end

    test "legacy imports retain reconstructed provenance after being saved as version two", %{
      tmp_dir: dir
    } do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "legacy-provenance.json"),
        JSON.encode!(%{
          "id" => "legacy-provenance",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "question"}],
          "usage" => %{}
        })
      )

      assert {:ok, imported} = SessionStore.load_legacy("legacy-provenance", dir)
      assert imported.continuation.provenance == :legacy_reconstructed
      assert :ok = SessionStore.save(imported, dir)

      assert [%{id: "legacy-provenance", continuation_kind: :legacy_reconstructed}] =
               SessionStore.list(dir)
    end

    test "repairs invalid branch ID candidates without losing pins to known messages", %{
      tmp_dir: dir
    } do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "invalid-branch-ids.json"),
        JSON.encode!(%{
          "id" => "invalid-branch-ids",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "active"}],
          "message_ids" => [10],
          "pinned_ids" => [2, 10],
          "branches" => [
            %{
              "name" => "invalid-identities",
              "messages" => [
                %{"type" => "user", "text" => "one"},
                %{"type" => "assistant", "text" => "two"},
                %{"type" => "user", "text" => "three"}
              ],
              "message_ids" => [0, "bad", 2],
              "created_at" => "2026-01-01T00:00:00Z"
            }
          ],
          "usage" => %{}
        })
      )

      assert {:ok, %{branches: [branch], message_ids: [active_id], pinned_ids: pins}} =
               SessionStore.load_legacy("invalid-branch-ids", dir)

      assert [first, second, pinned_id] = Branch.entry_ids(branch)
      assert MapSet.size(MapSet.new([active_id, first, second, pinned_id])) == 4
      assert pins == MapSet.new([active_id, pinned_id])
      assert Branch.messages(branch) == [{:user, "one"}, {:assistant, "two"}, {:user, "three"}]
    end

    test "writes transcript and remote token files with private permissions", %{tmp_dir: dir} do
      data = sample_data("private-session")
      assert :ok = SessionStore.save(data, dir)

      assert {:ok, "remote-token"} =
               SessionStore.establish_remote_token(data.id, "remote-token", dir)

      sessions_dir = SessionStore.sessions_dir(dir)
      session_path = Path.join(sessions_dir, "private-session.json")
      token_dir = Path.join(sessions_dir, ".remote_tokens")
      token_path = Path.join(token_dir, "private-session.json")

      assert private_mode?(File.stat!(sessions_dir).mode, 0o077)
      assert private_mode?(File.stat!(session_path).mode, 0o077)
      assert private_mode?(File.stat!(token_dir).mode, 0o077)
      assert private_mode?(File.stat!(token_path).mode, 0o077)
    end

    test "rejects unknown session and continuation versions", %{tmp_dir: dir} do
      data = sample_data("future-version")
      assert :ok = SessionStore.save(data, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      record = path |> File.read!() |> JSON.decode!()

      File.write!(path, JSON.encode!(Map.put(record, "version", 99)))
      assert {:error, {:unknown_session_version, 99}} = SessionStore.load(data.id, dir)

      continuation = Map.put(record["continuation"], "version", 99)
      record = %{record | "continuation" => continuation}
      File.write!(path, JSON.encode!(record))

      assert {:error, {:unknown_continuation_version, 99}} = SessionStore.load(data.id, dir)

      File.write!(path, JSON.encode!(Map.delete(record, "message_ids")))
      assert {:error, :invalid_session_record} = SessionStore.load(data.id, dir)
    end

    test "requires the saved record envelope but preserves absent and null memory", %{
      tmp_dir: dir
    } do
      data = sample_data("record-envelope")
      assert :ok = SessionStore.save(data, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      record = path |> File.read!() |> JSON.decode!()

      required = ~w(
        id timestamp last_message_at title model_name provider_name
        messages message_ids branches pinned_ids usage continuation
      )

      for key <- required do
        File.write!(path, JSON.encode!(Map.delete(record, key)))

        assert SessionStore.load(data.id, dir) == {:error, :invalid_session_record},
               "accepted a record without #{key}"
      end

      File.write!(path, JSON.encode!(%{record | "id" => "other-session"}))
      assert {:error, :invalid_session_record} = SessionStore.load(data.id, dir)

      File.write!(path, JSON.encode!(Map.delete(record, "memory")))
      assert {:ok, without_memory} = SessionStore.load(data.id, dir)
      assert Map.fetch(without_memory, :memory) == :error

      File.write!(path, JSON.encode!(Map.put(record, "memory", nil)))
      assert {:ok, with_null_memory} = SessionStore.load(data.id, dir)
      assert Map.fetch(with_null_memory, :memory) == {:ok, nil}
    end

    test "rejects unknown version-two message types and tool statuses", %{tmp_dir: dir} do
      malformed_records = [
        {"unknown-type",
         fn record -> put_in(record, ["messages", Access.at(0), "type"], "other") end},
        {"unknown-status",
         fn record -> put_in(record, ["messages", Access.at(3), "status"], "other") end}
      ]

      for {id, mutate} <- malformed_records do
        data = sample_data(id)
        assert :ok = SessionStore.save(data, dir)

        path = Path.join(SessionStore.sessions_dir(dir), "#{id}.json")
        record = path |> File.read!() |> JSON.decode!()
        File.write!(path, JSON.encode!(mutate.(record)))

        assert {:error, :invalid_session_record} = SessionStore.load(id, dir)
      end
    end

    test "malformed transcript projections return errors from both load paths", %{tmp_dir: dir} do
      data = sample_data("malformed-record")
      assert :ok = SessionStore.save(data, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      record = path |> File.read!() |> JSON.decode!()

      File.write!(path, JSON.encode!(Map.put(record, "messages", [nil])))
      assert {:error, :invalid_session_record} = SessionStore.load(data.id, dir)

      legacy_record = record |> Map.put("version", 1) |> Map.put("messages", [nil])
      File.write!(path, JSON.encode!(legacy_record))
      assert {:error, :invalid_session_record} = SessionStore.load_legacy(data.id, dir)
    end

    test "returns error for nonexistent session", %{tmp_dir: dir} do
      assert {:error, _} = SessionStore.load("nonexistent-id", dir)
    end

    test "returns error when the sessions directory cannot be created", %{tmp_dir: dir} do
      blocked_base = Path.join(dir, "not-a-directory")
      File.write!(blocked_base, "file blocks mkdir")

      assert {:error, _reason} = SessionStore.save(sample_data("blocked"), blocked_base)
    end
  end

  describe "remote token identity" do
    test "persists manager identity outside the transcript", %{tmp_dir: dir} do
      data = sample_data("separate-identity")

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(data.id, "stable-token", dir)

      assert :ok = SessionStore.save(data, dir)

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)

      assert {:ok, transcript} = SessionStore.load(data.id, dir)
      refute Map.has_key?(transcript, :remote_token)

      refute File.read!(Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")) =~
               "remote_token"
    end

    test "existing canonical identity wins over a new candidate", %{tmp_dir: dir} do
      session_id = "first-creator-wins"

      assert {:ok, "first-token"} =
               SessionStore.establish_remote_token(session_id, "first-token", dir)

      assert {:ok, "first-token"} =
               SessionStore.establish_remote_token(session_id, "second-token", dir)
    end

    test "migrates identity from a legacy transcript", %{tmp_dir: dir} do
      data = sample_data("legacy-identity")
      assert :ok = SessionStore.save(data, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      payload = path |> File.read!() |> JSON.decode!() |> Map.put("remote_token", "legacy-token")
      File.write!(path, JSON.encode!(payload))

      assert {:ok, "legacy-token"} =
               SessionStore.establish_remote_token(data.id, "candidate-token", dir)

      assert :ok = SessionStore.save(data, dir)
      refute File.read!(path) =~ "remote_token"

      assert {:ok, "legacy-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)
    end

    test "concurrent transcript and identity writes preserve both owners", %{tmp_dir: dir} do
      data = sample_data("concurrent-identity")
      parent = self()

      transcript_task =
        Task.async(fn ->
          send(parent, {:writer_ready, self()})
          receive do: (:write -> SessionStore.save(data, dir))
        end)

      token_task =
        Task.async(fn ->
          send(parent, {:writer_ready, self()})

          receive do
            :write ->
              SessionStore.establish_remote_token(data.id, "concurrent-token", dir)
          end
        end)

      writer_pids =
        for _ <- 1..2 do
          assert_receive {:writer_ready, pid}
          pid
        end

      Enum.each(writer_pids, &send(&1, :write))
      assert :ok = Task.await(transcript_task)
      assert {:ok, "concurrent-token"} = Task.await(token_task)

      assert {:ok, transcript} = SessionStore.load(data.id, dir)
      assert transcript.messages == data.messages
      refute Map.has_key?(transcript, :remote_token)

      assert {:ok, "concurrent-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)
    end

    test "failed transcript writes leave durable identity unchanged", %{tmp_dir: dir} do
      data = sample_data("failed-transcript")

      assert {:ok, "surviving-token"} =
               SessionStore.establish_remote_token(data.id, "surviving-token", dir)

      transcript_path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      File.mkdir_p!(transcript_path)

      assert {:error, _reason} = SessionStore.save(data, dir)

      assert {:ok, "surviving-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)
    end
  end

  test "archive commits only organization, preserving record and draft on failure and unarchive",
       %{
         tmp_dir: dir
       } do
    data = sample_data("archive-record")
    draft = draft_snapshot("Keep the archive draft")
    assert :ok = SessionStore.save(data, dir)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
    path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
    before = File.read!(path)
    refused = [fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}]

    assert {:error, :disk_full} = SessionStore.set_archived(data.id, true, dir, refused)
    assert File.read!(path) == before

    interrupted = [fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}]
    assert :ok = SessionStore.set_archived(data.id, true, dir, interrupted)

    assert {true, restored} =
             path |> File.read!() |> JSON.decode!() |> pop_in(["conversation", "archived"])

    assert restored == JSON.decode!(before)
    assert [%{archived?: true}] = SessionStore.list(dir)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)

    assert :ok = SessionStore.set_archived(data.id, false, dir, [])
    assert [%{archived?: false}] = SessionStore.list(dir)
    assert JSON.decode!(File.read!(path)) == JSON.decode!(before)
  end

  # ── List ────────────────────────────────────────────────────────────────────

  describe "list/1" do
    test "returns empty list when no sessions exist", %{tmp_dir: dir} do
      # Sessions dir may not exist yet
      sessions = SessionStore.list(dir)
      # Should not crash, returns a list
      assert is_list(sessions)
    end

    test "lists saved conversations newest first with the metadata shown in the picker", %{
      tmp_dir: dir
    } do
      old_data = %{
        sample_data("old")
        | timestamp: "2026-01-01T00:00:00Z",
          last_message_at: "2026-01-01T00:00:00Z"
      }

      new_data = %{
        sample_data("new")
        | timestamp: "2026-01-01T00:00:00Z",
          last_message_at: "2026-01-03T00:00:00Z"
      }

      middle_data = %{
        sample_data("middle")
        | timestamp: "2026-01-01T00:00:00Z",
          last_message_at: "2026-01-02T00:00:00Z"
      }

      assert :ok = SessionStore.save(old_data, dir)
      assert :ok = SessionStore.save(new_data, dir)
      assert :ok = SessionStore.save(middle_data, dir)

      assert [%{id: "new"} = newest, %{id: "middle"}, %{id: "old"}] = SessionStore.list(dir)
      assert newest.preview =~ "Hello"
      assert newest.model_name == "claude-sonnet-4"
      assert newest.title == "Hello, how are you?"
      assert newest.last_message_at == new_data.last_message_at
      assert newest.turn_count == 1
      assert newest.recent_messages =~ "doing great"
    end
  end

  describe "retained snapshot durability" do
    test "checkpoint argument captures remain pinned after delivery ends and the store restarts",
         %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "nested-checkpoint-output"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, delivery} =
        store_output(store, "nested", "checkpoint argument bytes", "text/plain")

      {:ok, request, continuation} =
        Continuation.begin_request(Continuation.new(), "nested-request", 1, "inspect")

      assistant = %ReqLLM.Message{
        role: :assistant,
        content: [],
        metadata: %{},
        tool_calls: [ReqLLM.ToolCall.new("nested-call", "inspect", "{}")]
      }

      {:ok, _checkpoint, continuation} =
        Continuation.checkpoint_tool_group(
          continuation,
          request.request_id,
          request.messages ++ [assistant],
          [%{tool_call_id: "nested-call", name: "inspect", arguments: %{"captures" => [output]}}]
        )

      data = %{
        sample_data(id)
        | continuation: continuation,
          messages: [{:user, "inspect"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      config_dir = Path.join(dir, "config")
      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      assert :ok = ArtifactStore.release(store, delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)
      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      assert {:ok, loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      assert loaded.continuation == continuation
      {:ok, reopened} = ArtifactStores.ensure_record(id, runtime)

      assert {:ok, %{bytes: "checkpoint argument bytes"}} =
               ArtifactStore.fetch(reopened, output.reference, output.selection)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      original = File.read!(path)
      current = JSON.decode!(original)
      legacy = current |> Map.put("version", 3) |> Map.delete("artifact_generation")
      File.write!(path, JSON.encode!(legacy))

      assert {:error, :invalid_session_record} =
               SessionStore.load(id, config_dir, artifact_runtime: runtime)

      File.write!(path, original)
    end

    test "version three rejects hybrid model and retained schemas without replacing durable authority",
         %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "hybrid-version-three"
      config_dir = Path.join(dir, "config")

      data = %{
        sample_data(id)
        | messages: [{:user, "hello"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      hybrid = File.read!(path) |> JSON.decode!() |> Map.put("version", 3)
      malformed = JSON.encode!(hybrid)
      File.write!(path, malformed)

      assert {:error, :invalid_session_record} =
               SessionStore.load(id, config_dir, artifact_runtime: runtime)

      assert {:error, _reason} = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      assert File.read!(path) == malformed
    end

    test "generationless model snapshots reject output keys in transcripts and branches", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "model-output-key"
      config_dir = Path.join(dir, "config")
      {:ok, range} = Range.new(:full, :bytes, 0, 6, 6)
      {:ok, inline} = Output.new("inline", :complete, range)
      data = data_with_output(id, inline, Continuation.new())
      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      current = File.read!(path) |> JSON.decode!()
      [call] = current["messages"]

      base =
        current
        |> Map.put("version", 3)
        |> Map.delete("artifact_generation")
        |> Map.put("messages", [Map.delete(call, "output")])

      File.write!(path, JSON.encode!(base))
      assert {:ok, _loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)

      for version <- [3, 4],
          output <- [nil, call["output"]],
          location <- [:transcript, :branch] do
        message = Map.put(call, "output", output)

        invalid =
          case location do
            :transcript ->
              Map.put(base, "messages", [message])

            :branch ->
              Map.put(base, "branches", [
                %{"name" => "saved", "created_at" => data.timestamp, "messages" => [message]}
              ])
          end

        malformed = invalid |> Map.put("version", version) |> JSON.encode!()
        File.write!(path, malformed)

        assert {:error, :invalid_session_record} =
                 SessionStore.load(id, config_dir, artifact_runtime: runtime)

        assert {:error, _reason} = SessionStore.save(data, config_dir, artifact_runtime: runtime)
        assert File.read!(path) == malformed
      end
    end

    test "version three retained output preserves original bytes when upgraded to the combined format",
         %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "retained-version-three"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, delivery} =
        store_output(store, "legacy-retained", "original version-three bytes", "text/plain")

      data = data_with_output(id, output, Continuation.new())
      config_dir = Path.join(dir, "config")
      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      assert :ok = ArtifactStore.release(store, delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")

      legacy =
        path
        |> File.read!()
        |> JSON.decode!()
        |> Map.put("version", 3)
        |> Map.delete("model_selection")
        |> Map.delete("selection_intent")

      File.write!(path, JSON.encode!(legacy))
      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)

      assert {:ok, loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      assert loaded.model_selection == nil

      assert loaded.selection_intent == %{
               "model" => data.model_name,
               "provider" => data.provider_name
             }

      assert :ok = SessionStore.save(loaded, config_dir, artifact_runtime: runtime)
      {:ok, reopened} = ArtifactStores.ensure_record(id, runtime)
      [{:tool_call, call}] = loaded.messages

      assert {:ok, %{bytes: "original version-three bytes"}} =
               ArtifactStore.fetch(reopened, call.output.reference, call.output.selection)
    end

    test "pins transcript, inactive branch, and checkpoint refs across store restart", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      session_id = "retained-restart"
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)

      {transcript_output, transcript_delivery} =
        store_output(store, "transcript", "transcript exact bytes", "text/plain")

      {branch_output, branch_delivery} =
        store_output(store, "branch", "image exact bytes", "image/png")

      {checkpoint_output, checkpoint_delivery} =
        store_output(store, "checkpoint", "checkpoint exact bytes", "text/plain")

      continuation = continuation_with_outputs(branch_output, checkpoint_output)
      data = data_with_output(session_id, transcript_output, continuation)
      config_dir = Path.join(dir, "config")

      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)

      for delivery <- [transcript_delivery, branch_delivery, checkpoint_delivery] do
        assert :ok = ArtifactStore.release(store, delivery)
      end

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{session_id}.json")
      snapshot = File.read!(path)
      refute snapshot =~ "transcript exact bytes"
      refute snapshot =~ "image exact bytes"
      refute snapshot =~ "checkpoint exact bytes"

      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      assert {:ok, reopened} = ArtifactStores.ensure_record(session_id, runtime)

      assert {:ok, loaded} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      [{:tool_call, transcript_call}] = loaded.messages
      assert transcript_call.output == transcript_output
      assert loaded.continuation == continuation

      for {output, bytes} <- [
            {transcript_output, "transcript exact bytes"},
            {branch_output, "image exact bytes"},
            {checkpoint_output, "checkpoint exact bytes"}
          ] do
        assert {:ok, %{bytes: ^bytes}} =
                 ArtifactStore.fetch(reopened, output.reference, output.selection)
      end
    end

    test "a definite pre-rename failure releases the candidate pin and preserves old JSON", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      session_id = "pin-before-write"
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)
      {old_output, old_delivery} = store_output(store, "old", "old bytes", "text/plain")
      config_dir = Path.join(dir, "config")
      old_data = data_with_output(session_id, old_output, Continuation.new())

      assert :ok = SessionStore.save(old_data, config_dir, artifact_runtime: runtime)
      assert :ok = ArtifactStore.release(store, old_delivery)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{session_id}.json")
      old_json = File.read!(path)
      {new_output, new_delivery} = store_output(store, "new", "new bytes", "text/plain")
      candidate = data_with_output(session_id, new_output, Continuation.new())

      assert {:error, :injected_pre_rename_failure} =
               SessionStore.save(candidate, config_dir,
                 artifact_runtime: runtime,
                 fault_injector: %{
                   before_session_snapshot_rename: {:error, :injected_pre_rename_failure}
                 }
               )

      assert File.read!(path) == old_json

      assert {:ok, loaded} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      assert [{:tool_call, %ToolCall{output: ^old_output}}] = loaded.messages
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "old bytes"}} =
               ArtifactStore.fetch(store, old_output.reference, old_output.selection)

      assert {:ok, %{bytes: "new bytes"}} =
               ArtifactStore.fetch(store, new_output.reference, new_output.selection)

      assert :ok = SessionStore.save(candidate, config_dir, artifact_runtime: runtime)
      assert :ok = ArtifactStore.release(store, new_delivery)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:error, :expired} =
               ArtifactStore.fetch(store, old_output.reference, old_output.selection)

      assert {:ok, %{bytes: "new bytes"}} =
               ArtifactStore.fetch(store, new_output.reference, new_output.selection)
    end

    test "a post-rename failure retains the ambiguous candidate until load reconciles JSON", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      session_id = "pin-after-rename"
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)
      {old_output, old_delivery} = store_output(store, "old", "old bytes", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, old_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, old_delivery)
      {new_output, _new_delivery} = store_output(store, "new", "new bytes", "text/plain")

      assert {:error, :injected_post_rename_failure} =
               SessionStore.save(
                 data_with_output(session_id, new_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime,
                 fault_injector: %{
                   after_session_snapshot_rename: {:error, :injected_post_rename_failure}
                 }
               )

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      recovery_fault = %{before_session_snapshot_recovery_sync: {:error, :recovery_sync_failed}}

      assert {:error, :recovery_sync_failed} =
               SessionStore.load(session_id, config_dir,
                 artifact_runtime: runtime,
                 fault_injector: recovery_fault
               )

      assert {:error, :recovery_sync_failed} =
               SessionStore.save(
                 data_with_output(session_id, new_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime,
                 fault_injector: recovery_fault
               )

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "old bytes"}} =
               ArtifactStore.fetch(store, old_output.reference, old_output.selection)

      assert {:ok, %{bytes: "new bytes"}} =
               ArtifactStore.fetch(store, new_output.reference, new_output.selection)

      assert {:ok, loaded} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      assert [{:tool_call, %ToolCall{output: ^new_output}}] = loaded.messages
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:error, :expired} =
               ArtifactStore.fetch(store, old_output.reference, old_output.selection)

      assert {:ok, %{bytes: "new bytes"}} =
               ArtifactStore.fetch(store, new_output.reference, new_output.selection)
    end

    test "serializable invalid candidates cannot replace a resumable snapshot or release its output",
         %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "candidate-schema"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "protected", "resumable bytes", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      original = File.read!(path)
      base = sample_data(id)

      candidates = [
        %{base | title: ""},
        %{base | timestamp: "invalid-time"},
        %{base | message_ids: [10, 10, 30, 40, 50, 60]}
      ]

      for candidate <- candidates do
        assert {:error, :invalid_session_record} =
                 SessionStore.save(candidate, config_dir, artifact_runtime: runtime)

        assert File.read!(path) == original
        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "resumable bytes"}} =
                 ArtifactStore.fetch(store, output.reference, output.selection)
      end
    end

    test "malformed legacy message content is not authoritative absence", %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "legacy-schema"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, delivery} =
        store_output(store, "protected", "legacy ambiguity bytes", "text/plain")

      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")

      legacy = %{
        "version" => 1,
        "id" => id,
        "timestamp" => "2026-01-01T00:00:00Z",
        "model_name" => "test-model",
        "messages" => [%{"type" => "user", "text" => "valid prompt"}]
      }

      invalid = [
        Map.put(legacy, "messages", [%{"type" => "user", "text" => 42}]),
        Map.put(legacy, "branches", [
          %{
            "name" => "branch",
            "created_at" => "2026-01-01T00:00:00Z",
            "messages" => [%{"type" => "assistant", "text" => 42}]
          }
        ])
      ]

      for record <- invalid do
        json = JSON.encode!(record)
        File.write!(path, json)

        assert {:error, :invalid_session_record} =
                 SessionStore.save(sample_data(id), config_dir, artifact_runtime: runtime)

        assert File.read!(path) == json
        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "legacy ambiguity bytes"}} =
                 ArtifactStore.fetch(store, output.reference, output.selection)
      end
    end

    test "artifact actor exit after candidate pinning does not report a durable commit as failure",
         %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "actor-exit-after-pin"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, _delivery} =
        store_output(store, "candidate", "committed despite actor exit", "text/plain")

      config_dir = Path.join(dir, "config")
      parent = self()

      fault = fn
        :before_session_snapshot_rename ->
          send(parent, {:candidate_pinned, self()})

          receive do
            :resume_snapshot -> :ok
          end

        _point ->
          :ok
      end

      writer =
        Task.async(fn ->
          SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
            artifact_runtime: runtime,
            fault_injector: fault
          )
        end)

      # The test timeout bounds this handshake; pinning has no one-second latency contract.
      writer_pid =
        receive do
          {:candidate_pinned, writer_pid} ->
            writer_pid

          {ref, result} when ref == writer.ref ->
            flunk("snapshot writer returned before candidate pinning: #{inspect(result)}")
        end

      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      send(writer_pid, :resume_snapshot)
      assert :ok = Task.await(writer)
      assert {:ok, loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      assert [{:tool_call, %ToolCall{output: ^output}}] = loaded.messages
      {:ok, reopened} = ArtifactStores.ensure_record(id, runtime)

      assert {:ok, %{bytes: "committed despite actor exit"}} =
               ArtifactStore.fetch(reopened, output.reference, output.selection)
    end

    test "zero-reference records report configured runtime failures without replacing JSON", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      config_dir = Path.join(dir, "config")
      id = "empty-output-authority"
      data = sample_data(id)
      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      original = File.read!(path)

      options = [
        root: runtime.root,
        quota: runtime.quota,
        registry: runtime.registry,
        store_supervisor: runtime.store_supervisor,
        limits: runtime.limits
      ]

      missing = Module.concat(__MODULE__, "MissingRuntime#{System.unique_integer([:positive])}")

      for key <- [:quota, :registry] do
        {:ok, unavailable} =
          MingaAgent.ArtifactStores.Runtime.new(Keyword.put(options, key, missing))

        assert {:error, _reason} =
                 SessionStore.load(id, config_dir, artifact_runtime: unavailable)

        assert {:error, _reason} =
                 SessionStore.save(data, config_dir, artifact_runtime: unavailable)

        assert File.read!(path) == original
      end

      generationless =
        original
        |> JSON.decode!()
        |> Map.put("version", 2)
        |> Map.delete("model_selection")
        |> Map.delete("selection_intent")
        |> Map.delete("artifact_generation")
        |> Map.update!("messages", &Enum.map(&1, fn message -> Map.delete(message, "output") end))

      File.write!(path, JSON.encode!(generationless))

      {:ok, unavailable} =
        MingaAgent.ArtifactStores.Runtime.new(Keyword.put(options, :registry, missing))

      assert {:ok, 0, nil} =
               SessionStore.read_presentation(id, config_dir, artifact_runtime: unavailable)

      assert {:error, :artifact_runtime_unavailable} =
               SessionStore.load_recoverable(id, config_dir, artifact_runtime: unavailable)
    end

    test "invalid JSON authority never reconciles snapshot pins", %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      id = "invalid-authority"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "authority", "protected authority", "text/plain")

      {orphan, orphan_delivery} =
        store_output(store, "ambiguous", "protected candidate", "text/plain")

      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      foreign = String.duplicate("0", 64)
      assert :ok = ArtifactStore.pin(store, {:snapshot, foreign}, Output.references(orphan))
      assert :ok = ArtifactStore.release(store, orphan_delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      valid = path |> File.read!() |> JSON.decode!()

      for invalid <- [Map.put(valid, "artifact_generation", foreign), Map.put(valid, "title", 42)] do
        File.write!(path, JSON.encode!(invalid))

        assert {:error, :invalid_session_record} =
                 SessionStore.load(id, config_dir, artifact_runtime: runtime)

        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "protected authority"}} =
                 ArtifactStore.fetch(store, output.reference, output.selection)

        assert {:ok, %{bytes: "protected candidate"}} =
                 ArtifactStore.fetch(store, orphan.reference, orphan.selection)
      end
    end

    test "corrupt and unreadable prior records stop save before pin mutation", %{tmp_dir: dir} do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      config_dir = Path.join(dir, "config")

      for kind <- [:corrupt, :directory] do
        id = "invalid-prior-#{kind}"
        {:ok, store} = ArtifactStores.ensure_record(id, runtime)
        {old, delivery} = store_output(store, "old", "prior bytes", "text/plain")
        {new, _delivery} = store_output(store, "new", "retry bytes", "text/plain")

        assert :ok =
                 SessionStore.save(data_with_output(id, old, Continuation.new()), config_dir,
                   artifact_runtime: runtime
                 )

        assert :ok = ArtifactStore.release(store, delivery)
        path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")

        case kind do
          :corrupt ->
            File.write!(path, "{not JSON")

          :directory ->
            File.rm!(path)
            File.mkdir!(path)
        end

        assert {:error, _reason} =
                 SessionStore.save(data_with_output(id, new, Continuation.new()), config_dir,
                   artifact_runtime: runtime
                 )

        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "prior bytes"}} =
                 ArtifactStore.fetch(store, old.reference, old.selection)

        assert {:ok, %{bytes: "retry bytes"}} =
                 ArtifactStore.fetch(store, new.reference, new.selection)
      end
    end

    test "a load waits for the same JSON authority while another root remains independent", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      independent_runtime = start_artifact_runtime(Path.join(dir, "independent-artifacts"))
      id = "serialized-authority"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {old, old_delivery} = store_output(store, "old", "old authority", "text/plain")
      {new, _delivery} = store_output(store, "new", "new authority", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, old, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, old_delivery)
      owner = self()

      fault = fn
        :before_session_snapshot_rename ->
          send(owner, {:candidate_pinned, self()})

          receive do
            :resume_snapshot -> :ok
          end

        _point ->
          :ok
      end

      writer =
        Task.async(fn ->
          SessionStore.save(data_with_output(id, new, Continuation.new()), config_dir,
            artifact_runtime: runtime,
            fault_injector: fault
          )
        end)

      # The test deadline bounds readiness; durable pinning has no one-second latency contract.
      writer_pid =
        receive do
          {:candidate_pinned, writer_pid} ->
            writer_pid

          {ref, result} when ref == writer.ref ->
            flunk("snapshot writer returned before candidate pinning: #{inspect(result)}")
        end

      reader =
        Task.async(fn ->
          send(owner, :reader_started)
          SessionStore.load(id, Path.join(config_dir, "."), artifact_runtime: runtime)
        end)

      # The reader is linked, so its crash ends the test; a start has no one-second latency contract either.
      receive do
        :reader_started ->
          :ok

        {ref, result} when ref == reader.ref ->
          flunk("snapshot reader returned before the writer resumed: #{inspect(result)}")
      end

      assert :ok =
               SessionStore.save(sample_data(id), Path.join(dir, "independent-config"),
                 artifact_runtime: independent_runtime
               )

      assert Task.yield(reader, 0) == nil
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)
      send(writer_pid, :resume_snapshot)

      # Both tasks finish with durable disk work.
      # Awaiting monitors them, so their exit or the test deadline ends the wait.
      assert :ok = Task.await(writer, :infinity)
      assert {:ok, loaded} = Task.await(reader, :infinity)
      assert [{:tool_call, %ToolCall{output: ^new}}] = loaded.messages
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "new authority"}} =
               ArtifactStore.fetch(store, new.reference, new.selection)
    end

    test "a failed old-pin release after commit does not turn a durable save into failure", %{
      tmp_dir: dir
    } do
      root = Path.join(dir, "artifacts")
      runtime = start_artifact_runtime(root)
      faults = :atomics.new(2, signed: false)
      session_id = "release-leak"
      store = start_faulted_store(runtime, session_id, release_fault(faults))
      {old_output, old_delivery} = store_output(store, "old", "old pinned", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, old_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, old_delivery)
      {new_output, _new_delivery} = store_output(store, "new", "new pinned", "text/plain")
      :atomics.put(faults, 1, 1)
      :atomics.put(faults, 2, 0)

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, new_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      assert {:ok, reopened} = ArtifactStores.ensure_record(session_id, runtime)

      assert {:ok, loaded} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      assert [{:tool_call, %ToolCall{output: ^new_output}}] = loaded.messages

      assert {:ok, %{bytes: "new pinned"}} =
               ArtifactStore.fetch(reopened, new_output.reference, new_output.selection)
    end

    test "deletes JSON durably before artifact drop and leaves failed drops charged", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      session_id = "ordered-delete"
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)
      {output, delivery} = store_output(store, "retained", "retained bytes", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      active = begin_output_capture(store, "still-active", "text/plain")

      assert {:error, :record_in_use} =
               SessionStore.delete(session_id, config_dir, artifact_runtime: runtime)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{session_id}.json")
      refute File.exists?(path)
      assert %{namespaces: 1, artifacts: 2} = ArtifactQuota.usage(runtime.quota)

      assert {:ok, %{bytes: "retained bytes"}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert {:ok, _stored} = ArtifactStore.finish(store, active, :complete)
      assert :ok = SessionStore.delete(session_id, config_dir, artifact_runtime: runtime)
      assert %{namespaces: 0, artifacts: 0} = ArtifactQuota.usage(runtime.quota)
    end
  end

  # ── Delete ──────────────────────────────────────────────────────────────────

  describe "job ledger" do
    test "job output named only by the ledger stays pinned and loads with its record", %{
      tmp_dir: dir
    } do
      id = "job-ledger-evidence"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "job-output", "PASS\n", "text/plain")
      ledger = settled_ledger(output.reference)

      assert :ok = SessionStore.save(Map.put(sample_data(id), :job_ledger, ledger), dir, opts)
      assert :ok = ArtifactStore.release(store, delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "PASS\n"}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert {:ok, %{job_ledger: ^ledger}} = SessionStore.load(id, dir, opts)
    end

    test "a record without a jobs section loads an empty ledger, bare or enveloped", %{
      tmp_dir: dir
    } do
      assert :ok = SessionStore.save(sample_data("bare-without-jobs"), dir)
      refute Map.has_key?(read_saved_record(dir, "bare-without-jobs"), "jobs")
      assert {:ok, %{job_ledger: bare}} = SessionStore.load("bare-without-jobs", dir)
      assert bare == JobLedger.new()

      id = "enveloped-without-jobs"
      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft_snapshot("draft"), dir)
      assert :ok = SessionStore.save(sample_data(id), dir)
      assert %{"version" => 7, "conversation" => conversation} = read_saved_record(dir, id)
      refute Map.has_key?(conversation, "jobs")
      assert {:ok, %{job_ledger: enveloped}} = SessionStore.load(id, dir)
      assert enveloped == JobLedger.new()
    end

    test "a ledger saved inside a draft envelope loads unchanged", %{tmp_dir: dir} do
      id = "enveloped-jobs"
      ledger = settled_ledger(nil)
      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft_snapshot("draft"), dir)
      assert :ok = SessionStore.save(Map.put(sample_data(id), :job_ledger, ledger), dir)

      assert %{"conversation" => %{"jobs" => %{"next_seq" => 2}}} = read_saved_record(dir, id)
      assert {:ok, %{job_ledger: ^ledger}} = SessionStore.load(id, dir)
    end

    test "an invalid jobs section rejects the record instead of dropping history", %{
      tmp_dir: dir
    } do
      id = "invalid-jobs"

      assert :ok =
               SessionStore.save(Map.put(sample_data(id), :job_ledger, settled_ledger(nil)), dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{id}.json")
      record = read_saved_record(dir, id)
      File.write!(path, JSON.encode!(put_in(record, ["jobs", "version"], 99)))

      assert {:error, :invalid_job_ledger} = SessionStore.load(id, dir)
    end
  end

  defp settled_ledger(reference) do
    now = ~U[2026-11-24 10:00:00Z]
    spec = %{command: "make test", cwd: "/project", background?: true, timeout_secs: 30}
    {:ok, record, ledger} = JobLedger.admit(JobLedger.new(), spec, 1, now)
    output = %{reference: reference, preview: "PASS"}
    JobLedger.settle(ledger, record.id, 1, :failed, 42, output, now)
  end

  defp read_saved_record(dir, id) do
    dir
    |> SessionStore.sessions_dir()
    |> Path.join("#{id}.json")
    |> File.read!()
    |> JSON.decode!()
  end

  describe "delete/2" do
    test "deletes a saved session", %{tmp_dir: dir} do
      data = sample_data()
      SessionStore.save(data, dir)

      assert :ok = SessionStore.delete(data.id, dir)
      assert {:error, _} = SessionStore.load(data.id, dir)
    end
  end

  # ── Clear all ───────────────────────────────────────────────────────────────

  describe "clear_all/1" do
    test "history clearing keeps a draft-only record and explicit delete removes its namespace",
         %{tmp_dir: dir} do
      id = "unsent-only"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "attachment", "unsent", "text/plain")
      draft = captured_draft(output.reference)

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir, opts)
      assert :ok = ArtifactStore.release(store, delivery)

      for saved_id <- ["saved-history", "another-history"] do
        assert :ok = SessionStore.save(sample_data(saved_id), dir, opts)
      end

      assert :ok = SessionStore.clear_all(dir, opts)

      assert {:error, :enoent} = SessionStore.load("saved-history", dir)
      assert {:error, :enoent} = SessionStore.load("another-history", dir)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir, opts)

      assert {:ok, %{bytes: "unsent"}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert %{namespaces: 1, artifacts: 1} = ArtifactQuota.usage(runtime.quota)

      assert :ok = SessionStore.delete(id, dir, opts)
      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir, opts)
      assert %{namespaces: 0, artifacts: 0} = ArtifactQuota.usage(runtime.quota)
    end
  end

  # ── Atomic writes ──────────────────────────────────────────────────────────

  describe "atomic writes" do
    test "overwrites an existing session", %{tmp_dir: dir} do
      data1 = %{
        sample_data()
        | messages: [{:user, "first"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      data2 = %{data1 | messages: [{:user, "second"}]}

      SessionStore.save(data1, dir)
      SessionStore.save(data2, dir)

      {:ok, loaded} = SessionStore.load(data1.id, dir)
      assert [{:user, "second"}] = loaded.messages
    end

    test "a non-serializable pid leaves the prior durable snapshot unchanged", %{tmp_dir: dir} do
      data = %{
        sample_data("pid-rejected")
        | messages: [{:user, "durable"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      durable_json = File.read!(path)

      invalid_call = ToolCall.new("pid-call", "test", %{"owner" => self()})

      invalid = %{
        data
        | messages: [{:tool_call, invalid_call}],
          message_ids: [2]
      }

      assert {:error, {:snapshot_encode_failed, _reason}} = SessionStore.save(invalid, dir)
      assert File.read!(path) == durable_json
      refute durable_json =~ "#PID"
      assert {:ok, %{messages: [{:user, "durable"}]}} = SessionStore.load(data.id, dir)
    end

    test "imports version two text without inventing complete output facts", %{tmp_dir: dir} do
      tool_call =
        ToolCall.new("legacy-truncated", "read_file")
        |> ToolCall.complete("prefix [truncated]")

      data = %{
        sample_data("version-two-output")
        | messages: [{:tool_call, tool_call}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      current = path |> File.read!() |> JSON.decode!()

      legacy_messages =
        Enum.map(current["messages"], fn message -> Map.delete(message, "output") end)

      legacy =
        current
        |> Map.put("version", 2)
        |> Map.delete("artifact_generation")
        |> Map.put("messages", legacy_messages)
        |> put_in(["continuation", "version"], 2)

      File.write!(path, JSON.encode!(legacy))

      assert {:ok, %{messages: [{:tool_call, loaded}]}} =
               SessionStore.load(data.id, dir)

      assert loaded.result == "prefix [truncated]"
      assert loaded.output == nil
    end
  end

  # ── Prune ───────────────────────────────────────────────────────────────────

  describe "prune/2" do
    test "prunes exactly the expired records and leaves recent ones untouched on retry", %{
      tmp_dir: dir
    } do
      now = DateTime.utc_now()
      old_ts = now |> DateTime.add(-60, :day) |> DateTime.to_iso8601()
      new_ts = DateTime.to_iso8601(now)

      assert :ok = SessionStore.save(%{sample_data("old-session") | timestamp: old_ts}, dir)
      assert :ok = SessionStore.save(%{sample_data("new-session") | timestamp: new_ts}, dir)

      assert SessionStore.prune(30, dir) == 1
      assert {:error, :enoent} = SessionStore.load("old-session", dir)
      assert {:ok, %{id: "new-session"}} = SessionStore.load("new-session", dir)
      assert SessionStore.prune(30, dir) == 0
      assert {:ok, %{id: "new-session"}} = SessionStore.load("new-session", dir)
    end

    test "pruning a transcript does not revoke its durable identity", %{tmp_dir: dir} do
      session_id = "old-transcript-stable-token"
      old_timestamp = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -40, :day))
      data = %{sample_data(session_id) | timestamp: old_timestamp}

      assert :ok = SessionStore.save(data, dir)

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(session_id, "stable-token", dir)

      assert SessionStore.prune(30, dir) == 1
      assert {:error, _reason} = SessionStore.load(session_id, dir)

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(session_id, "replacement-token", dir)
    end
  end

  @spec start_artifact_runtime(String.t()) :: MingaAgent.ArtifactStores.Runtime.t()
  defp start_artifact_runtime(root) do
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "ArtifactSupervisor#{suffix}"),
      root: root,
      quota: Module.concat(__MODULE__, "ArtifactQuota#{suffix}"),
      registry: Module.concat(__MODULE__, "ArtifactRegistry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "ArtifactStores#{suffix}")
    ]

    child =
      Supervisor.child_spec({ArtifactSupervisor, opts},
        id: {:session_store_artifacts, suffix},
        restart: :temporary
      )

    _supervisor = start_supervised!(child)
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    runtime
  end

  @spec start_faulted_store(
          MingaAgent.ArtifactStores.Runtime.t(),
          String.t(),
          MingaAgent.ArtifactStorage.FaultInjector.t()
        ) :: GenServer.server()
  defp start_faulted_store(runtime, session_id, fault_injector) do
    name = {:via, Registry, {runtime.registry, session_id}}

    child =
      Supervisor.child_spec(
        {ArtifactStore,
         root: runtime.root,
         quota: runtime.quota,
         session_id: session_id,
         limits: runtime.limits,
         name: name,
         fault_injector: fault_injector},
        restart: :transient
      )

    {:ok, store} = DynamicSupervisor.start_child(runtime.store_supervisor, child)
    store
  end

  @spec release_fault(:atomics.atomics_ref()) :: MingaAgent.ArtifactStorage.FaultInjector.t()
  defp release_fault(faults) do
    fn
      :before_metadata_checkpoint ->
        release_fault_checkpoint(faults, :atomics.get(faults, 1))

      _point ->
        :ok
    end
  end

  @spec release_fault_checkpoint(:atomics.atomics_ref(), 0 | 1) ::
          :ok | {:error, :injected_old_pin_release_failure}
  defp release_fault_checkpoint(_faults, 0), do: :ok

  defp release_fault_checkpoint(faults, 1) do
    case :atomics.add_get(faults, 2, 1) do
      3 -> {:error, :injected_old_pin_release_failure}
      _other -> :ok
    end
  end

  @spec data_with_output(String.t(), Output.t(), Continuation.t()) ::
          SessionStore.session_data()
  defp data_with_output(session_id, output, continuation) do
    tool_call =
      ToolCall.new("display-call", "read_file") |> ToolCall.complete(output.view, output)

    %{
      sample_data(session_id)
      | messages: [{:tool_call, tool_call}],
        message_ids: [1],
        pinned_ids: MapSet.new(),
        continuation: continuation
    }
  end

  @spec store_output(GenServer.server(), String.t(), binary(), String.t()) ::
          {Output.t(), tuple()}
  defp store_output(store, call_id, payload, media_type) do
    capture = begin_output_capture(store, call_id, media_type)
    assert {:ok, _progress} = ArtifactStore.append(store, capture, payload)
    assert {:ok, stored} = ArtifactStore.finish(store, capture, :complete)
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(payload), byte_size(payload))

    attachments =
      case media_type do
        "image/png" ->
          {:ok, attachment} = Attachment.image(stored.reference, "#{call_id}.png")
          [attachment]

        _text ->
          []
      end

    {:ok, output} =
      Output.new("#{call_id} output", stored.capture, range,
        reference: stored.reference,
        attachments: attachments
      )

    {output, {:delivery, "snapshot-test", call_id}}
  end

  @spec begin_output_capture(GenServer.server(), String.t(), String.t()) :: term()
  defp begin_output_capture(store, call_id, media_type) do
    {:ok, spec} =
      CaptureSpec.new(
        media_type: media_type,
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, "snapshot-test", call_id}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    capture
  end

  @spec continuation_with_outputs(Output.t(), Output.t()) :: Continuation.t()
  defp continuation_with_outputs(branch_output, checkpoint_output) do
    frozen_result =
      Context.tool_result_message("read_file", "frozen-call", branch_output.view, %{
        tool_outcome: :complete,
        is_error: false,
        output: branch_output
      })

    {:ok, frozen} = Continuation.seed_messages(Continuation.new(), [frozen_result], 1)
    {:ok, frozen} = Continuation.branch_at(frozen, "inactive", 1)

    {:ok, continuation} =
      Continuation.restore(
        [],
        frozen.revision,
        frozen.revision,
        [],
        frozen.branch_messages,
        :lossless
      )

    {:ok, request, continuation} =
      Continuation.begin_request(continuation, "snapshot-request", 1, "inspect")

    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [],
      metadata: %{},
      tool_calls: [ReqLLM.ToolCall.new("current-call", "read_file", ~s({"path":"a"}))]
    }

    {:ok, checkpoint_id, continuation} =
      Continuation.checkpoint_tool_group(
        continuation,
        request.request_id,
        request.messages ++ [assistant],
        [
          %{
            tool_call_id: "current-call",
            name: "read_file",
            arguments: %{"path" => "a"}
          }
        ]
      )

    {:ok, continuation} =
      Continuation.admit_tool_effect(
        continuation,
        request.request_id,
        checkpoint_id,
        "current-call",
        "read_file",
        %{"path" => "a"}
      )

    result =
      Context.tool_result_message("read_file", "current-call", checkpoint_output.view, %{
        tool_outcome: :complete,
        is_error: false,
        output: checkpoint_output
      })

    {:ok, continuation} =
      Continuation.complete_tool_effect(
        continuation,
        request.request_id,
        checkpoint_id,
        "current-call",
        result
      )

    continuation
  end

  @spec retained_text_output(String.t(), binary()) :: Output.t()
  defp retained_text_output(id, payload) do
    reference = retained_reference(id, "text/plain", payload)
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(payload), byte_size(payload))

    {:ok, revision} =
      Revision.new(
        source_kind: :disk,
        source_id: "fixture.txt",
        scope: range,
        generation: 7,
        sha256: Reference.digest(payload)
      )

    {:ok, output} =
      Output.new("full retained", :complete, range,
        presentation: {:truncated, 5},
        reference: reference,
        revision: revision
      )

    output
  end

  @spec retained_image_output(String.t(), binary()) :: Output.t()
  defp retained_image_output(id, payload) do
    reference = retained_reference(id, "image/png", payload)
    {:ok, attachment} = Attachment.image(reference, "fixture.png")
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(payload), byte_size(payload))

    {:ok, output} =
      Output.new("[image: fixture.png]", :complete, range,
        reference: reference,
        attachments: [attachment]
      )

    output
  end

  @spec retained_reference(String.t(), String.t(), binary()) :: Reference.t()
  defp retained_reference(id, media_type, payload) do
    artifact_id = String.pad_trailing(id, 32, "x")
    {:ok, token} = Reference.token("codec-session", artifact_id)

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: media_type,
        bytes: byte_size(payload),
        sha256: Reference.digest(payload)
      )

    reference
  end

  @spec private_mode?(non_neg_integer(), non_neg_integer()) :: boolean()
  defp private_mode?(mode, mask) do
    Bitwise.band(mode, mask) == 0
  end

  defp model_selection,
    do: MingaAgent.Test.ModelSelectionFixture.selection(model_provider: "test")
end
