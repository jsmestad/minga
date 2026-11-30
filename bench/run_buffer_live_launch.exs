# Starts the real editor in a fresh process for each benchmark case. See run_buffer_live.exs for the launch environment.
["--", frontend, file, output, scenario, seconds] = System.argv()
backend = Map.fetch!(%{"gui" => :gui, "tui" => :tui}, frontend)

for name <- ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"] do
  System.put_env(name, System.fetch_env!("BENCH_" <> name))
end

Minga.SafeMode.put(false)
Application.put_env(:minga, :start_editor, true)
Application.put_env(:minga, :backend, backend)
Application.put_env(:minga, :git_module, Minga.Git.System)
Application.put_env(:propcheck, :counter_examples, output <> ".ctex")
:ok = Minga.CLI.prepare_startup([], {:terminal, Path.dirname(file)})
{:ok, _} = Application.ensure_all_started(:minga)
editor = Process.whereis(MingaEditor)
:ok = MingaEditor.open_file(editor, file)

wait = fn wait, deadline, ready ->
  cond do
    ready.() ->
      :ok

    System.monotonic_time(:millisecond) >= deadline ->
      raise "live frontend or its file not ready"

    true ->
      Process.sleep(20)
      wait.(wait, deadline, ready)
  end
end

wait.(wait, System.monotonic_time(:millisecond) + 8_000, fn ->
  %{workspace: %{buffers: %{active: buffer}}, frontend: %{port_manager: manager}} =
    :sys.get_state(editor)

  is_pid(buffer) and Minga.Buffer.file_path(buffer) == file and
    MingaEditor.Frontend.Manager.ready?(manager)
end)

%{workspace: %{buffers: %{active: buffer}}, frontend: %{port_manager: manager}} =
  :sys.get_state(editor)

:ok = MingaEditor.Frontend.Manager.subscribe(manager)
{:ok, _} = Minga.Buffer.set_option(buffer, :wrap, false)
MingaEditor.render(editor)

receive do
  {:minga_input, {:frame_applied, _generation, _seq}} -> :ok
after
  5_000 -> raise "frontend acknowledged no pre-measurement frame"
end

bench = Path.join(__DIR__, "run_buffer_live_remote.exs")

binding = [
  scenario: scenario,
  hz: 30,
  seconds: String.to_integer(seconds),
  mid: div(Minga.Buffer.line_count(buffer), 5)
]

{result, _} = Code.eval_string(File.read!(bench), binding, file: bench)

if result.frames_acknowledged == 0 or result.writes == 0,
  do: raise("the real frontend did not acknowledge measured writes")

File.write!(output, JSON.encode!(Map.put(result, :frontend, frontend)))
