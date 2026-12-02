defmodule MingaEditor.Frontend.ProtocolSchemaTest do
  @moduledoc """
  Validates that the canonical protocol schema covers every generated opcode category.
  """

  use ExUnit.Case, async: true

  @schema_path Path.join([File.cwd!(), "docs", "protocol_schema.toml"])

  setup_all do
    {:ok, schema} = @schema_path |> File.read!() |> Toml.decode()
    %{schema: schema}
  end

  test "every opcode entry has a name, value, category, and direction", %{schema: schema} do
    for entry <- schema["opcodes"] do
      assert is_binary(entry["name"])
      assert is_integer(entry["value"])
      assert is_binary(entry["category"])

      assert entry["direction"] in [
               "frontend_to_beam",
               "beam_to_frontend",
               "beam_to_parser",
               "parser_to_beam"
             ]
    end
  end

  test "every beam_to_frontend opcode declares a valid framing", %{schema: schema} do
    # Framing is what lets a frontend size each command and advance through a
    # batch. A missing or invalid framing is the bug class that blanked the Go
    # renderer (gui_indent_guides was sized by guesswork), so the schema must
    # classify every command the BEAM can send to a frontend.
    valid? = fn
      framing when framing in ["len16", "len32", "sectioned", "sectioned32", "custom"] -> true
      "fixed:" <> n -> match?({_int, ""}, Integer.parse(n))
      _other -> false
    end

    for entry <- schema["opcodes"], entry["direction"] == "beam_to_frontend" do
      assert valid?.(entry["framing"]),
             "opcode #{entry["name"]} has missing/invalid framing: #{inspect(entry["framing"])}"
    end
  end

  test "input opcodes match schema", %{schema: schema} do
    assert_opcodes(schema, "input",
      key_press: 0x01,
      resize: 0x02,
      ready: 0x03,
      mouse_event: 0x04,
      capabilities_updated: 0x05,
      paste_event: 0x06,
      gui_action: 0x07,
      request_keyframe: 0x08,
      scroll_batch: 0x09,
      frame_applied: 0x0A,
      frame_rejected: 0x0B,
      window_ref_miss: 0x0C,
      application_quit_request: 0x0D,
      application_quit_decision: 0x0E,
      operation_native_result: 0x0F,
      horizontal_pan: 0x12,
      input_barrier: 0x5E,
      frontend_foreground: 0x13,
      native_presentation_observation: 0x1D,
      editor_text_event: 0x1E,
      text_presentation_state: 0x1F,
      log_message: 0x60,
      terminal_report: 0x62
    )
  end

  test "render opcodes match schema (cell-paradigm opcodes retired in v2)", %{schema: schema} do
    # begin_frame/commit_frame (#2219) reuse the freed draw_text (0x10) and
    # set_cursor (0x11) cell-paradigm slots under protocol_version 3. batch_end (0x13)
    # was retired in child B; its input-correlation u32 moved onto commit_frame.
    assert_opcodes(schema, "render",
      begin_frame: 0x10,
      commit_frame: 0x11,
      renderer_shutdown: 0x14,
      set_cursor_shape: 0x15,
      set_title: 0x16,
      set_window_bg: 0x17,
      protocol_error: 0x18,
      set_link_cursor: 0x19,
      application_quit_response: 0x1A,
      presentation_target: 0x1B,
      presentation_operation: 0x1C,
      agent_desktop_notification: 0x61
    )
  end

  test "config opcodes match schema", %{schema: schema} do
    assert_opcodes(schema, "config", set_font: 0x50, set_font_fallback: 0x51, register_font: 0x52)
  end

  test "parser command opcodes match schema", %{schema: schema} do
    assert_opcodes(schema, "parser_commands",
      set_language: 0x20,
      parse_buffer: 0x21,
      set_highlight_query: 0x22,
      load_grammar: 0x23,
      set_injection_query: 0x24,
      query_language_at: 0x25,
      edit_buffer: 0x26,
      measure_text: 0x27,
      set_fold_query: 0x28,
      set_indent_query: 0x29,
      request_indent: 0x2A,
      set_textobject_query: 0x2B,
      request_textobject: 0x2C,
      close_buffer: 0x2D,
      request_match_item: 0x2E,
      request_structural_nav: 0x2F,
      set_tags_query: 0x40,
      request_textobject_target: 0x42,
      request_document_symbols: 0x43,
      set_budget: 0x44,
      prepare_language: 0x46
    )
  end

  test "parser response opcodes match schema", %{schema: schema} do
    assert_opcodes(schema, "parser_responses",
      highlight_names: 0x31,
      grammar_loaded: 0x32,
      language_at_response: 0x33,
      injection_ranges: 0x34,
      text_width: 0x35,
      fold_ranges: 0x36,
      indent_result: 0x37,
      textobject_result: 0x38,
      textobject_target_result: 0x39,
      conceal_spans: 0x3A,
      request_reparse: 0x3B,
      match_item_result: 0x3C,
      node_info: 0x3D,
      document_symbols_result: 0x3E,
      parse_complete: 0x3F,
      highlight_line_spans: 0x41,
      budget_exceeded: 0x45
    )
  end

  test "GUI chrome opcodes match schema", %{schema: schema} do
    assert_opcodes(schema, "gui_chrome",
      gui_tab_bar: 0x71,
      gui_which_key: 0x72,
      gui_completion: 0x73,
      gui_theme: 0x74,
      gui_status_bar: 0x76,
      gui_picker: 0x77,
      gui_agent_chat: 0x78,
      gui_gutter_sep: 0x79,
      gui_cursorline: 0x7A,
      gui_gutter: 0x7B,
      gui_bottom_panel: 0x7C,
      gui_picker_preview: 0x7D,
      gui_minibuffer: 0x7F,
      clipboard_write: 0x90,
      gui_indent_guides: 0x91,
      gui_line_spacing: 0x92,
      gui_file_tree: 0x93,
      gui_file_tree_selection: 0x94,
      gui_cursor_animation: 0x95,
      gui_focus_owner: 0xAA,
      gui_agent_help: 0xAB
    )
  end

  test "GUI semantic opcodes match schema", %{schema: schema} do
    assert_opcodes(schema, "gui_semantic",
      gui_window_content: 0x80,
      gui_hover_popup: 0x81,
      gui_signature_help: 0x82,
      gui_float_popup: 0x83,
      gui_split_separators: 0x84,
      gui_git_status: 0x85,
      gui_agent_transcript: 0x86,
      gui_request: 0x87,
      gui_hover_action: 0x96,
      gui_config_state: 0x97,
      gui_workspaces: 0x98,
      gui_notifications: 0x99,
      gui_observatory: 0x9A,
      gui_edit_timeline: 0x9B,
      gui_extension_overlay: 0x9C,
      gui_extension_panel: 0x9D,
      gui_search_state: 0x9E,
      gui_sidebars: 0x9F,
      gui_window_overlay_delta: 0xA0,
      gui_window_viewport_delta: 0xA1,
      gui_window_rows_delta: 0xA2,
      gui_extension_runtime: 0xA3,
      gui_surface_layout: 0xA4,
      gui_empty_state: 0xA5,
      gui_completion_selection: 0xA6,
      gui_picker_selection: 0xA7,
      gui_text_presentation: 0xA8,
      gui_resident_semantics: 0xA9,
      gui_tasks_drawer: 0xAC,
      gui_menu_bar: 0xAD,
      gui_agent_queue: 0xAE,
      gui_subagent_peek: 0xAF,
      gui_subagent_peek_transcript: 0xB0,
      gui_act_menu: 0xB1,
      gui_file_location_action: 0xB2,
      gui_diagnostics_drawer: 0xB3
    )
  end

  test "GUI action sub-opcodes match schema", %{schema: schema} do
    assert_gui_actions(schema,
      select_tab: 0x01,
      close_tab: 0x02,
      toggle_panel: 0x07,
      new_tab: 0x08,
      panel_dismiss: 0x0A,
      panel_resize: 0x0B,
      open_file: 0x0C,
      file_tree_collapse_all: 0x0F,
      file_tree_refresh: 0x10,
      agent_tool_toggle: 0x15,
      execute_command: 0x16,
      git_stage_file: 0x18,
      git_unstage_file: 0x19,
      git_discard_file: 0x1A,
      git_stage_all: 0x1B,
      git_unstage_all: 0x1C,
      git_commit: 0x1D,
      git_open_file: 0x1E,
      workspace_rename: 0x1F,
      workspace_set_icon: 0x20,
      workspace_close: 0x21,
      space_leader_chord: 0x22,
      space_leader_retract: 0x23,
      find_pasteboard_search: 0x24,
      file_tree_edit_confirm: 0x2D,
      file_tree_edit_cancel: 0x2E,
      scroll_to_line: 0x2F,
      system_will_sleep: 0x34,
      system_did_wake: 0x35,
      cmd_copy: 0x36,
      cmd_cut: 0x37,
      git_push: 0x38,
      git_pull: 0x39,
      git_fetch: 0x3A,
      git_commit_amend: 0x3B,
      git_pull_and_retry: 0x3C,
      tab_copy_path: 0x3E,
      hover_open_action: 0x3F,
      file_tree_drop: 0x40,
      fold_toggle_at_line: 0x41,
      git_open_diff: 0x42,
      config_update: 0x43,
      config_query: 0x44,
      notification_dismiss: 0x45,
      notification_action: 0x46,
      power_thermal_state: 0x47,
      tab_reorder: 0x48,
      tab_pin: 0x49,
      tab_unpin: 0x4A,
      tab_move_left: 0x4B,
      tab_move_right: 0x4C,
      observatory_inspect: 0x4D,
      font_size_adjust: 0x4E,
      extension_panel_action: 0x50,
      search_query: 0x51,
      search_next: 0x52,
      search_prev: 0x53,
      search_replace: 0x54,
      search_replace_all: 0x55,
      search_dismiss: 0x56,
      sidebar_action: 0x57,
      extension_action: 0x58,
      float_popup_dismiss: 0x59,
      system_will_unmount: 0x5A,
      empty_state_activate: 0x5B,
      chat_scrolled_away_from_bottom: 0x5C,
      chat_returned_to_bottom: 0x5D,
      picker_query_changed: 0x5F,
      picker_item_activate: 0x60,
      search_focus: 0x62,
      file_dialog_result: 0x63,
      focus_window: 0x64,
      semantic_item_activate: 0x65,
      agent_prompt_fit: 0x66,
      agent_prompt_scroll: 0x67,
      agent_tool_approval: 0x68,
      scroll_to_visual_rank: 0x69,
      agent_read_retained_output: 0x6A,
      agent_composer_submit: 0x6B,
      agent_open_question: 0x6C,
      agent_stop_turn: 0x6D,
      agent_composer_queue: 0x6E,
      agent_start_remedy: 0x6F,
      picker_fit: 0x70,
      tasks_drawer_action: 0x71,
      agent_notification_open: 0x72,
      which_key_press: 0x73,
      which_key_back: 0x74,
      agent_continue_turn: 0x75,
      agent_queue_action: 0x76,
      subagent_peek_action: 0x77,
      act_menu_action: 0x78,
      review_ribbon_act: 0x79,
      act_menu_target: 0x7A,
      diagnostics_drawer_action: 0x7B
    )
  end

  test "retired GUI opcode slots stay unassigned", %{schema: schema} do
    refute Enum.any?(schema["opcodes"], fn opcode ->
             opcode["direction"] == "beam_to_frontend" and opcode["value"] in [0x75, 0x88]
           end)

    refute Enum.any?(schema["gui_actions"], &(&1["value"] in 0x29..0x2B))
  end

  test "every enum has a repr, a resolvable default, and unique in-range values", %{
    schema: schema
  } do
    repr_max = %{"u8" => 0xFF, "u16" => 0xFFFF, "u32" => 0xFFFFFFFF}

    for enum <- schema["enums"] || [] do
      assert is_binary(enum["name"])

      assert Map.has_key?(repr_max, enum["repr"]),
             "enum #{enum["name"]} has bad repr #{enum["repr"]}"

      values = enum["values"] || []
      value_names = MapSet.new(values, & &1["name"])
      byte_values = Enum.map(values, & &1["value"])

      assert byte_values == Enum.uniq(byte_values),
             "enum #{enum["name"]} has duplicate value bytes"

      for v <- values do
        assert v["value"] >= 0 and v["value"] <= repr_max[enum["repr"]],
               "enum #{enum["name"]} value #{v["name"]} out of range for #{enum["repr"]}"
      end

      if default = enum["default"] do
        assert MapSet.member?(value_names, default),
               "enum #{enum["name"]} default #{default} is not a declared value"
      end
    end
  end

  test "retrofitted enum fields reference declared enums", %{schema: schema} do
    enum_names = MapSet.new(schema["enums"] || [], & &1["name"])
    structures = Map.new(schema["structures"], fn s -> {s["name"], s} end)

    completion_kind = field(structures["completion_item"], "kind")
    assert completion_kind["type"] == "enum"
    assert MapSet.member?(enum_names, completion_kind["enum"])

    git_status = field(structures["git_status_entry"], "status")
    assert git_status["type"] == "enum"
    assert MapSet.member?(enum_names, git_status["enum"])
  end

  @spec field(map(), String.t()) :: map()
  defp field(structure, name) do
    Enum.find(structure["fields"], fn f -> f["name"] == name end)
  end

  @spec assert_opcodes(map(), String.t(), keyword(non_neg_integer())) :: :ok
  defp assert_opcodes(schema, category, expected) do
    actual = opcodes_by_name(schema, category)

    for {name, value} <- expected do
      string_name = Atom.to_string(name)
      assert Map.fetch!(actual, string_name) == value
      assert apply(Minga.Protocol.Opcodes, name, []) == value
    end

    assert MapSet.new(Map.keys(actual)) ==
             expected |> Keyword.keys() |> Enum.map(&Atom.to_string/1) |> MapSet.new()
  end

  @spec assert_gui_actions(map(), keyword(non_neg_integer())) :: :ok
  defp assert_gui_actions(schema, expected) do
    actual = schema["gui_actions"] |> Map.new(fn entry -> {entry["name"], entry["value"]} end)

    for {name, value} <- expected do
      string_name = Atom.to_string(name)
      assert Map.fetch!(actual, string_name) == value

      assert apply(Minga.Protocol.Opcodes, String.to_atom("gui_action_" <> string_name), []) ==
               value
    end

    assert MapSet.new(Map.keys(actual)) ==
             expected |> Keyword.keys() |> Enum.map(&Atom.to_string/1) |> MapSet.new()
  end

  @spec opcodes_by_name(map(), String.t()) :: %{String.t() => non_neg_integer()}
  defp opcodes_by_name(schema, category) do
    schema["opcodes"]
    |> Enum.filter(&(&1["category"] == category))
    |> Map.new(fn entry -> {entry["name"], entry["value"]} end)
  end
end
