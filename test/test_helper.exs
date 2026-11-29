Hammox.defmock(Minga.Clipboard.Mock, for: Minga.Clipboard.Behaviour)
Application.put_env(:minga, :clipboard_module, Minga.Clipboard.Mock)

# Initialize the Git.Stub ETS table for in-memory git responses.
Minga.Git.Stub.ensure_table()
Minga.Test.ProjectSearchStub.ensure_table()

# Initialize the Tool.Installer.Stub ETS table so Tool.Manager doesn't
# crash if it spawns an install task before any test calls Stub.reset().
Minga.Tool.Installer.Stub.ensure_table()

# Suppress "warning: templates not found in ~/.git_template" noise from
# git init calls in tests. An empty string tells git to skip templates.
System.put_env("GIT_TEMPLATE_DIR", "")

# Suppress "hint: Using 'master' as the name for the initial branch" noise
# from git init calls. Uses the same env-var mechanism as GIT_TEMPLATE_DIR
# so all tests that call `git init` inherit the setting automatically.
System.put_env("GIT_CONFIG_COUNT", "1")
System.put_env("GIT_CONFIG_KEY_0", "init.defaultBranch")
System.put_env("GIT_CONFIG_VALUE_0", "main")

# Keep direct test invocations hermetic if config/test.exs was not loaded first.
unless System.get_env("XDG_CONFIG_HOME") do
  Config.Reader.read!(Path.expand("../config/test.exs", __DIR__))
end

# Swift protocol coverage runs through the dedicated `mix swift.harness` job.
# Ordinary ExUnit starts should never build GUI artifacts as a side effect.
# A binary older than its Swift sources is excluded too: it would fail on
# decode drift, not on a real regression.
harness_path = Path.join(:code.priv_dir(:minga), "minga-test-harness")

swift_exclude =
  case Mix.Tasks.Swift.Harness.status(harness_path) do
    :ready ->
      []

    :missing ->
      [:swift_harness]

    :stale ->
      IO.puts(
        "Skipping :swift_harness tests: #{harness_path} is older than its Swift sources. Run `mix swift.harness` to rebuild."
      )

      [:swift_harness]
  end

# The parser fault corpus runs the real tree-sitter parser, which `mix native.build.support` builds into priv/.
# Outside CI a missing binary skips the corpus with a notice. In CI it must run, so the module fails instead.
parser_path = Path.join(:code.priv_dir(:minga), "minga-parser")

parser_exclude =
  cond do
    File.exists?(parser_path) ->
      []

    System.get_env("CI") ->
      []

    true ->
      IO.puts(
        "Skipping :parser_binary tests: #{parser_path} is missing. Run `mix native.build.support`."
      )

      [:parser_binary]
  end

# The fault corpus builds hostile grammar libraries with the system C compiler.
c_compiler_exclude =
  if System.find_executable("cc") do
    []
  else
    IO.puts("Skipping :c_compiler tests: no `cc` on PATH to build the hostile grammar libraries.")
    [:c_compiler]
  end

# The packaged native IPC helper exists only after the macOS Xcode app build.
macos_ipc_exclude = if System.get_env("MINGA_IPC_HELPER"), do: [], else: [:macos_ipc_helper]

# The Apple Intelligence helper counts with the on-device model, which needs Apple
# silicon, macOS 27, and a ready model. Opt in with MINGA_APPLE_INFERENCE=1 after
# `mix native.build.apple --require`.
apple_inference_exclude =
  if System.get_env("MINGA_APPLE_INFERENCE") == "1", do: [], else: [:apple_inference]

# `:overlay_clone` tests clone with the real minga-clone-tree helper, which needs
# macOS and an APFS temporary directory. Linux reflink support depends on the
# file system.
overlay_clone_exclude =
  if match?({:unix, :darwin}, :os.type()), do: [], else: [:overlay_clone]

# `:distributed` tests boot a real peer node (Erlang distribution / epmd) and
# are excluded by default. Run them with `mix test --include distributed`.
# `:perf` tests drive timing-sensitive render-path benchmarks and print
# percentile reports. They are excluded by default and run on demand with
# `mix test --include perf`.
ExUnit.start(
  capture_log: true,
  # A receive deadline only detects a failed test. A passing test returns as soon as its message arrives, so a
  # long deadline costs nothing, and a short one fails a correct test on a busy machine.
  assert_receive_timeout: 30_000,
  exclude:
    [:pi, :distributed, :perf] ++
      swift_exclude ++
      macos_ipc_exclude ++
      apple_inference_exclude ++
      overlay_clone_exclude ++ parser_exclude ++ c_compiler_exclude
)

# A test that leaves `:standard_error` unregistered makes a later write by Mix kill the VM with no test result (#4289).
# Fail the run readably at the end of the suite instead.
Minga.Test.ConsoleGuard.install()

# A test that opens a sidebar in the table every hand-built editor state shares takes the keys of later tests (#4271).
# Fail the run readably at the end of the suite instead.
Minga.Test.SharedSidebarGuard.install()

# A quit command calls System.stop/1 through :shutdown_fn. A test that presses a quit key (the storyboard explorer's
# way-out check presses q up to three times, which reaches SPC q q from the leader) would stop the VM, and ExUnit then
# reports the run as finished with the remaining tests silently missing. Tests that check quitting install their own.
Application.put_env(:minga, :shutdown_fn, fn _status -> :ok end)

# Every storyboard session runs the real tree-sitter parser (#4036). Its Port is an OS process, so it starts here,
# once, before any async test can spawn one concurrently; sessions only register their buffers with it.
{:ok, _storyboard_parser} =
  Supervisor.start_link([Minga.Test.Storyboard.Session.shared_parser_child_spec()],
    strategy: :one_for_one
  )

# Disable clipboard sync during tests to avoid race conditions from
# parallel tests sharing the system clipboard. Tests that specifically
# test clipboard behavior set clipboard: :unnamedplus in their setup.
Minga.Config.Options.set(:clipboard, :none)

# Disable auto-save globally in tests to avoid background disk writes from
# unrelated file-buffer tests. Auto-save tests opt in per buffer.
Minga.Config.Options.set(:auto_save_delay_ms, 0)

# Disable agent alerts for editors that read the global options. A test of the alert gives its editor its own options.
Minga.Config.Options.set(:agent_notifications, false)

# Keep test fixture paths out of persisted project history.
Minga.Config.Options.set(:persist_known_projects, false)
Minga.Config.Options.set(:persist_recent_files, false)

# Tests that create editors directly should pass `editing_model:` to
# `MingaEditor.start_link/1` instead of mutating global config.
