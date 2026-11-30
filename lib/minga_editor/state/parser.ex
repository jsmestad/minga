defmodule MingaEditor.State.Parser do
  @moduledoc """
  Parser connection and parser-derived presentation state.

  Highlight caches, injection ranges, and per-buffer face registries are kept
  together so buffer retirement and parser availability transitions cannot
  leave one parser-derived surface behind.

  The parser runs as a pool of programs (`Minga.Parser.Pool`). Each program reports its own status, and
  `parser_status` is the worst of them, so the status bar says the parser failed when any program cannot start.
  `visible_sent` is the set of shown buffers last sent to the pool, so the Editor sends a new set only when it changes.

  The buffer process owns each buffer's syntax and decides which parse result is current. What else a parse produces (fold ranges, conceals, injected regions) the Editor still takes from the parser, gated in `registrations` on the registration generation the parser replied with and the newest parse version taken since.
  """

  alias MingaEditor.State.Highlighting
  alias MingaEditor.UI.Face.Registry

  @type status :: MingaEditor.Shell.Traditional.Modeline.parser_status()
  @type injection_ranges :: %{pid() => [Minga.Language.Highlight.InjectionRange.t()]}
  @type face_override_registries :: %{pid() => Registry.t()}

  @typedoc "Each registered buffer's parser registration generation and the newest parse version taken for it."
  @type registrations :: %{pid() => {reference(), non_neg_integer()}}

  @type t :: %__MODULE__{
          parser_manager: GenServer.server(),
          parser_status: status(),
          worker_statuses: %{non_neg_integer() => status()},
          visible_sent: MapSet.t(pid()) | nil,
          highlighting: Highlighting.t(),
          injection_ranges: injection_ranges(),
          face_override_registries: face_override_registries(),
          registrations: registrations()
        }

  defstruct parser_manager: Minga.Parser.Manager,
            parser_status: :available,
            worker_statuses: %{},
            visible_sent: nil,
            highlighting: %Highlighting{},
            injection_ranges: %{},
            face_override_registries: %{},
            registrations: %{}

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

  @doc "Commits live parser injection ranges."
  @spec accept_injection_ranges(t(), injection_ranges()) :: t()
  def accept_injection_ranges(%__MODULE__{} = parser, ranges) when is_map(ranges),
    do: %{parser | injection_ranges: ranges}

  @doc """
  Forgets the injected regions reported for a buffer whose parser registration was replaced.

  The parser treats the new registration as a new buffer and reports an empty list only after it reported some,
  so regions kept from the old registration would never be cleared.
  """
  @spec forget_injection_ranges(t(), pid() | [pid()]) :: t()
  def forget_injection_ranges(%__MODULE__{} = parser, buffer_pid) when is_pid(buffer_pid),
    do: %{parser | injection_ranges: Map.delete(parser.injection_ranges, buffer_pid)}

  def forget_injection_ranges(%__MODULE__{} = parser, buffer_pids) when is_list(buffer_pids),
    do: %{parser | injection_ranges: Map.drop(parser.injection_ranges, buffer_pids)}

  @doc "Records the parser registration of `buffer_pid`: its generation and the version of its last completed parse."
  @spec record_registration(t(), pid(), reference(), non_neg_integer()) :: t()
  def record_registration(%__MODULE__{} = parser, buffer_pid, generation, version)
      when is_pid(buffer_pid) and is_reference(generation),
      do: %{
        parser
        | registrations: Map.put(parser.registrations, buffer_pid, {generation, version})
      }

  @doc "Returns the parser registration generation recorded for a buffer, or `nil`."
  @spec registration_generation(t(), pid()) :: reference() | nil
  def registration_generation(%__MODULE__{registrations: registrations}, buffer_pid) do
    case Map.fetch(registrations, buffer_pid) do
      {:ok, {generation, _version}} -> generation
      :error -> nil
    end
  end

  @doc """
  Takes a parse event of `version` in registration `generation` for a buffer, or returns `:stale`.

  The event must belong to the recorded generation and be no older than the newest version taken; the version taken advances to it.
  """
  @spec admit_parse_event(t(), pid(), reference(), non_neg_integer()) :: {:ok, t()} | :stale
  def admit_parse_event(%__MODULE__{} = parser, buffer_pid, generation, version) do
    case Map.fetch(parser.registrations, buffer_pid) do
      {:ok, {^generation, taken}} when version >= taken ->
        {:ok, record_registration(parser, buffer_pid, generation, version)}

      _foreign_or_stale ->
        :stale
    end
  end

  @doc "Counts parse versions from 0 again for buffers whose parser program restarted."
  @spec restart_parse_versions(t(), [pid()]) :: t()
  def restart_parse_versions(%__MODULE__{} = parser, buffer_pids) when is_list(buffer_pids) do
    registrations =
      Enum.reduce(buffer_pids, parser.registrations, fn pid, acc ->
        case Map.fetch(acc, pid) do
          {:ok, {generation, _version}} -> Map.put(acc, pid, {generation, 0})
          :error -> acc
        end
      end)

    %{parser | registrations: registrations}
  end

  @doc "Forgets the parser registration of a buffer the parser no longer parses."
  @spec forget_registration(t(), pid()) :: t()
  def forget_registration(%__MODULE__{} = parser, buffer_pid) when is_pid(buffer_pid),
    do: %{parser | registrations: Map.delete(parser.registrations, buffer_pid)}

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
        injection_ranges: Map.delete(parser.injection_ranges, buffer_pid),
        face_override_registries: Map.delete(parser.face_override_registries, buffer_pid),
        registrations: Map.delete(parser.registrations, buffer_pid)
    }
  end
end
