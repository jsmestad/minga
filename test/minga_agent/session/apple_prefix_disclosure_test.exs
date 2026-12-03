defmodule MingaAgent.Session.ApplePrefixDisclosureTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Credentials
  alias MingaAgent.Session
  alias MingaAgent.Test.ModelSelectionFixture

  @moduletag :tmp_dir
  @stuck_rule "A rule that is never counted"

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, ".git"))

    File.write!(
      Path.join(root, "AGENTS.md"),
      String.duplicate("Always follow this rule.\n", 3_000)
    )

    env = Map.new(Credentials.known_providers(), &{Credentials.env_var_for(&1), nil})
    credential_opts = [config_dir: dir, oauth_path: Path.join(dir, "oauth.json"), env: env]

    owner = self()

    # Counts one token per four bytes of each candidate, as a stand-in for the Apple tokenizer.
    # A prefix with the stuck rule never answers, like a stuck helper. A count hangs by what it
    # counts, not by when it runs, so a count the Session starts on its own cannot slip past.
    counter = fn texts, candidates, _tools, _reserve ->
      if Enum.any?(texts, &(&1 =~ @stuck_rule)) do
        ref = Process.monitor(owner)
        send(owner, :apple_counter_blocked)

        receive do
          {:DOWN, ^ref, :process, ^owner, _reason} -> {:error, :fixture_finished}
        end
      else
        counts =
          for candidate <- candidates do
            candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
          end

        {:ok, %{counts: counts, context: 4_096}}
      end
    end

    opts = [
      provider: MingaAgent.Providers.Native,
      provider_opts: [
        credential_opts: credential_opts,
        project_root: root,
        apple_counter: counter,
        model_resolver_opts:
          ModelSelectionFixture.resolver_opts()
          |> Keyword.delete(:credential_snapshot)
          |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
      ],
      persist?: false,
      hooks_enabled?: false,
      session_start_hook_enabled?: false,
      recover_interrupted_work?: false
    ]

    session = start_supervised!({Session, opts}, id: make_ref())

    %{session: session, root: root}
  end

  test "selecting Apple with oversized project instructions says they are not sent", %{
    session: session
  } do
    notice =
      "Apple Intelligence (On Device) is not sending the project instruction files: they do not fit its context with room for the conversation. Choose a model with a larger context to use them."

    refute notice in system_messages(session)
    assert :ok = Session.set_model(session, "apple:system")
    assert Enum.count(system_messages(session), &(&1 == notice)) == 1
  end

  test "a stuck count on a changed prefix refuses the prompt before the caller's call timeout", %{
    session: session,
    root: root
  } do
    assert :ok = Session.set_model(session, "apple:system")

    %{prefix_count_wait: count_budget} = :sys.get_state(session)

    # Exhaust the count budget only after selection has finished its own asynchronous count.
    :sys.replace_state(session, &%{&1 | prefix_count_wait: 0})
    File.write!(Path.join(root, "AGENTS.md"), "#{@stuck_rule}.\n")

    trace = :trace.session_create(__MODULE__, self(), [])

    {:error, reason} =
      try do
        task =
          Task.async(fn ->
            receive do
              :prompt -> Session.send_prompt(session, "hi")
            end
          end)

        1 = :trace.function(trace, {GenServer, :call, 3}, true, [:local])
        1 = :trace.process(trace, task.pid, true, [:call])
        caller = task.pid
        send(caller, :prompt)

        assert_receive {:trace, ^caller, :call,
                        {GenServer, :call, [^session, {:send_prompt, "hi"}, call_timeout]}}

        assert is_integer(count_budget) and is_integer(call_timeout) and
                 count_budget < call_timeout

        Task.await(task)
      after
        :trace.session_destroy(trace)
      end

    assert reason =~ "still counting its fixed instructions and tools"
    assert_receive :apple_counter_blocked

    assert Enum.any?(
             system_messages(session),
             &(&1 =~ "Prompt not sent:" and &1 =~ "Your draft is preserved.")
           )
  end

  defp system_messages(session) do
    for {:system, text, _level} <- Session.messages(session), do: text
  end
end
