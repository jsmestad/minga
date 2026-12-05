defmodule Minga.Test.Storyboard.TranscriptSourceProvider do
  @moduledoc false

  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse.MetadataHandle

  @path "lib/retry.ex"
  @old "def retry?(_reason), do: true"
  @new "def retry?(reason), do: reason != :usage_limit_reached"

  @spec opts() :: keyword()
  def opts do
    [
      model_resolver_opts: ModelSelectionFixture.resolver_opts(display_name: "Offline edit"),
      credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
      config: %MingaAgent.Config{compaction_threshold: nil, tool_approval: :none},
      skip_api_key_env: true,
      max_retries: 0,
      llm_client: &respond/3
    ]
  end

  @spec prepare_files(Path.t()) :: :ok
  def prepare_files(root) do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, @path), "defmodule Retry do\n  #{@old}\nend\n")
  end

  @spec task_clock() :: MingaEditor.State.AgentConnection.task_clock()
  def task_clock, do: fn _sample -> 1_700_000_000_250 end

  @spec respond(LLMDB.Model.t(), [ReqLLM.Message.t()], keyword()) ::
          {:ok, ReqLLM.StreamResponse.t()}
  defp respond(model, messages, _opts) do
    case List.last(messages) do
      %{role: :user} ->
        stream(
          model,
          [StreamChunk.tool_call("read_file", %{"path" => @path}, %{id: "read-retry"})],
          :tool_use
        )

      %{role: :tool, tool_call_id: "read-retry", content: content} ->
        text = for %{type: :text, text: text} <- content, into: "", do: text
        [_, revision] = Regex.run(~r/\[expected_revision: ([^\]\s]+)\]/, text)

        args = %{
          "path" => @path,
          "expected_revision" => revision,
          "edits" => [%{"old_text" => @old, "new_text" => @new}]
        }

        stream(model, [StreamChunk.tool_call("edit_file", args, %{id: "edit-retry"})], :tool_use)

      %{role: :tool, tool_call_id: "edit-retry"} ->
        stream(model, [StreamChunk.text("Usage limits are no longer retried.")], :stop)
    end
  end

  @spec stream(LLMDB.Model.t(), [StreamChunk.t()], atom()) :: {:ok, ReqLLM.StreamResponse.t()}
  defp stream(model, chunks, reason) do
    {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks ++ [StreamChunk.meta(%{finish_reason: reason})],
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new()
     }}
  end
end
