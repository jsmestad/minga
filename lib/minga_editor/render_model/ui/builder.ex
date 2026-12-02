defmodule MingaEditor.RenderModel.UI.Builder do
  @moduledoc false

  alias Minga.Buffer
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderModel.UI.AgentContextBuilder
  alias MingaEditor.RenderModel.UI.QueueBuilder
  alias MingaEditor.RenderModel.UI.AgentHelpBuilder
  alias MingaEditor.RenderModel.UI.BottomPanelBuilder
  alias MingaEditor.RenderModel.UI.BreadcrumbBuilder
  alias MingaEditor.RenderModel.UI.CompletionBuilder
  alias MingaEditor.RenderModel.UI.CursorAnimationBuilder
  alias MingaEditor.RenderModel.UI.LineSpacingBuilder
  alias MingaEditor.RenderModel.UI.EditTimelineBuilder
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.RenderModel.UI.ExtensionOverlayBuilder
  alias MingaEditor.RenderModel.UI.ExtensionPanelBuilder
  alias MingaEditor.RenderModel.UI.FileTreeBuilder
  alias MingaEditor.RenderModel.UI.FloatPopupBuilder
  alias MingaEditor.RenderModel.UI.GitStatusBuilder
  alias MingaEditor.RenderModel.UI.GutterSeparatorBuilder
  alias MingaEditor.RenderModel.UI.HoverPopupBuilder
  alias MingaEditor.RenderModel.UI.MinibufferBuilder
  alias MingaEditor.RenderModel.UI.NotificationsBuilder
  alias MingaEditor.RenderModel.UI.ObservatoryBuilder
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.RenderModel.UI.SearchStateBuilder
  alias MingaEditor.RenderModel.UI.SidebarsBuilder
  alias MingaEditor.RenderModel.UI.SignatureHelpBuilder
  alias MingaEditor.RenderModel.UI.SplitSeparatorsBuilder
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.RenderModel.UI.StatusBarBuilder
  alias MingaEditor.RenderModel.UI.TabBarBuilder
  alias MingaEditor.RenderModel.UI.SubagentPeekBuilder
  alias MingaEditor.RenderModel.UI.ThemeBuilder
  alias MingaEditor.RenderModel.UI.WhichKeyBuilder
  alias MingaEditor.RenderModel.UI.WorkspacesBuilder
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Popup.Active, as: PopupActive
  alias MingaEditor.Window
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.WhichKey.Counts, as: WhichKeyCounts
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias Minga.RenderModel

  @spec build_ui(Context.t(), StatusBarData.t() | nil, term()) ::
          {RenderModel.UI.t(), Context.t()}
  def build_ui(%Context{} = ctx, status_bar_data \\ nil, minibuffer_data \\ nil) do
    file_path = active_buffer_path(ctx)
    root = file_tree_root(ctx)
    sb_data = status_bar_data || ctx.intent.frame.status_bar_data

    # Bottom panel has a side effect: encoding may advance the message_store cursor.
    {bottom_panel, new_message_store} = BottomPanelBuilder.build(ctx)

    ctx = Context.accept_message_store(ctx, new_message_store)
    agent_chat = AgentChatBuilder.build(ctx)

    ui = %RenderModel.UI{
      theme: ThemeBuilder.build(ctx.intent.frame.theme),
      breadcrumb: BreadcrumbBuilder.build(file_path, root),
      which_key: build_which_key(ctx, sb_data),
      focus_owner: build_focus_owner(ctx),
      notifications: NotificationsBuilder.build(ctx.intent.frame.notifications),
      search_state: SearchStateBuilder.build(ctx.workspace.search),
      git_status: build_git_status(ctx),
      agent_context: AgentContextBuilder.build(ctx),
      status_bar: build_status_bar(sb_data, ctx),
      observatory: ObservatoryBuilder.build(ctx.intent.frame.shell_state),
      tab_bar: TabBarBuilder.build(ctx),
      workspaces: WorkspacesBuilder.build(ctx),
      sidebars: SidebarsBuilder.build(ctx),
      file_tree: FileTreeBuilder.build(ctx),
      picker: PickerBuilder.build(ctx),
      minibuffer: MinibufferBuilder.build(minibuffer_data),
      act_menu: ctx.intent.frame.act_menu,
      completion: CompletionBuilder.build(ctx),
      signature_help: SignatureHelpBuilder.build(ctx),
      agent_chat: agent_chat,
      agent_queue: QueueBuilder.build(ctx, agent_chat.visible?),
      subagent_peek: SubagentPeekBuilder.build(ctx),
      agent_help: AgentHelpBuilder.build(ctx),
      empty_state: EmptyStateBuilder.build(ctx),
      bottom_panel: bottom_panel,
      edit_timeline: EditTimelineBuilder.build(ctx),
      tasks_drawer: ctx.intent.frame.tasks_drawer || Minga.RenderModel.UI.TasksDrawer.hidden(),
      diagnostics_drawer: ctx.intent.frame.diagnostics_drawer,
      extension_overlay: ExtensionOverlayBuilder.build(ctx),
      extension_panel: ExtensionPanelBuilder.build(ctx),
      hover_popup: HoverPopupBuilder.build(ctx),
      float_popup: FloatPopupBuilder.build(ctx),
      gutter_separator: GutterSeparatorBuilder.build(ctx),
      split_separators: SplitSeparatorsBuilder.build(ctx),
      # GUI config settings carried in-frame (#2119). All three are GUI-only and
      # return nil for non-GUI frontends so they are omitted from the frame.
      line_spacing:
        LineSpacingBuilder.build(gui_only(ctx, ctx.intent.frame.line_spacing), ctx.gui?),
      cursor_animation:
        CursorAnimationBuilder.build(gui_only(ctx, ctx.intent.frame.cursor_animate), ctx.gui?),
      config_state: gui_only(ctx, ctx.intent.frame.gui_config_state)
    }

    {ui, ctx}
  end

  @spec build_git_status(Context.t()) :: Minga.RenderModel.UI.GitStatus.t()
  defp build_git_status(%Context{} = ctx) do
    shell_state = ctx.intent.frame.shell_state

    case shell_state do
      %TraditionalState{} ->
        GitStatusBuilder.build(
          TraditionalState.git_status_panel(shell_state),
          ctx.intent.frame.git_syncing,
          ctx.git_toast,
          TraditionalState.git_status_tui_state(shell_state)
        )

      _ ->
        GitStatusBuilder.build(nil, ctx.intent.frame.git_syncing, ctx.git_toast)
    end
  end

  @spec build_which_key(Context.t(), StatusBarData.t() | nil) ::
          Minga.RenderModel.UI.WhichKey.t() | nil
  defp build_which_key(%Context{intent: %{frame: %{shell_state: %{whichkey: wk}}}} = ctx, sb_data)
       when wk != nil do
    WhichKeyBuilder.build(wk, counts: which_key_counts(ctx, sb_data), platform_keys?: ctx.gui?)
  end

  defp build_which_key(_ctx, _sb_data), do: nil

  # Live counts read the modeline's facts, so which-key and the modeline never disagree.
  # They are only built while which-key shows.
  @spec which_key_counts(Context.t(), StatusBarData.t() | nil) :: WhichKeyCounts.t()
  defp which_key_counts(
         %Context{intent: %{frame: %{shell_state: %{whichkey: %{show: true}}}}} = ctx,
         sb_data
       ) do
    facts = if sb_data, do: StatusBarData.to_modeline_data(sb_data), else: %{}

    facts
    |> Map.put(:pending_review_count, pending_review_count(ctx))
    |> WhichKeyCounts.from_facts()
  end

  defp which_key_counts(_ctx, _sb_data), do: %{}

  @spec pending_review_count(Context.t()) :: non_neg_integer()
  defp pending_review_count(%Context{tab_bar: %MingaEditor.State.TabBar{} = tab_bar}),
    do: MingaEditor.UI.Picker.PendingReviewsSource.pending_count(tab_bar)

  defp pending_review_count(_ctx), do: 0

  @spec build_focus_owner(Context.t()) :: Minga.RenderModel.UI.FocusOwner.t()
  defp build_focus_owner(%Context{intent: %{frame: %{focus_owner: owner}}}), do: owner

  @spec active_buffer_path(Context.t()) :: String.t() | nil
  defp active_buffer_path(%Context{workspace: %{buffers: %{active: buf}}, windows: windows})
       when is_pid(buf) do
    Buffer.file_path(buf) ||
      popup_origin_path(Windows.active_struct(windows), windows.map, map_size(windows.map))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp active_buffer_path(_ctx), do: nil

  # A generated page does not replace the file breadcrumb. Follow the opener rather than whichever split is first.
  @spec popup_origin_path(
          RenderWindow.t() | nil,
          %{Window.id() => RenderWindow.t()},
          non_neg_integer()
        ) ::
          String.t() | nil
  defp popup_origin_path(
         %RenderWindow{popup_meta: %PopupActive{previous_active: id}},
         windows,
         hops
       )
       when hops > 0 do
    with %RenderWindow{content: content} = origin <- Map.get(windows, id),
         buf when is_pid(buf) <- Window.Content.buffer_pid(content) do
      Buffer.file_path(buf) || popup_origin_path(origin, windows, hops - 1)
    else
      _ -> nil
    end
  end

  defp popup_origin_path(_window, _windows, _hops), do: nil

  defp file_tree_root(%Context{workspace: %{file_tree: %FileTreeState{} = file_tree}}),
    do: file_tree |> FileTreeState.tree() |> file_tree_tree_root()

  defp file_tree_tree_root(%{root: root}) when is_binary(root), do: root
  defp file_tree_tree_root(_tree), do: ""

  @spec build_status_bar(StatusBarData.t() | nil, Context.t()) ::
          Minga.RenderModel.UI.StatusBar.t() | nil
  defp build_status_bar(nil, _ctx), do: nil

  defp build_status_bar(status_bar_data, ctx) do
    StatusBarBuilder.build(status_bar_data, ctx.intent.frame.theme, ctx)
  end

  defp gui_only(%Context{gui?: true}, value), do: value
  defp gui_only(%Context{}, _value), do: nil
end
