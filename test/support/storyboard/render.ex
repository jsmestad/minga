defmodule Minga.Test.Storyboard.Render do
  @moduledoc """
  Records what every built storyboard scenario sends to each frontend, so the frontends can draw it (#4036).

  The storyboard factory drives a scenario through the real editor with rendering enabled and a headless frontend that keeps every packet. A packet is the exact payload a real frontend receives as one length-prefixed frame. Replaying a transcript's packets in order through a frontend's production decoder draws the scenario as that frontend would:

  - the Go TUI replays them in `go/tui/internal/ui/storyboard_render_test.go` and writes a text grid with its style runs;
  - the macOS frontend replays them in PreviewHost's storyboard mode and writes a PNG and an export of its measured anatomy parts.

  Every capture runs the real tree-sitter parser (see `Minga.Test.Storyboard.Session`), so frames show the syntax colours a user sees.

  Standard targets cover all themes at every terminal size and one macOS window size. A scenario can add a compact target to exercise a distinct presentation. The editor is told the frontend's capabilities, so each frontend gets the packets it would get in production. Journeys render as frame strips in the default theme at one size per frontend.

  `export!/1` writes the transcripts and a manifest that `design/tools/storyboard/renders.py` reads to diff renders against the baselines and to build the storyboard page. See `docs/design/storyboard.md`, "Renders and baselines".
  """

  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Journeys
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Frontend.Capabilities

  @themes [:catppuccin_frappe, :astrodark, :catppuccin_latte]
  @strip_theme :catppuccin_frappe
  @tui_sizes [{80, 24}, {120, 40}, {150, 38}]
  @strip_tui_size "120x40"
  @standard_macos_size "1440"
  @compact_macos_size "480"
  @compact_macos_scenario "search.buffer.no_results"
  @macos_geometry_path "test/storyboard/macos_geometry.json"
  @external_resource @macos_geometry_path
  @macos_geometry @macos_geometry_path |> File.read!() |> JSON.decode!()

  @typedoc "The frontend a transcript is for."
  @type frontend :: :tui | :macos

  @typedoc """
  One render target: a frontend, a theme and a size.

  `size` names the target in file names: `80x24` for a terminal, the window width in points (`1440`) for macOS. `grid_cols` and `grid_rows` are the editor grid the frontend reports (see `fitted_target/2`). On macOS, `cols` and `rows` match that grid, measured in `test/storyboard/macos_geometry.json`. In the TUI, `cols` and `rows` stay at the physical terminal size used to replay the transcript.
  """
  @type target :: %{
          frontend: frontend(),
          theme: atom(),
          size: String.t(),
          cols: pos_integer(),
          rows: pos_integer(),
          grid_cols: pos_integer(),
          grid_rows: pos_integer(),
          window: {pos_integer(), pos_integer()} | nil,
          chrome_grid: %{optional(String.t()) => chrome_geometry()},
          prompt_fit: {cols :: pos_integer(), rows :: pos_integer()} | nil
        }

  @typep chrome_geometry :: %{
           required(String.t()) => pos_integer() | %{required(String.t()) => pos_integer()}
         }

  @doc "The themes every scenario renders in: the default dark theme, astrodark, and a light theme."
  @spec themes() :: [atom()]
  def themes, do: @themes

  @doc "The terminal sizes every scenario renders at, as `{cols, rows}`."
  @spec tui_sizes() :: [{pos_integer(), pos_integer()}]
  def tui_sizes, do: @tui_sizes

  @doc "The standard render targets for every scenario."
  @spec targets() :: [target()]
  def targets do
    for theme <- @themes, target <- standard_sizes(), do: %{target | theme: theme}
  end

  @doc "The standard targets and any extra targets that exercise a distinct layout in this scenario."
  @spec targets(String.t()) :: [target()]
  def targets(id), do: targets() ++ extra_targets(id)

  @doc "The targets a journey strip renders at: the default theme, one size per frontend."
  @spec strip_targets() :: [target()]
  def strip_targets do
    for target <- standard_sizes(),
        target.size in [@strip_tui_size, @standard_macos_size],
        do: target
  end

  @doc "The capabilities each frontend reports in its ready handshake, matching `EncodeReady` in Go and `encodeReady` in Swift."
  @spec capabilities(frontend()) :: Capabilities.t()
  def capabilities(:tui) do
    %Capabilities{
      frontend_type: :tui,
      color_depth: :rgb,
      unicode_width: :unicode_15,
      image_support: :none,
      float_support: :emulated,
      text_rendering: :monospace,
      semantic_ui: true
    }
  end

  def capabilities(:macos) do
    %Capabilities{
      frontend_type: :native_gui,
      color_depth: :rgb,
      unicode_width: :unicode_15,
      image_support: :native,
      float_support: :native,
      text_rendering: :proportional,
      semantic_ui: true
    }
  end

  @doc """
  Drives a session to the scenario for one target, with every packet recorded.

  `keys` are key paths pressed after the scenario is reached; journey strips use them to walk their steps. The caller stops the session.
  """
  @spec drive(String.t() | Entry.t(), target(), [String.t()], String.t() | nil) :: Session.t()
  def drive(id_or_entry, target, keys \\ [], name \\ nil) do
    drive_target(id_or_entry, target, keys, name, record_packets: true)
  end

  @doc "Drives a TUI text-grid check without retaining intermediate frames or typing the fixture draft."
  @spec drive_grid(String.t(), target(), (Session.t(), String.t() -> Session.t())) :: Session.t()
  def drive_grid(id, target, press_reach) do
    drive_target(id, target, [], nil,
      record_packets: false,
      paste_draft?: true,
      press_reach: press_reach
    )
  end

  @spec drive_target(String.t() | Entry.t(), target(), [String.t()], String.t() | nil, keyword()) ::
          Session.t()
  defp drive_target(id_or_entry, target, keys, name, opts) do
    name = name || scenario_id(id_or_entry)

    start_opts =
      [
        root: project_root(name, target),
        rendering: :enabled,
        theme: target.theme,
        capabilities: capabilities(target.frontend),
        width: target.grid_cols,
        height: target.grid_rows
      ] ++ opts

    session = Registry.drive(id_or_entry, start_opts)

    keys
    |> Enum.reduce(session, &Session.press(&2, &1))
    |> Session.await_frame()
    |> fit_tui_grid(target)
  end

  @spec fit_tui_grid(Session.t(), target()) :: Session.t()
  defp fit_tui_grid(session, %{frontend: :tui} = target) do
    fitted = fitted_target(target, Session.model(session))
    Session.resize(session, fitted.grid_cols, fitted.grid_rows)
  end

  defp fit_tui_grid(session, _target), do: session

  @doc """
  The project directory a capture runs in: the same on every machine, because the chrome shows its path.

  It is unique per capture name, frontend and size, so concurrent captures never share it; the themes of one size run one after another.
  """
  @spec project_root(String.t(), target()) :: Path.t()
  def project_root(name, target),
    do: Path.join(["/tmp/minga-storyboard", "#{target.frontend}-#{target.size}", name])

  @doc "The transcript for one capture, as JSON-ready data."
  @spec transcript(String.t(), target(), [binary()]) :: map()
  def transcript(name, target, packets) do
    %{
      "version" => 1,
      "scenario" => name,
      "frontend" => Atom.to_string(target.frontend),
      "theme" => Atom.to_string(target.theme),
      "size" => target.size,
      "cols" => target.cols,
      "rows" => target.rows,
      "grid_rows" => target.grid_rows,
      "prompt" => prompt_fit_json(target.prompt_fit),
      "window" => window(target.window),
      "digest" => digest(packets),
      "packets" => Enum.map(packets, &Base.encode64/1)
    }
  end

  @doc """
  A digest of what the packets draw, the same on every run and machine.

  Frame sequence numbers, the recovery generation and the echoed input sequence count up per run, so the digest zeroes them in the begin and commit commands that open and close each frame. CI compares the macOS digests with the ones recorded at promotion to decide whether macOS must draw again.
  """
  @spec digest([binary()]) :: String.t()
  def digest(packets) do
    packets
    |> Enum.map(&normalize_frame_header/1)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @begin_frame Minga.Protocol.Opcodes.begin_frame()
  @commit_frame Minga.Protocol.Opcodes.commit_frame()

  @spec normalize_frame_header(binary()) :: binary()
  defp normalize_frame_header(<<@begin_frame, _ids::binary-size(12), rest::binary>>) do
    body_size = byte_size(rest) - 9

    case rest do
      <<body::binary-size(^body_size), @commit_frame, _seqs::binary-size(8)>>
      when body_size >= 0 ->
        <<@begin_frame, 0::96, body::binary, @commit_frame, 0::64>>

      _unframed ->
        <<@begin_frame, 0::96, rest::binary>>
    end
  end

  defp normalize_frame_header(packet), do: packet

  @doc "The transcript file name for a target: `<frontend>-<theme>-<size>.json`."
  @spec file_name(target()) :: String.t()
  def file_name(target), do: "#{target.frontend}-#{target.theme}-#{target.size}.json"

  @doc """
  Writes every transcript and the manifest under `dir`.

  Layout: `dir/manifest.json`, and `dir/transcripts/<name>/<frontend>-<theme>-<size>.json`, where `name` is a scenario id or a journey frame (`journey.<slug>.<step>`). Pending scenarios appear in the manifest with the ticket they wait on and have no transcripts.
  """
  @spec export!(Path.t()) :: :ok
  def export!(dir) do
    Enum.each(exported_scenarios(), &export_scenario!(dir, &1, targets(&1.id)))
    export_journeys!(dir)
  end

  @doc "The designed editor scenes and frontend replays the export renders."
  @spec exported_scenarios() :: [Entry.t()]
  def exported_scenarios do
    Enum.filter(Registry.entries(), fn entry ->
      designed?(entry.id) and (Entry.built?(entry) or match?({:frontend, _}, entry.status))
    end)
  end

  @doc "Writes one scenario's transcripts for the given targets under `dir/transcripts/<id>/`."
  @spec export_scenario!(Path.t(), Entry.t(), [target()]) :: :ok
  def export_scenario!(dir, %Entry{} = entry, targets) do
    transcripts = Path.join(dir, "transcripts")

    source =
      case entry.status do
        {:frontend, source} -> source
        :built -> entry
      end

    Enum.each(targets, &capture!(transcripts, entry.id, source, [], &1))
  end

  @doc "Writes the journey strips' transcripts and the manifest under `dir`."
  @spec export_journeys!(Path.t()) :: :ok
  def export_journeys!(dir) do
    transcripts = Path.join(dir, "transcripts")
    File.mkdir_p!(transcripts)
    journeys = Enum.map(Journeys.all(), &export_journey!(transcripts, &1))
    write_json!(Path.join(dir, "manifest.json"), manifest(journeys))
  end

  @spec capture!(Path.t(), String.t(), String.t() | Entry.t(), [String.t()], target()) :: :ok
  defp capture!(transcripts, name, scenario, keys, target) do
    session = drive(scenario, target, keys, name)

    try do
      export_capture!(transcripts, name, session, target)
    after
      Session.stop(session)
    end
  end

  @doc "Writes a session's packets after relaying the frontend's actual grid fit. The caller owns the session."
  @spec export_capture!(Path.t(), String.t(), Session.t(), target()) :: :ok
  def export_capture!(transcripts, name, session, target) do
    target = fitted_target(target, Session.model(session))

    session =
      session
      |> Session.resize(target.grid_cols, target.grid_rows)
      |> relay_prompt_fit(target.prompt_fit)

    packets = session |> Session.packets() |> Enum.map(&pin_session_start/1)
    path = Path.join([transcripts, name, file_name(target)])
    File.mkdir_p!(Path.dirname(path))
    write_json!(path, transcript(name, target, packets))
  end

  # The grid a frontend reports depends on the chrome around the editor (ADR-0001): on macOS the file tree and
  # Git status are a native sidebar beside the editor. Drawers and the minibuffer are native views below it,
  # so the grid shrinks while they are open. The Diagnostics split uses the same initial height as Tasks.
  # Output uses the same native below-editor band as the other drawers.
  # The native project home's grid can differ from an editor window's.
  # Minibuffer height also depends on the offered choices and whether it shows an overflow count.
  # A target's `chrome_grid` maps the grid-changing chrome open at the reached frame, joined with "+", to the grid the
  # frontend reports then. The capture does what that report does in production: it resizes the editor to that grid.
  @grid_chrome [
    :empty_state,
    :file_tree,
    :git_status,
    :tasks_drawer,
    :diagnostics_drawer,
    :quickfix_drawer,
    :output_drawer,
    :minibuffer,
    :agent_chat,
    :subagent_peek,
    :edit_timeline,
    :task_review
  ]

  @native_chrome [
    :file_tree,
    :git_status,
    :tasks_drawer,
    :diagnostics_drawer,
    :quickfix_drawer,
    :switcher_drawer,
    :output_drawer,
    :minibuffer,
    :agent_chat,
    :edit_timeline,
    :task_review,
    :result_list
  ]

  # The capture relays the native composer's measured fit after the window grid.
  @spec relay_prompt_fit(Session.t(), {pos_integer(), pos_integer()} | nil) :: Session.t()
  defp relay_prompt_fit(session, {cols, rows}), do: Session.fit_prompt(session, cols, rows)
  defp relay_prompt_fit(session, nil), do: session

  @doc """
  The target with the editor grid its frontend reports for the chrome open in `model`.

  The Go frontend fits the grid beside its left pane and uses the full terminal height. On macOS, native chrome around the editor requires a measured entry in `test/storyboard/macos_geometry.json`.
  """
  @spec fitted_target(target(), Model.t()) :: target()
  def fitted_target(%{frontend: :tui, cols: cols, rows: rows} = target, %Model{ui: ui}) do
    %{
      target
      | grid_cols: cols - tui_left_cols(ui, cols),
        grid_rows: rows
    }
  end

  def fitted_target(%{frontend: :macos, chrome_grid: chrome_grid} = target, %Model{} = model) do
    open = Enum.filter(@grid_chrome, &Model.open?(model, &1))

    open =
      if Model.open?(model, :picker) and model.ui.picker.presentation == :switcher,
        do: [:switcher_drawer | open],
        else: open

    open =
      if Enum.any?(Model.modeline_segments(model), fn
           %{id: :filename, text: name} -> name in ["*file-list* [RO]", "*quickfix* [RO]"]
           _other -> false
         end),
         do: [:result_list | open],
         else: open

    key = Enum.map_join(open, "+", &macos_chrome_key(&1, model))

    case Map.fetch(chrome_grid, key) do
      {:ok, grid} ->
        apply_grid(target, grid)

      :error ->
        if Enum.any?(open, &(&1 in @native_chrome)) do
          raise ArgumentError,
                "macos at #{target.size} shows #{key} beside or below the editor, but its chrome_grid has no " <>
                  "#{inspect(key)} entry; add the grid that frontend reports to test/storyboard/macos_geometry.json"
        end

        target
    end
  end

  @spec macos_chrome_key(atom(), Model.t()) :: String.t()
  defp macos_chrome_key(:minibuffer, %Model{ui: %{minibuffer: %{mode: :review_confirm}}}),
    do: "review_confirm"

  defp macos_chrome_key(:minibuffer, %Model{ui: %{minibuffer: minibuffer}}) do
    count = length(minibuffer.candidates)
    overflow = if minibuffer.total_candidates > count, do: ":overflow", else: ""
    "minibuffer:#{count}#{overflow}"
  end

  defp macos_chrome_key(surface, _model), do: Atom.to_string(surface)

  # Match Go's leftChromeWidth: the file tree includes its border; other sidebars add a separator.
  @spec tui_left_cols(term(), pos_integer()) :: non_neg_integer()
  defp tui_left_cols(%{file_tree: %{status: status, tree_width: width}}, cols)
       when status != :hidden and width > 0 and cols >= 50,
       do: min(width, cols - 1)

  defp tui_left_cols(%{sidebars: %{sidebars: sidebars}}, cols) when cols >= 60 do
    # The semantic model and wire encoder both order sidebars by priority.
    case Enum.find(sidebars, & &1.visible?) do
      %{preferred_width: width} -> min(max(width, 18), max(div(cols, 4), 18)) + 1
      nil -> 0
    end
  end

  defp tui_left_cols(_ui, _cols), do: 0

  # A conversation opens with "Session started · HH:MM:SS UTC", the wall clock of
  # this run. A frame must be the same on every run, so a capture shows one fixed
  # time. It has the same length, so every length in the packet stays true.
  @session_start ~r/(Session started · )\d\d:\d\d:\d\d( UTC)/

  @spec pin_session_start(binary()) :: binary()
  defp pin_session_start(packet),
    do: Regex.replace(@session_start, packet, "\\g{1}09:41:00\\g{2}")

  @spec apply_grid(target(), chrome_geometry()) :: target()
  defp apply_grid(target, %{"rows" => rows} = grid) do
    cols = Map.get(grid, "cols", target.cols)

    %{
      target
      | cols: cols,
        rows: rows,
        grid_cols: cols,
        grid_rows: rows,
        prompt_fit: prompt_fit(grid)
    }
  end

  @spec prompt_fit(chrome_geometry()) :: {pos_integer(), pos_integer()} | nil
  defp prompt_fit(%{"prompt" => %{"cols" => cols, "rows" => rows}}), do: {cols, rows}
  defp prompt_fit(_grid), do: nil

  @spec prompt_fit_json({pos_integer(), pos_integer()} | nil) :: map() | nil
  defp prompt_fit_json({cols, rows}), do: %{"cols" => cols, "rows" => rows}
  defp prompt_fit_json(nil), do: nil

  # A strip frame is drawn by driving a fresh session to the journey's start and replaying the steps up to it.
  @spec export_journey!(Path.t(), Journeys.t()) :: map()
  defp export_journey!(transcripts, journey) do
    slug = slug(journey.name)
    {outcome, frames} = journey_outcome(Journeys.run(journey))
    entry = Journeys.start_entry(journey)

    strip =
      frames
      |> Enum.with_index()
      |> Enum.map(fn {frame, index} ->
        name = "journey.#{slug}.#{index}"
        keys = journey.steps |> Enum.take(index) |> Enum.map(&(&1.press || &1.key))

        for target <- strip_targets(),
            do: capture!(transcripts, name, entry, keys, target)

        %{"name" => name, "scenario" => frame.scenario, "keys" => frame.keys}
      end)

    Map.merge(%{"name" => journey.name, "slug" => slug, "frames" => strip}, outcome)
  end

  @spec journey_outcome(Journeys.outcome()) :: {map(), [Journeys.frame()]}
  defp journey_outcome({:ok, frames}), do: {%{"outcome" => "complete"}, frames}

  defp journey_outcome({:pending, scenario, issue, frames}),
    do: {%{"outcome" => "pending", "pending_scenario" => scenario, "issue" => issue}, frames}

  defp journey_outcome({:error, message, _frames}),
    do: raise(ArgumentError, "a journey failed while rendering its strip: #{message}")

  @spec manifest([map()]) :: map()
  defp manifest(journeys) do
    %{
      "version" => 1,
      "themes" => Enum.map(@themes, &Atom.to_string/1),
      "strip_theme" => Atom.to_string(@strip_theme),
      "targets" => Enum.map(standard_sizes(), &target_json/1),
      "scenarios" => Enum.map(Inventory.designed_ids(), &scenario_json/1),
      "journeys" => journeys
    }
  end

  @spec scenario_json(String.t()) :: map()
  defp scenario_json(id) do
    scenario = Inventory.fetch!(id)

    status =
      case Registry.fetch(id) do
        {:ok, %Entry{status: :built}} -> %{"status" => "built"}
        {:ok, %Entry{status: {:frontend, _}}} -> %{"status" => "built"}
        {:ok, %Entry{status: {:pending, issue, reason}}} -> pending(issue, reason)
        :error -> pending(nil, "no registry entry")
      end

    Map.merge(status, %{
      "id" => id,
      "journey" => scenario["journey"],
      "title" => scenario["title"],
      "frontends" => Map.get(scenario, "frontends", ["macos", "tui"]),
      "extra_targets" =>
        Enum.map(extra_targets(id), fn target ->
          Map.put(target_json(target), "theme", Atom.to_string(target.theme))
        end),
      "platform_only_reason" => scenario["platform_only_reason"],
      "boards" => Map.get(scenario, "boards", %{})
    })
  end

  @spec pending(pos_integer() | nil, String.t()) :: map()
  defp pending(issue, reason), do: %{"status" => "pending", "issue" => issue, "reason" => reason}

  @spec designed?(String.t()) :: boolean()
  defp designed?(id), do: id in Inventory.designed_ids()

  @spec extra_targets(String.t()) :: [target()]
  defp extra_targets(@compact_macos_scenario), do: [macos_target(@compact_macos_size)]

  defp extra_targets(id)
       when id in [
              "minga.review.buffer",
              "minga.review.diff_inline",
              "minga.review.keep_all.confirm",
              "minga.review.all_decided",
              "minga.review.empty",
              "minga.reject_all.confirm"
            ],
       do: [macos_target(@compact_macos_size)]

  defp extra_targets(_id), do: []

  @spec standard_sizes() :: [target()]
  defp standard_sizes do
    tui =
      for {cols, rows} <- @tui_sizes do
        %{
          frontend: :tui,
          theme: @strip_theme,
          size: "#{cols}x#{rows}",
          cols: cols,
          rows: rows,
          grid_cols: cols,
          grid_rows: rows,
          window: nil,
          chrome_grid: %{},
          prompt_fit: nil
        }
      end

    tui ++ [macos_target(@standard_macos_size)]
  end

  @spec macos_target(String.t()) :: target()
  defp macos_target(size) do
    %{"width" => width, "height" => height, "cols" => cols, "rows" => rows} =
      window = Enum.find(@macos_geometry["windows"], &(Integer.to_string(&1["width"]) == size))

    %{
      frontend: :macos,
      theme: @strip_theme,
      size: size,
      cols: cols,
      rows: rows,
      grid_cols: cols,
      grid_rows: rows,
      window: {width, height},
      chrome_grid: Map.get(window, "chrome_grid", %{}),
      prompt_fit: nil
    }
  end

  @spec target_json(target()) :: map()
  defp target_json(target) do
    %{
      "frontend" => Atom.to_string(target.frontend),
      "size" => target.size,
      "cols" => target.cols,
      "rows" => target.rows,
      "window" => window(target.window)
    }
  end

  @spec window({pos_integer(), pos_integer()} | nil) :: map() | nil
  defp window(nil), do: nil
  defp window({width, height}), do: %{"width" => width, "height" => height}

  @spec scenario_id(String.t() | Entry.t()) :: String.t()
  defp scenario_id(%Entry{id: id}), do: id
  defp scenario_id(id) when is_binary(id), do: id

  @spec slug(String.t()) :: String.t()
  defp slug(name) do
    name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_") |> String.trim("_")
  end

  @spec write_json!(Path.t(), map()) :: :ok
  defp write_json!(path, data), do: File.write!(path, JSON.encode!(data) <> "\n")
end
