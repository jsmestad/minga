defmodule MingaEditor.State.Parser do
  @moduledoc """
  Parser connection and parser-derived presentation state.

  Highlight caches and per-buffer face registries are kept
  together so buffer retirement and parser availability transitions cannot
  leave one parser-derived surface behind.

  The parser runs as a pool of programs (`Minga.Parser.Pool`). Each program reports its own status, and
  `parser_status` is the worst of them, so the status bar says the parser failed when any program cannot start.
  `visible_sent` is the set of shown buffers last sent to the pool, so the Editor sends a new set only when it changes.

  The buffer process owns each buffer's syntax and every output of its parses, and decides which parse result is current. The Editor holds no parse correlation: it keeps only its presentation copy of each buffer's syntax (`highlighting`), which adopts what the buffer publishes.
  """

  alias MingaEditor.State.Highlighting
  alias MingaEditor.UI.Face.Registry

  @type status :: MingaEditor.Shell.Traditional.Modeline.parser_status()
  @type face_override_registries :: %{pid() => Registry.t()}

  @type t :: %__MODULE__{
          parser_manager: GenServer.server(),
          parser_status: status(),
          worker_statuses: %{non_neg_integer() => status()},
          visible_sent: MapSet.t(pid()) | nil,
          highlighting: Highlighting.t(),
          face_override_registries: face_override_registries()
        }

  defstruct parser_manager: Minga.Parser.Manager,
            parser_status: :available,
            worker_statuses: %{},
            visible_sent: nil,
            highlighting: %Highlighting{},
            face_override_registries: %{}

  @doc "Creates parser state for the configured parser manager."
  @spec new(GenServer.server()) :: t()
  def new(parser_manager \\ Minga.Parser.Manager),
    do: %__MODULE__{parser_manager: parser_manager}

  @doc "Records the parser manager serving this editor."
  @spec connect_manager(t(), GenServer.server()) :: t()
  def connect_manager(%__MODULE__{} = parser, manager),
    do: %{parser | parser_manager: manager}

  @doc "Records the availability of the whole parser pool, such as the result of `:parser-restart`, replacing every program's status."
  @spec report_status(t(), status()) :: t()
  def report_status(%__MODULE__{} = parser, status),
    do: %{parser | parser_status: status, worker_statuses: %{}}

  @doc "Records the availability of one parser program; the shown status is the worst of all programs."
  @spec report_worker_status(t(), non_neg_integer(), status()) :: t()
  def report_worker_status(%__MODULE__{} = parser, index, status)
      when is_integer(index) and index >= 0 do
    statuses = Map.put(parser.worker_statuses, index, status)
    %{parser | worker_statuses: statuses, parser_status: worst_status(Map.values(statuses))}
  end

  @spec worst_status([status()]) :: status()
  defp worst_status(statuses) do
    cond do
      :unavailable in statuses -> :unavailable
      :restarting in statuses -> :restarting
      true -> :available
    end
  end

  @doc "Returns whether `shown` differs from the set of shown buffers last sent to the parser pool."
  @spec visible_changed?(t(), MapSet.t(pid())) :: boolean()
  def visible_changed?(%__MODULE__{visible_sent: sent}, %MapSet{} = shown), do: sent != shown

  @doc "Records the set of shown buffers just sent to the parser pool."
  @spec record_visible_sent(t(), MapSet.t(pid())) :: t()
  def record_visible_sent(%__MODULE__{} = parser, %MapSet{} = shown),
    do: %{parser | visible_sent: shown}

  @doc "Commits syntax-highlight presentation caches."
  @spec accept_highlighting(t(), Highlighting.t()) :: t()
  def accept_highlighting(%__MODULE__{} = parser, %Highlighting{} = highlighting),
    do: %{parser | highlighting: highlighting}

  @doc "Reconciles the face override registry associated with a buffer."
  @spec reconcile_face_overrides(t(), pid(), Registry.t() | nil) :: t()
  def reconcile_face_overrides(%__MODULE__{} = parser, buffer_pid, nil)
      when is_pid(buffer_pid) do
    %{parser | face_override_registries: Map.delete(parser.face_override_registries, buffer_pid)}
  end

  def reconcile_face_overrides(%__MODULE__{} = parser, buffer_pid, %Registry{} = registry)
      when is_pid(buffer_pid) do
    registries = Map.put(parser.face_override_registries, buffer_pid, registry)
    %{parser | face_override_registries: registries}
  end

  @doc "Drops every parser-derived presentation value associated with a buffer."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = parser, buffer_pid) when is_pid(buffer_pid) do
    %{
      parser
      | highlighting: Highlighting.remove_buffer(parser.highlighting, buffer_pid),
        face_override_registries: Map.delete(parser.face_override_registries, buffer_pid)
    }
  end
end
