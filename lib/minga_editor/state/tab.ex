defmodule MingaEditor.State.Tab do
  @moduledoc """
  A single tab in the tab bar.

  Each file tab has a unique id, a display label,
  and a typed context that stores snapshotted per-tab state when the tab is
  inactive. The active tab's context is "live" on EditorState; inactive
  tabs carry a frozen snapshot that gets restored when you switch to them.

  ## Context format

  The canonical context is `MingaEditor.State.Tab.Context`, a struct with explicit workspace fields. Restore still accepts legacy maps for migration, including empty maps for brand-new tabs.
  """

  alias Minga.Project.FileRef
  alias MingaEditor.FeatureState
  alias MingaEditor.State.Tab.{Context, File}

  @typedoc "Unique tab identifier."
  @type id :: pos_integer()

  @typedoc "Tab kind."
  @type kind :: :file

  @typedoc """
  Snapshotted per-tab state.

  Stores per-tab workspace fields in an explicit struct. Empty context means a brand-new tab.
  """
  @type context :: Context.t()

  @typedoc "Legacy context map accepted at migration boundaries."
  @type legacy_context :: Context.legacy()

  @typedoc "Workspace id. 0 = manual workspace."
  @type group_id :: non_neg_integer()

  @type file :: %__MODULE__{kind: :file, payload: File.t()}

  @typedoc "A tab."
  @type t :: file()

  @enforce_keys [:id, :kind, :payload]
  defstruct id: nil,
            kind: nil,
            label: "",
            context: Context.empty(),
            group_id: 0,
            pinned?: false,
            payload: nil

  @doc "Creates a new file tab."
  @spec new_file(id(), String.t()) :: file()
  def new_file(id, label \\ "") when is_integer(id) and id > 0 do
    %__MODULE__{id: id, kind: :file, label: label, payload: %File{}}
  end

  @doc "Updates the tab's label."
  @spec set_label(t(), String.t()) :: t()
  def set_label(%__MODULE__{} = tab, label) when is_binary(label) do
    %{tab | label: label}
  end

  @doc "Stores a context snapshot into the tab."
  @spec set_context(t(), context() | legacy_context()) :: t()
  def set_context(%__MODULE__{} = tab, %Context{} = context) do
    %{tab | context: context}
  end

  def set_context(%__MODULE__{} = tab, context) when is_map(context) do
    %{tab | context: Context.from_map(context)}
  end

  @doc "Drops all snapshotted feature state owned by a source."
  @spec drop_feature_state_source(t(), FeatureState.source()) :: t()
  def drop_feature_state_source(%__MODULE__{} = tab, source) do
    update_context_feature_state(tab, &FeatureState.drop_source(&1, source))
  end

  @doc "Drops all snapshotted extension-owned feature state."
  @spec drop_extension_feature_state_sources(t()) :: t()
  def drop_extension_feature_state_sources(%__MODULE__{} = tab) do
    update_context_feature_state(tab, &FeatureState.drop_extension_sources/1)
  end

  @doc "Returns true if this is a file tab."
  @spec file?(t()) :: boolean()
  def file?(%__MODULE__{kind: :file, payload: %File{}}), do: true
  def file?(%__MODULE__{}), do: false

  @doc "Returns the label shown for this file tab."
  @spec display_label(t()) :: String.t()
  def display_label(%__MODULE__{label: ""}), do: "[No Name]"
  def display_label(%__MODULE__{label: label}), do: label

  @doc "Sets whether this tab is pinned in the tab strip."
  @spec set_pinned(t(), boolean()) :: t()
  def set_pinned(%__MODULE__{} = tab, value) when is_boolean(value) do
    %{tab | pinned?: value}
  end

  @doc "Toggles whether this tab is pinned in the tab strip."
  @spec toggle_pinned(t()) :: t()
  def toggle_pinned(%__MODULE__{} = tab) do
    set_pinned(tab, not tab.pinned?)
  end

  @doc "Sets the workspace group id."
  @spec set_group(t(), group_id()) :: t()
  def set_group(%__MODULE__{} = tab, group_id) when is_integer(group_id) and group_id >= 0 do
    %{tab | group_id: group_id}
  end

  @doc "Sets the logical file identity for a file tab."
  @spec set_file_ref(t(), FileRef.t() | nil) :: t()
  def set_file_ref(
        %__MODULE__{kind: :file, payload: %File{} = payload} = tab,
        %FileRef{} = file_ref
      ),
      do: %{tab | payload: %File{payload | file_ref: file_ref}}

  def set_file_ref(%__MODULE__{kind: :file, payload: %File{} = payload} = tab, nil),
    do: %{tab | payload: %File{payload | file_ref: nil}}

  @doc "Removes a dead buffer pid from this tab's context and logical file projection."
  @spec scrub_buffer(t(), pid()) :: t()
  def scrub_buffer(%__MODULE__{context: context} = tab, pid) do
    tab
    |> scrub_buffer_file_ref(pid)
    |> set_context(Context.scrub_buffer(context, pid))
  end

  @spec scrub_buffer_file_ref(t(), pid()) :: t()
  defp scrub_buffer_file_ref(
         %__MODULE__{
           kind: :file,
           payload: %File{file_ref: %FileRef{kind: :buffer, buffer_pid: pid}} = payload
         } = tab,
         pid
       ) do
    %{tab | payload: %File{payload | file_ref: nil}}
  end

  defp scrub_buffer_file_ref(%__MODULE__{} = tab, _pid), do: tab

  @spec update_context_feature_state(t(), (FeatureState.t() -> FeatureState.t())) :: t()
  defp update_context_feature_state(%__MODULE__{context: %Context{} = context} = tab, fun) do
    if :feature_state in context.present_fields do
      feature_state = context.feature_state || FeatureState.new()
      context = Context.put_fields(context, feature_state: fun.(feature_state))
      set_context(tab, context)
    else
      tab
    end
  end
end
