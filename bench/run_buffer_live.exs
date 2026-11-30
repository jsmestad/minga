# Frame time for streamed edits on a real frontend (#4397, #4387).
#
# A appends; D writes two sections of a folded buffer; E does the same and evicts 10,000 rows. Writers flush at 30 Hz each.
# Build the app and the selected renderer from this checkout. Keep the pinned toolchain binaries on PATH when using a private HOME.
# Choose `gui` and a compatible Minga app executable, or `tui` and `priv/minga-renderer-go` from a 160×50 PTY.
#
#     profile=$(mktemp -d)
#     mkdir -p "$profile"/{home,config,data,state,cache,tmp}
#     python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_text("".join(f"run row {n}\n" for n in range(50_000)))' "$profile/run.txt"
#     env HOME="$profile/home" TMPDIR="$profile/tmp" MIX_ENV=test MINGA_GUI_RENDERER="$renderer" \
#       BENCH_XDG_CONFIG_HOME="$profile/config" BENCH_XDG_DATA_HOME="$profile/data" \
#       BENCH_XDG_STATE_HOME="$profile/state" BENCH_XDG_CACHE_HOME="$profile/cache" \
#       mix run --no-start --no-compile bench/run_buffer_live_launch.exs -- "$frontend" "$profile/run.txt" "$profile/result.json" E 3
#
# Repeat with a fresh profile for each case. The launcher disables wrap and waits for a real frame acknowledgement before measuring.
# The older remote command below still runs on an already started editor with the fixture open and wrap disabled. BENCH_SECONDS changes its 10-second duration.
#
#     elixir --sname ctl --cookie mbenchcookie bench/run_buffer_live.exs mbench B
#
# It prints one JSON object. Post results on the issue, not in the tree.
[node_name, scenario] = System.argv()
{:ok, host} = :inet.gethostname()
node = :"#{node_name}@#{host}"
true = Node.connect(node)
script = File.read!(Path.join(__DIR__, "run_buffer_live_remote.exs"))
seconds = String.to_integer(System.get_env("BENCH_SECONDS", "10"))
binding = [scenario: scenario, hz: 30, seconds: seconds, mid: 10_500]
{result, _binding} = :rpc.call(node, Code, :eval_string, [script, binding], 120_000)
IO.puts(:rpc.call(node, JSON, :encode!, [result]))
