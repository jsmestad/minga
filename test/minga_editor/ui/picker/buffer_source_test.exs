defmodule MingaEditor.UI.Picker.BufferSourceTest do
  @moduledoc "Tests for BufferSource and BufferAllSource special buffer filtering."

  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Language.Devicon
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Search
  alias MingaEditor.VimState
  alias MingaEditor.Viewport
  alias MingaEditor.UI.Picker.BufferAllSource
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Theme

  defp start_buffer(opts) do
    {:ok, pid} = BufferProcess.start_link(opts)

    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  defp fake_state(buffers) do
    %Context{
      buffers: %Buffers{
        list: buffers,
        active: nil,
        active_index: 0
      },
      editing: VimState.new(),
      file_tree: nil,
      search: %Search{},
      viewport: Viewport.new(80, 24),
      tab_bar: %{},
      agent_session: nil,
      picker_ui: %{},
      capabilities: %{},
      theme: Theme.get!(:doom_one)
    }
  end

  defp state_with_buffers([first_content | rest]) do
    state = TestHelpers.base_state(content: first_content)

    buffers =
      Enum.reduce(rest, state.workspace.buffers, fn content, acc ->
        pid = start_buffer(content: content)
        Buffers.add_background(acc, pid)
      end)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_buffers(workspace, buffers)
            end)
      }
    end)
  end

  describe "candidates/1 (SPC b b)" do
    test "hides star-wrapped names but keeps ordinary names and single-star names" do
      unnamed = start_buffer(content: "code")
      ordinary = start_buffer(content: "", buffer_name: "Untitled-1")
      single_star = start_buffer(content: "", buffer_name: "*oops")
      messages = start_buffer(content: "", buffer_name: "*Messages*")
      scratch = start_buffer(content: "", buffer_name: "*scratch*")

      ctx = fake_state([unnamed, messages, ordinary, scratch, single_star])

      assert Enum.map(BufferSource.candidates(ctx), & &1.id) ==
               [{:buffer, unnamed}, {:buffer, ordinary}, {:buffer, single_star}]
    end

    test "skips a stopped registered buffer without reordering live candidates" do
      first = start_buffer(content: "first")
      stopped = start_buffer(content: "gone")
      last = start_buffer(content: "last")
      assert :ok = GenServer.stop(stopped)

      assert [
               %Item{id: {:buffer, ^first}, description: "first"},
               %Item{id: {:buffer, ^last}, description: "last"}
             ] = BufferSource.candidates(fake_state([first, stopped, last]))
    end

    @tag :tmp_dir
    test "a named file buffer uses its name, its file path, and ordered status suffixes", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "example.ex")
      File.write!(path, "code")
      buf = start_buffer(file_path: path, buffer_name: "Logical name", filetype: :elixir)
      assert :ok = Buffer.insert_text(buf, "# ")
      assert :ok = Buffer.set_read_only(buf, true)

      assert Buffer.listing_info(buf) == %{
               name: "Logical name",
               file_path: path,
               filetype: :elixir,
               unlisted: false,
               read_only: true,
               dirty: true
             }

      {icon, color} = Devicon.icon_and_color(:elixir)
      label = "#{icon} Logical name [+] [RO]"

      assert [%Item{id: {:buffer, ^buf}, label: ^label, description: ^path, icon_color: ^color}] =
               BufferSource.candidates(fake_state([buf]))
    end

    @tag :tmp_dir
    test "reads listing info once per buffer and previews only admitted pathless buffers", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "unnamed.ex")
      File.write!(path, "code")
      file = start_buffer(file_path: path, filetype: :elixir)
      hidden = start_buffer(content: "excluded preview", unlisted: true)
      scratch = start_buffer(content: "visible preview")
      buffers = [file, hidden, scratch]
      {icon, _color} = Devicon.icon_and_color(:elixir)
      file_label = "#{icon} unnamed.ex"

      for pid <- buffers, do: :erlang.trace(pid, true, [:receive, {:tracer, self()}])

      try do
        assert [
                 %Item{id: {:buffer, ^file}, label: ^file_label, description: ^path},
                 %Item{id: {:buffer, ^scratch}, description: "visible preview"}
               ] = BufferSource.candidates(fake_state(buffers))

        for pid <- buffers do
          delivery_ref = :erlang.trace_delivered(pid)
          assert_receive {:trace_delivered, ^pid, ^delivery_ref}
          assert_received {:trace, ^pid, :receive, {:"$gen_call", _from, :listing_info}}

          if pid == scratch do
            assert_received {:trace, ^pid, :receive, {:"$gen_call", _from, {:lines, 0, _count}}}
          end

          refute_received {:trace, ^pid, :receive, {:"$gen_call", _from, _message}}
        end
      after
        for pid <- buffers, do: :erlang.trace(pid, false, [:receive])
      end
    end

    test "untitled buffers show a first-line content preview as description" do
      buf = start_buffer(content: "\n\n  def parse(line) do\nend", buffer_name: "Untitled-1")

      [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))

      assert description == "def parse(line) do"
    end

    test "empty untitled buffers show an empty description" do
      buf = start_buffer(content: "", buffer_name: "Untitled-1")

      [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))

      assert description == ""
    end

    test "long first lines are truncated in the preview" do
      long = String.duplicate("x", 100)
      buf = start_buffer(content: long, buffer_name: "Untitled-1")

      [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))

      assert String.length(description) == 40
    end

    test "preview caps the raw line before trimming and truncates the result by grapheme" do
      grapheme = "e\u0301"

      content =
        String.duplicate(" ", 200) <>
          "decoy\n" <>
          String.duplicate("\u3000", 159) <> String.duplicate(grapheme, 41)

      buf = start_buffer(content: content, buffer_name: "Untitled-1")
      assert [%Item{description: description}] = BufferSource.candidates(fake_state([buf]))
      assert description == String.duplicate(grapheme, 40)
    end

    test "still excludes unlisted buffers" do
      buf = start_buffer(content: "", buffer_name: "hidden", unlisted: true)

      candidates = BufferSource.candidates(fake_state([buf]))
      assert candidates == []
    end

    test "labels dirty buffers" do
      buf = start_buffer(content: "clean")
      Buffer.insert_text(buf, "x")

      candidates = BufferSource.candidates(fake_state([buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "[+]"))
    end
  end

  describe "selection" do
    test "a buffer removed before activation cannot retarget the offered choice" do
      state = state_with_buffers(["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = state.workspace.buffers.list

      item =
        BufferSource.candidates(fake_state(state.workspace.buffers.list))
        |> Enum.find(&(&1.description == "beta"))

      buffers = Buffers.remove(state.workspace.buffers, alpha)

      changed = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      selected = BufferSource.on_select(item, changed)

      assert selected.workspace.buffers.active == beta
      assert Buffer.content(gamma) == "gamma"
    end

    test "kill resolves the offered buffer after earlier rows disappear" do
      state = state_with_buffers(["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = state.workspace.buffers.list

      item =
        BufferSource.candidates(fake_state(state.workspace.buffers.list))
        |> Enum.find(&(&1.description == "beta"))

      buffers = Buffers.remove(state.workspace.buffers, alpha)

      changed = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      monitor = Process.monitor(beta)

      killed = BufferSource.on_action(:kill, item, changed)

      assert_receive {:DOWN, ^monitor, :process, ^beta, :normal}
      assert killed.workspace.buffers.list == [gamma]
      assert Buffer.content(gamma) == "gamma"
    end

    test "closing matches enters the launchpad when every open buffer is closed" do
      state = state_with_buffers(["alpha", "beta", "gamma"])

      items = Enum.map(state.workspace.buffers.list, &%Item{id: {:buffer, &1}, label: "buffer"})

      {selected, :ok} = BufferSource.close_matches(items, state)

      assert selected.workspace.buffers.list == []
      assert selected.workspace.buffers.active == nil
      assert selected.workspace.launchpad != nil

      assert MingaEditor.Session.State.active_window_struct(selected.workspace).content ==
               {:empty, :semantic}
    end
  end

  describe "build_candidates/2 with include_special: true (SPC b B)" do
    test "includes special buffers" do
      file_buf = start_buffer(content: "code")
      special_buf = start_buffer(content: "", buffer_name: "*scratch*")

      candidates =
        BufferSource.build_candidates(fake_state([file_buf, special_buf]), include_special: true)

      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "*scratch*"))
    end

    test "includes unlisted special buffers but not unlisted ordinary buffers" do
      ordinary = start_buffer(content: "code")
      hidden = start_buffer(content: "", buffer_name: "internal", unlisted: true)
      special = start_buffer(content: "", buffer_name: "*scratch*", unlisted: true)
      singleton = Minga.Log.MessagesBuffer.pid()
      ctx = fake_state([ordinary, hidden, special])

      assert [%Item{id: {:buffer, ^ordinary}}] = BufferSource.candidates(ctx)

      assert [
               %Item{id: {:buffer, ^ordinary}},
               %Item{id: {:buffer, ^special}},
               %Item{id: {:pid, ^singleton}}
             ] = BufferSource.build_candidates(ctx, include_special: true)
    end
  end

  describe "BufferAllSource delegates correctly" do
    test "title indicates all buffers" do
      assert BufferAllSource.title() == "Switch buffer (all)"
    end

    test "preview is enabled" do
      assert BufferAllSource.preview?()
    end

    test "candidates includes special buffers in the list" do
      file_buf = start_buffer(content: "code")
      special_buf = start_buffer(content: "", buffer_name: "*Messages*")

      candidates = BufferAllSource.candidates(fake_state([file_buf, special_buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
      assert Enum.count(candidates) >= 2
    end
  end

  describe "extra special buffers not in list" do
    test "SPC b B includes messages singleton even when not in buffer list" do
      file_buf = start_buffer(content: "code")
      singleton = Minga.Log.MessagesBuffer.pid()
      assert singleton != nil

      candidates = BufferAllSource.candidates(fake_state([file_buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.count(candidates) == 2
      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end

    test "extra special buffers use {:pid, pid} keys" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferAllSource.candidates(fake_state([]))
      assert [%Item{id: key}] = candidates
      assert {:pid, ^singleton} = key
    end

    test "does not duplicate singleton already in the list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      assert [%Item{id: {:buffer, ^singleton}}] =
               BufferAllSource.candidates(fake_state([singleton]))
    end

    test "SPC b b does not include extra special buffers" do
      file_buf = start_buffer(content: "code")

      candidates = BufferSource.candidates(fake_state([file_buf]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.count(candidates) == 1
      refute Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end
  end

  describe "unlisted special buffers" do
    test "SPC b B shows unlisted special buffers that are in the list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferAllSource.candidates(fake_state([singleton]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end

    test "SPC b B shows unlisted singleton when not in list" do
      singleton = Minga.Log.MessagesBuffer.pid()
      assert singleton != nil

      candidates = BufferAllSource.candidates(fake_state([]))
      labels = Enum.map(candidates, fn %Item{label: label} -> label end)

      assert Enum.count(candidates) == 1
      assert Enum.any?(labels, &String.contains?(&1, "*Messages*"))
    end

    test "SPC b b still hides unlisted special buffers" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferSource.candidates(fake_state([singleton]))
      assert candidates == []
    end

    test "SPC b B still hides unlisted non-special buffers" do
      internal = start_buffer(content: "", buffer_name: "internal", unlisted: true)

      candidates = BufferAllSource.candidates(fake_state([internal]))
      # Singleton still shows up as an extra special buffer
      singleton = Minga.Log.MessagesBuffer.pid()

      singleton_candidates =
        Enum.filter(candidates, fn %Item{id: id} -> id != {:pid, singleton} end)

      assert singleton_candidates == []
    end
  end

  describe "edge case: all buffers are special" do
    test "SPC b b returns empty list even with singleton in list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferSource.candidates(fake_state([singleton]))
      assert candidates == []
    end

    test "SPC b B shows singleton from extra special buffers" do
      candidates = BufferAllSource.candidates(fake_state([]))
      assert Enum.count(candidates) == 1
    end

    test "SPC b B shows special buffers already in the list" do
      singleton = Minga.Log.MessagesBuffer.pid()

      candidates = BufferAllSource.candidates(fake_state([singleton]))
      assert Enum.count(candidates) == 1
    end
  end
end
