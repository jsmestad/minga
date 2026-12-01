# Frame time for opening and closing a fold on a real frontend (#4388, criterion 2).
#
# Start the editor as a named node on a fixture, as bench/run_buffer_live.exs describes:
#
#     python3 -c "open('/tmp/fold20k.txt','w').write(''.join(f'line {i}\n' for i in range(20000)))"
#     MINGA_SKIP_NATIVE_LAUNCH_BUILD=1 ERL_FLAGS="-sname mbench -setcookie mbenchcookie" bin/minga-mac /tmp/fold20k.txt
#
# Then, from another shell, once the window is up:
#
#     elixir --sname ctl --cookie mbenchcookie bench/run_fold_live.exs mbench 50 20 60
#
# The arguments are the node, how many folds to close before measuring, how many lines each fold hides, and how
# many toggles to time. Zero folds times the same number of one-character replacements instead, as the unfolded baseline.
# It prints one JSON object. Post results on the issue, not in the tree.
[node_name, folds, hidden, toggles] = System.argv()
{:ok, host} = :inet.gethostname()
node = :"#{node_name}@#{host}"
true = Node.connect(node)
script = File.read!(Path.join(__DIR__, "run_fold_live_remote.exs"))

binding = [
  folds: String.to_integer(folds),
  hidden: String.to_integer(hidden),
  toggles: String.to_integer(toggles)
]

{result, _binding} = :rpc.call(node, Code, :eval_string, [script, binding], 300_000)
IO.puts(:rpc.call(node, JSON, :encode!, [result]))
