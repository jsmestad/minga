defmodule MingaEditor.State.LSP.PendingRequestsTest do
  @moduledoc "Pure lifecycle index invariants for LSP pending requests."

  use ExUnit.Case, async: true

  alias MingaEditor.State.LSP.FormatOperation
  alias MingaEditor.State.LSP.PendingRequests

  test "tracks unrelated buffers independently and returns the newest format operation" do
    first = operation(spawn_process(), make_ref())
    second = operation(spawn_process(), make_ref())

    assert {:ok, pending} = PendingRequests.track_format(PendingRequests.new(), first)
    assert {:ok, pending} = PendingRequests.track_format(pending, second)
    assert PendingRequests.fetch_format(pending, first.ref) == {:ok, first}
    assert PendingRequests.format_for_buffer(pending, second.buffer) == second
    assert PendingRequests.newest_format(pending) == second
  end

  test "refuses to replace a Buffer format operation without an explicit drop workflow" do
    buffer = spawn_process()
    first = operation(buffer, make_ref())
    replacement = operation(buffer, make_ref())

    assert {:ok, pending} = PendingRequests.track_format(PendingRequests.new(), first)
    assert PendingRequests.track_format(pending, replacement) == {:error, :buffer_busy}

    pending = PendingRequests.drop_format(pending, first.ref)
    assert {:ok, pending} = PendingRequests.track_format(pending, replacement)
    assert PendingRequests.format_for_buffer(pending, buffer) == replacement
  end

  test "take for a format removes it from every index" do
    first = operation(spawn_process(), make_ref())
    second = operation(spawn_process(), make_ref())
    {:ok, pending} = PendingRequests.track_format(PendingRequests.new(), first)
    {:ok, pending} = PendingRequests.track_format(pending, second)

    assert {:ok, {:format, ^second}, pending} = PendingRequests.take(pending, second.ref)
    assert PendingRequests.newest_format(pending) == first
    assert PendingRequests.fetch_format(pending, second.ref) == :error
    assert PendingRequests.format_for_buffer(pending, second.buffer) == nil
  end

  test "current-origin response stores identity and is taken once" do
    ref = make_ref()
    client = spawn_process()
    buffer = spawn_process()

    assert {:ok, pending} =
             PendingRequests.track_response(
               PendingRequests.new(),
               ref,
               :definition,
               client,
               buffer,
               7,
               nil,
               {3, 4}
             )

    assert PendingRequests.fetch(pending, ref) ==
             {:ok, {:response, :definition, client, buffer, 7, nil, {3, 4}}}

    assert {:ok, {:response, :definition, ^client, ^buffer, 7, nil, {3, 4}}, pending} =
             PendingRequests.take(pending, ref)

    assert PendingRequests.fetch(pending, ref) == :error
  end

  test "current-origin response accepts nil cursor for L06 and code lens kinds" do
    client = spawn_process()
    buffer = spawn_process()

    for kind <- [
          :document_symbol,
          :workspace_symbol,
          :incoming_calls,
          :outgoing_calls,
          :code_lens,
          :code_lens_resolve
        ] do
      assert {:ok, pending} =
               PendingRequests.track_response(
                 PendingRequests.new(),
                 make_ref(),
                 kind,
                 client,
                 buffer,
                 7,
                 nil,
                 nil
               )

      assert map_size(pending.by_ref) == 1
    end

    cursor_required_kind = String.to_existing_atom("definition")

    assert_raise FunctionClauseError, fn ->
      PendingRequests.track_response(
        PendingRequests.new(),
        make_ref(),
        cursor_required_kind,
        client,
        buffer,
        7,
        nil,
        nil
      )
    end
  end

  test "new code-action admission supersedes the prior generation for one origin" do
    client = spawn_process()
    buffer = spawn_process()
    context = document_context(client, buffer)
    first_ref = make_ref()
    second_ref = make_ref()

    assert {:ok, pending} =
             PendingRequests.track_workspace_response(
               PendingRequests.new(),
               first_ref,
               :code_action,
               context,
               nil,
               {0, 0}
             )

    assert {:ok, {:workspace_response, :code_action, first_generation, ^context, nil, {0, 0}}} =
             PendingRequests.fetch(pending, first_ref)

    assert {:ok, pending} =
             PendingRequests.track_workspace_response(
               pending,
               second_ref,
               :code_action,
               context,
               nil,
               {0, 0}
             )

    assert PendingRequests.fetch(pending, first_ref) == :error

    assert {:ok, {:workspace_response, :code_action, second_generation, ^context, nil, {0, 0}}} =
             PendingRequests.fetch(pending, second_ref)

    assert second_generation > first_generation

    refute PendingRequests.workspace_generation_current?(
             pending,
             :code_action,
             buffer,
             first_generation
           )

    assert PendingRequests.workspace_generation_current?(
             pending,
             :code_action,
             buffer,
             second_generation
           )
  end

  test "consuming a code-action reply keeps its generation but frees its reference" do
    client = self()
    buffer = spawn_process()
    context = document_context(client, buffer)
    ref = make_ref()
    next_ref = make_ref()

    assert {:ok, pending} =
             PendingRequests.track_workspace_response(
               PendingRequests.new(),
               ref,
               :code_action,
               context,
               nil,
               {0, 0}
             )

    assert {:error, :duplicate_ref} =
             PendingRequests.track_workspace_response(
               pending,
               ref,
               :code_action,
               context,
               nil,
               {0, 0}
             )

    assert {:ok, {:workspace_response, :code_action, generation, ^context, nil, {0, 0}}, pending} =
             PendingRequests.take(pending, ref)

    assert PendingRequests.take(pending, ref) == :error

    assert PendingRequests.workspace_generation_current?(
             pending,
             :code_action,
             buffer,
             generation
           )

    assert {:ok, pending} = PendingRequests.track_hover(pending, ref, client)

    assert {:ok, newer} =
             PendingRequests.track_workspace_response(
               pending,
               next_ref,
               :code_action,
               context,
               nil,
               {0, 0}
             )

    retired = PendingRequests.retire_buffer(pending, buffer)

    for state <- [newer, retired] do
      assert PendingRequests.fetch(state, ref) == {:ok, {:hover, client}}

      refute PendingRequests.workspace_generation_current?(
               state,
               :code_action,
               buffer,
               generation
             )
    end

    assert PendingRequests.fetch(PendingRequests.retire_buffer(newer, buffer), next_ref) == :error
  end

  test "L07 responses and L08 inlay use typed variants" do
    client = spawn_process()
    buffer = spawn_process()
    raw_item = %{"label" => "a"}

    assert {:ok, pending} =
             PendingRequests.track_completion_result(
               PendingRequests.new(),
               make_ref(),
               :primary,
               client,
               buffer,
               1,
               2,
               {3, 4}
             )

    assert {:ok, pending} =
             PendingRequests.track_completion_resolve(
               pending,
               make_ref(),
               client,
               buffer,
               1,
               2,
               raw_item
             )

    assert {:ok, pending} =
             PendingRequests.track_signature_help(pending, make_ref(), client, buffer, 1, {3, 4})

    inlay_ref = make_ref()

    assert {:ok, pending} =
             PendingRequests.track_inlay_hint(pending, inlay_ref, client, buffer, 1, nil, 5, 24)

    assert PendingRequests.fetch(pending, inlay_ref) ==
             {:ok, {:inlay_hint, client, buffer, 1, nil, 5, 24}}

    refute function_exported?(PendingRequests, :track_response, 3)
  end

  test "takes the admitted stable completion fact unchanged and only once" do
    ref = make_ref()
    client = spawn_process()
    buffer = spawn_process()
    fact = {ref, :primary, {:lsp_client, client}, client, buffer, 1, make_ref(), 2, {3, 4}}

    pending = PendingRequests.new()

    assert_raise FunctionClauseError, fn ->
      PendingRequests.track_completion_result(pending, put_elem(fact, 8, {-1, 4}))
    end

    assert {:ok, pending} = PendingRequests.track_completion_result(pending, fact)

    assert PendingRequests.track_completion_result(pending, put_elem(fact, 1, :secondary)) ==
             {:error, :duplicate_ref}

    assert {:ok, {:completion_result, ^fact}, pending} = PendingRequests.take(pending, ref)
    assert PendingRequests.fetch(pending, ref) == :error
  end

  test "drop_completion_requests removes completion variants and preserves unrelated indexes" do
    client = spawn_process()
    buffer = spawn_process()
    result_ref = make_ref()
    resolve_ref = make_ref()
    signature_ref = make_ref()
    format = operation(buffer, make_ref())

    assert {:ok, pending} =
             PendingRequests.track_completion_result(
               PendingRequests.new(),
               result_ref,
               :primary,
               client,
               buffer,
               1,
               2,
               {3, 4}
             )

    assert {:ok, pending} =
             PendingRequests.track_completion_resolve(
               pending,
               resolve_ref,
               client,
               buffer,
               1,
               2,
               %{"label" => "a"}
             )

    assert {:ok, pending} =
             PendingRequests.track_signature_help(
               pending,
               signature_ref,
               client,
               buffer,
               1,
               {3, 4}
             )

    assert {:ok, pending} = PendingRequests.track_format(pending, format)

    pending = PendingRequests.drop_completion_requests(pending)

    assert PendingRequests.fetch(pending, result_ref) == :error
    assert PendingRequests.fetch(pending, resolve_ref) == :error

    assert PendingRequests.fetch(pending, signature_ref) ==
             {:ok, {:signature_help, client, buffer, 1, {3, 4}}}

    assert PendingRequests.fetch_format(pending, format.ref) == {:ok, format}
    assert PendingRequests.format_for_buffer(pending, buffer) == format
    assert PendingRequests.newest_format(pending) == format
  end

  test "current-origin response rejects invalid version and cursor" do
    client = spawn_process()
    buffer = spawn_process()

    assert_raise FunctionClauseError, fn ->
      PendingRequests.track_response(
        PendingRequests.new(),
        make_ref(),
        :definition,
        client,
        buffer,
        -1,
        nil,
        {0, 0}
      )
    end

    assert_raise FunctionClauseError, fn ->
      PendingRequests.track_response(
        PendingRequests.new(),
        make_ref(),
        :definition,
        client,
        buffer,
        0,
        nil,
        {-1, 0}
      )
    end

    assert_raise FunctionClauseError, fn ->
      PendingRequests.track_inlay_hint(
        PendingRequests.new(),
        make_ref(),
        client,
        buffer,
        0,
        nil,
        -1,
        1
      )
    end

    assert_raise FunctionClauseError, fn ->
      PendingRequests.track_inlay_hint(
        PendingRequests.new(),
        make_ref(),
        client,
        buffer,
        0,
        nil,
        0,
        0
      )
    end
  end

  test "rejects duplicate refs across L07 L08 response operation and format requests" do
    ref = make_ref()
    operation = operation(spawn_process(), ref)

    pending = PendingRequests.new()

    assert {:ok, pending} =
             PendingRequests.track_completion_result(
               pending,
               ref,
               :primary,
               self(),
               spawn_process(),
               0,
               1,
               {0, 0}
             )

    assert PendingRequests.track_inlay_hint(pending, ref, self(), spawn_process(), 0, nil, 0, 1) ==
             {:error, :duplicate_ref}

    assert PendingRequests.track_operation(pending, ref, :references, 1, nil) ==
             {:error, :duplicate_ref}

    assert PendingRequests.track_format(pending, operation) == {:error, :duplicate_ref}
  end

  test "take_operations_for_tab retires only matching operations" do
    current_ref = make_ref()
    other_ref = make_ref()
    response_ref = make_ref()
    rename_ref = make_ref()
    workspace_ref = make_ref()
    context = document_context(self(), spawn_process())
    format = operation(spawn_process(), make_ref())

    assert {:ok, pending} =
             PendingRequests.track_operation(
               PendingRequests.new(),
               current_ref,
               :references,
               1,
               10
             )

    assert {:ok, pending} = PendingRequests.track_operation(pending, other_ref, :rename, 2, 20)

    assert {:ok, pending} =
             PendingRequests.track_response(
               pending,
               response_ref,
               :code_lens,
               spawn_process(),
               spawn_process(),
               0,
               nil,
               nil
             )

    assert {:ok, pending} =
             PendingRequests.track_workspace_operation(
               pending,
               rename_ref,
               :rename,
               3,
               10,
               context
             )

    assert {:ok, pending} =
             PendingRequests.track_workspace_response(
               pending,
               workspace_ref,
               :code_action,
               context,
               10,
               {0, 0}
             )

    assert {:ok, pending} = PendingRequests.track_format(pending, format)

    expected =
      for {ref, request} <- pending.by_ref, ref in [current_ref, rename_ref], do: request

    assert {^expected, pending} = PendingRequests.take_operations_for_tab(pending, 10)
    assert {[], ^pending} = PendingRequests.take_operations_for_tab(pending, 10)

    assert PendingRequests.fetch(pending, current_ref) == :error
    assert PendingRequests.fetch(pending, rename_ref) == :error

    assert {:ok, {:workspace_response, :code_action, _, ^context, 10, {0, 0}}} =
             PendingRequests.fetch(pending, workspace_ref)

    assert PendingRequests.fetch(pending, other_ref) == {:ok, {:operation, :rename, 2, 20}}

    assert {:ok, {:response, :code_lens, _client, _buffer, 0, nil, nil}} =
             PendingRequests.fetch(pending, response_ref)

    assert PendingRequests.fetch_format(pending, format.ref) == {:ok, format}
  end

  test "hover and semantic token requests preserve identity exactly" do
    hover_ref = make_ref()
    semantic_ref = make_ref()
    buffer = spawn_process()
    client = spawn_process()
    legend = {["variable"], []}

    assert {:ok, pending} =
             PendingRequests.track_hover(PendingRequests.new(), hover_ref, client)

    assert {:ok, pending} =
             PendingRequests.track_semantic_tokens(
               pending,
               semantic_ref,
               client,
               buffer,
               7,
               :utf16,
               legend
             )

    assert PendingRequests.fetch(pending, hover_ref) == {:ok, {:hover, client}}

    assert PendingRequests.fetch(pending, semantic_ref) ==
             {:ok, {:semantic_tokens, client, buffer, 7, :utf16, legend}}

    for {version, legend} <- [{-1, legend}, {7, :bad_legend}] do
      assert_raise FunctionClauseError, fn ->
        PendingRequests.track_semantic_tokens(
          pending,
          make_ref(),
          client,
          buffer,
          version,
          :utf16,
          legend
        )
      end
    end
  end

  defp operation(buffer, ref) do
    FormatOperation.new(
      client: self(),
      ref: ref,
      buffer: buffer,
      version: 0,
      encoding: :utf8,
      spinner_timer: make_ref(),
      cancellable_timer: make_ref(),
      timeout_timer: make_ref()
    )
  end

  defp document_context(client, buffer) do
    %Minga.LSP.DocumentContext{
      client: client,
      buffer: buffer,
      uri: "file:///tmp/code-action.ex",
      buffer_revision: 0,
      buffer_sequence: 0,
      lsp_version: 1,
      encoding: :utf16
    }
  end

  defp spawn_process do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> send(pid, :stop) end)
    pid
  end
end
