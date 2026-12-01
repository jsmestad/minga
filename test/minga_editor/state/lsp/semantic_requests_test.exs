defmodule MingaEditor.State.LSP.SemanticRequestsTest do
  use ExUnit.Case, async: true

  alias Minga.LSP.DocumentContext
  alias MingaEditor.State.LSP.SemanticRequests

  @legend {["variable"], []}
  @names {"@lsp.type.variable"}

  # Builds a buffer's request in each phase, with the reference it holds (or nil).
  defp in_phase(:due, buffer, client) do
    {requests, :none} =
      SemanticRequests.synced(SemanticRequests.new(), context(buffer, client, 5), @legend)

    {requests, nil}
  end

  defp in_phase(:requested, buffer, client) do
    {requests, nil} = in_phase(:due, buffer, client)
    ref = make_ref()
    {SemanticRequests.requested(requests, buffer, ref), ref}
  end

  defp in_phase(:converting, buffer, client) do
    {requests, ref} = in_phase(:requested, buffer, client)
    {SemanticRequests.converting(requests, ref, @names), ref}
  end

  defp in_phase(:settled, buffer, client) do
    {requests, ref} = in_phase(:requested, buffer, client)
    {SemanticRequests.settle(requests, ref), ref}
  end

  defp context(buffer, client, sequence, lsp_version \\ 1) do
    %DocumentContext{
      client: client,
      buffer: buffer,
      uri: "file:///tmp/semantic-requests.ex",
      buffer_revision: 3,
      buffer_sequence: sequence,
      lsp_version: lsp_version,
      encoding: :utf16
    }
  end

  setup do
    %{buffer: spawn(fn -> :ok end), client: spawn(fn -> :ok end)}
  end

  test "a newer synced state supersedes a request in every phase, cancelling only one the client holds",
       ctx do
    for {phase, cancels?} <- [due: false, requested: true, converting: false, settled: false] do
      {requests, ref} = in_phase(phase, ctx.buffer, ctx.client)
      newer = context(ctx.buffer, ctx.client, 6, 2)
      {requests, cancel} = SemanticRequests.synced(requests, newer, @legend)

      assert cancel == if(cancels?, do: {:cancel, ctx.client, ref}, else: :none), "#{phase}"
      assert SemanticRequests.due(requests, ctx.buffer) == {:ok, newer}, "#{phase}"
      if ref, do: assert(SemanticRequests.fetch_requested(requests, ref) == :unknown)
      if ref, do: assert(SemanticRequests.converted(requests, ref) == :unknown)
    end
  end

  test "the same synced state again changes nothing in any phase", ctx do
    for phase <- [:due, :requested, :converting, :settled] do
      {requests, _ref} = in_phase(phase, ctx.buffer, ctx.client)

      assert SemanticRequests.synced(requests, context(ctx.buffer, ctx.client, 5), @legend) ==
               {requests, :none}
    end
  end

  test "a buffer change past the synced state settles every unsettled phase", ctx do
    for {phase, cancels?} <- [due: false, requested: true, converting: false, settled: false] do
      {requests, ref} = in_phase(phase, ctx.buffer, ctx.client)

      # A change the synced state already contains changes nothing.
      assert SemanticRequests.buffer_changed(requests, ctx.buffer, 5) == {requests, :none}

      {changed, cancel} = SemanticRequests.buffer_changed(requests, ctx.buffer, 6)
      assert cancel == if(cancels?, do: {:cancel, ctx.client, ref}, else: :none), "#{phase}"
      assert SemanticRequests.due(changed, ctx.buffer) == :not_due
      if ref, do: assert(SemanticRequests.fetch_requested(changed, ref) == :unknown)
      if ref, do: assert(SemanticRequests.converted(changed, ref) == :unknown)
    end
  end

  test "only a requested phase takes an answer, and only a converting phase takes its conversion",
       ctx do
    for phase <- [:due, :requested, :converting, :settled] do
      {requests, ref} = in_phase(phase, ctx.buffer, ctx.client)
      ref = ref || make_ref()
      context = context(ctx.buffer, ctx.client, 5)
      buffer = ctx.buffer

      case phase do
        :requested ->
          assert SemanticRequests.fetch_requested(requests, ref) ==
                   {:ok, buffer, context, @legend}

        _other ->
          assert SemanticRequests.fetch_requested(requests, ref) == :unknown
      end

      case phase do
        :converting ->
          assert {:ok, ^buffer, @names, 5, settled} = SemanticRequests.converted(requests, ref)
          assert SemanticRequests.converted(settled, ref) == :unknown
          assert SemanticRequests.due(settled, buffer) == :not_due

        _other ->
          assert SemanticRequests.converted(requests, ref) == :unknown
      end
    end
  end

  test "a state is due only until it is requested, and never without a legend", ctx do
    {requests, :none} =
      SemanticRequests.synced(SemanticRequests.new(), context(ctx.buffer, ctx.client, 5), nil)

    assert SemanticRequests.due(requests, ctx.buffer) == :not_due

    {requests, nil} = in_phase(:due, ctx.buffer, ctx.client)
    assert {:ok, _context} = SemanticRequests.due(requests, ctx.buffer)
    requested = SemanticRequests.requested(requests, ctx.buffer, make_ref())
    assert SemanticRequests.due(requested, ctx.buffer) == :not_due

    # A second request for the same state is not recorded.
    assert SemanticRequests.requested(requested, ctx.buffer, make_ref()) == requested
  end

  test "forgetting a buffer cancels a request the client holds", ctx do
    {requests, ref} = in_phase(:requested, ctx.buffer, ctx.client)
    {forgotten, cancel} = SemanticRequests.forget(requests, ctx.buffer)
    assert cancel == {:cancel, ctx.client, ref}
    assert forgotten == SemanticRequests.new()
  end

  test "a client's buffers are the ones whose latest synced state it announced", ctx do
    other_buffer = spawn(fn -> :ok end)
    other_client = spawn(fn -> :ok end)
    {requests, nil} = in_phase(:due, ctx.buffer, ctx.client)

    {requests, :none} =
      SemanticRequests.synced(requests, context(other_buffer, other_client, 1), @legend)

    assert SemanticRequests.buffers_of_client(requests, ctx.client) == [ctx.buffer]
    assert SemanticRequests.buffers_of_client(requests, other_client) == [other_buffer]
  end

  test "the Editor's LSP state reads the production sync table unless given another" do
    assert MingaEditor.State.LSP.new().sync_table == Minga.LSP.SyncServer.registry_table()
    assert %MingaEditor.State.LSP{}.sync_table == Minga.LSP.SyncServer.registry_table()
    assert MingaEditor.State.LSP.new(sync_table: :private_table).sync_table == :private_table
  end
end
