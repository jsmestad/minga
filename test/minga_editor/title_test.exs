defmodule MingaEditor.TitleTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Title
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  defp state_with(opts \\ []) do
    path = Keyword.get(opts, :path, "/home/user/project/lib/editor.ex")
    dirty = Keyword.get(opts, :dirty, false)
    name = Keyword.get(opts, :name, nil)
    mode = Keyword.get(opts, :mode, :normal)

    {:ok, buf} =
      BufferProcess.start_link(
        content: "hello",
        file_path: path,
        buffer_name: name
      )

    if dirty do
      BufferProcess.insert_char(buf, "x")
    end

    %{
      workspace: %{
        buffers: %{active: buf},
        editing: %{mode: mode}
      }
    }
  end

  defp editor_state_with_buffer_window(buf) do
    window = Window.new(1, buf, 24, 80)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{active: buf, list: [buf]},
        windows: %Windows{
          tree: WindowTree.new(1),
          map: %{1 => window},
          active: 1,
          next_id: 2
        }
      },
      interaction: %MingaEditor.State.Interaction{}
    }
  end

  defp stop_buffer!(pid) do
    ref = Process.monitor(pid)
    GenServer.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    pid
  end

  defp dead_buffer! do
    {:ok, buf} =
      BufferProcess.start_link(
        content: "hello",
        file_path: "/home/user/project/lib/editor.ex"
      )

    stop_buffer!(buf)
  end

  describe "format/2" do
    test "default format produces expected title" do
      state = state_with()
      result = Title.format(state, "{filename} {dirty}({directory}) - Minga")
      assert result == "editor.ex (lib) - Minga"
    end

    test "dirty buffer shows [+] indicator" do
      state = state_with(dirty: true)
      result = Title.format(state, "{filename} {dirty}- Minga")
      assert result == "editor.ex [+] - Minga"
    end

    test "clean buffer has no dirty indicator" do
      state = state_with(dirty: false)
      result = Title.format(state, "{filename} {dirty}- Minga")
      assert result == "editor.ex - Minga"
    end

    test "filepath placeholder shows full path" do
      state = state_with(path: "/home/user/project/lib/editor.ex")
      result = Title.format(state, "{filepath}")
      assert result == "/home/user/project/lib/editor.ex"
    end

    test "directory placeholder shows parent dir" do
      state = state_with(path: "/home/user/project/lib/editor.ex")
      result = Title.format(state, "{directory}")
      assert result == "lib"
    end

    test "mode placeholder shows current mode" do
      state = state_with(mode: :insert)
      result = Title.format(state, "{filename} [{mode}]")
      assert result == "editor.ex [INSERT]"
    end

    test "buffer with no path uses no file name" do
      state = state_with(path: nil)
      result = Title.format(state, "{filename} - Minga")
      assert result == "[no file] - Minga"
    end

    test "named buffer uses buffer name" do
      state = state_with(path: nil, name: "*messages*")
      result = Title.format(state, "{bufname} - Minga")
      assert result == "*messages* - Minga"
    end

    test "custom format with only filename" do
      state = state_with()
      result = Title.format(state, "{filename}")
      assert result == "editor.ex"
    end

    test "no active buffer falls back to no file" do
      state = %{buffers: %{active: nil}, editing: %{mode: :normal}}
      result = Title.format(state, "{filename} - Minga")
      assert result == "[no file] - Minga"
    end

    test "dead active buffer falls back to no-file variables and keeps mode" do
      buf = dead_buffer!()

      state = %{
        workspace: %{
          buffers: %{active: buf},
          editing: %{mode: :insert}
        }
      }

      result = Title.format(state, "{filename}|{filepath}|{directory}|{dirty}|{mode}|{bufname}")

      assert result == "[no file]||||INSERT|[no file]"
    end
  end

  describe "format/2 with EditorState (content-aware)" do
    test "agent chat window shows Agent in title" do
      {:ok, file_buf} = BufferProcess.start_link(content: "code")

      agent_window =
        Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{active: file_buf, list: []},
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => agent_window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      result = Title.format(state, "{filename} ({directory}) - Minga")

      assert String.contains?(result, "Agent")
    end

    test "the project home names itself, not a missing file" do
      home_window = Window.new_empty_state(1, 24, 80)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{},
          launchpad:
            MingaEditor.State.Launchpad.new(place: :outside, recents: [], projects: [], git: nil),
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => home_window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      assert Title.format(state, "{filename} - Minga") == "*home* - Minga"
      refute Title.format_gui(state) =~ "no file"
    end

    test "buffer window shows filename in title" do
      {:ok, buf} =
        BufferProcess.start_link(
          content: "hello",
          file_path: "/home/user/project/lib/editor.ex"
        )

      window = Window.new(1, buf, 24, 80)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{active: buf, list: [buf]},
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      result = Title.format(state, "{filename} ({directory}) - Minga")

      assert result == "editor.ex (lib) - Minga"
    end

    test "dead active buffer falls back to no-file variables and keeps mode" do
      state = dead_buffer!() |> editor_state_with_buffer_window()

      result = Title.format(state, "{filename}|{filepath}|{directory}|{dirty}|{mode}|{bufname}")

      assert result == "[no file]||||NORMAL|[no file]"
    end
  end

  describe "format_gui/1" do
    test "dead active buffer uses the GUI no-file fallback for plain maps" do
      state = %{workspace: %{buffers: %{active: dead_buffer!()}}}

      result = Title.format_gui(state)

      assert result == "[no file] — Minga"
    end

    test "buffer window shows clean GUI title" do
      {:ok, buf} =
        BufferProcess.start_link(
          content: "hello",
          file_path: "/home/user/project/lib/editor.ex"
        )

      window = Window.new(1, buf, 24, 80)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{active: buf, list: [buf]},
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      result = Title.format_gui(state)
      assert result == "editor.ex — lib"
    end

    test "dirty buffer shows dot indicator" do
      {:ok, buf} =
        BufferProcess.start_link(
          content: "hello",
          file_path: "/home/user/project/lib/editor.ex"
        )

      BufferProcess.insert_char(buf, "x")
      window = Window.new(1, buf, 24, 80)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{active: buf, list: [buf]},
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      result = Title.format_gui(state)
      assert result == "● editor.ex — lib"
    end

    test "special buffer strips asterisks" do
      {:ok, buf} =
        BufferProcess.start_link(
          content: "",
          buffer_name: "*Messages*"
        )

      window = Window.new(1, buf, 24, 80)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{active: buf, list: [buf]},
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      result = Title.format_gui(state)
      assert result == "Messages — Minga"
    end

    test "a focused conversation uses the app title even with a source buffer behind it" do
      {:ok, file_buf} = BufferProcess.start_link(content: "code")

      agent_window =
        Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          buffers: %Buffers{active: file_buf, list: []},
          windows: %Windows{
            tree: WindowTree.new(1),
            map: %{1 => agent_window},
            active: 1,
            next_id: 2
          }
        },
        interaction: %MingaEditor.State.Interaction{}
      }

      assert Title.format_gui(state) == "Minga"
      assert state |> Input.from_editor_state() |> Title.format_gui() == "Minga"

      from_home =
        state
        |> put_in([Access.key!(:workspace), Access.key!(:buffers)], %Buffers{})
        |> put_in(
          [Access.key!(:workspace), Access.key!(:launchpad)],
          MingaEditor.State.Launchpad.new(place: :outside, projects: [])
        )

      assert from_home |> Input.from_editor_state() |> Title.format_gui() == "Minga"
    end

    test "dead active buffer uses the GUI no-file fallback for EditorState" do
      state = dead_buffer!() |> editor_state_with_buffer_window()

      result = Title.format_gui(state)

      assert result == "[no file] — Minga"
    end
  end
end
