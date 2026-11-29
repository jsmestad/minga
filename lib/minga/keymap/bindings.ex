defmodule Minga.Keymap.Bindings do
  @moduledoc """
  Prefix tree (trie) for key sequence → command bindings.

  Each node in the trie can represent either an intermediate step in a
  multi-key sequence (a prefix node) or a terminal binding (a command node).
  Nodes may simultaneously be a prefix and a command (e.g. `g` could be a
  command and also prefix for `gg`).

  ## Prefix/command overlap and dispatch order

  A single node can carry both a command and child sequences. When that
  overlap exists, **the short binding wins at dispatch time**: live dispatch
  fires the command as soon as the prefix key is pressed, so the longer
  sequences underneath it become unreachable. There is no ambiguity timeout.

  The trie stores both bindings. Configuration callers can use `overlap_warning/3` to report unreachable sequences when they install a new binding.

  ## Key representation

  A key is a `{codepoint, modifiers}` tuple where `codepoint` is the Unicode
  codepoint of the key and `modifiers` is a bitmask of modifier keys:

  * `0x01` — Shift
  * `0x02` — Ctrl
  * `0x04` — Alt
  * `0x08` — Super

  ## Usage

      trie = Minga.Keymap.Bindings.new()
      trie = Minga.Keymap.Bindings.bind(trie, [{?j, 0}], :move_down, "Move cursor down")
      trie = Minga.Keymap.Bindings.bind(trie, [{?g, 0}, {?g, 0}], :file_start, "Go to first line")

      {:command, :move_down} = Minga.Keymap.Bindings.lookup(trie, {?j, 0})
      {:prefix, node}        = Minga.Keymap.Bindings.lookup(trie, {?g, 0})
  """

  @typedoc """
  A single key event: `{codepoint, modifiers}`.

  `codepoint` is the Unicode codepoint (e.g. `?j` = 106).
  `modifiers` is a bitmask: Shift=0x01, Ctrl=0x02, Alt=0x04, Super=0x08.
  """
  @type key :: {codepoint :: non_neg_integer(), modifiers :: non_neg_integer()}

  defmodule Node do
    @moduledoc "A single node in the keymap trie."

    defstruct children: %{},
              command: nil,
              description: nil

    @type t :: %__MODULE__{
            children: %{Minga.Keymap.Bindings.key() => t()},
            command: atom() | tuple() | nil,
            description: String.t() | nil
          }
  end

  @typedoc "A trie node."
  @type node_t :: Node.t()

  # ── API ─────────────────────────────────────────────────────────────────────

  @doc """
  Creates a new, empty trie root node.

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> Minga.Keymap.Bindings.lookup(trie, {?j, 0})
      :not_found
  """
  @spec new() :: node_t()
  def new do
    %Node{}
  end

  @doc "Uses the active filetype's `SPC m` bindings when it declares any, otherwise the global group."
  @spec effective_filetype_group(node_t(), node_t()) :: node_t()
  def effective_filetype_group(global, %Node{children: children}) when map_size(children) == 0,
    do: global

  def effective_filetype_group(%Node{} = global, %Node{children: children}),
    do: %{global | children: children}

  @doc "Projects the active filetype into the root before its reachable groups are enumerated."
  @spec with_filetype_group(node_t(), node_t()) :: node_t()
  def with_filetype_group(%Node{children: children} = root, %Node{} = filetype) do
    case Map.fetch(children, {?m, 0}) do
      {:ok, %Node{command: nil} = group} ->
        case effective_filetype_group(group, filetype) do
          ^group -> root
          effective -> %{root | children: Map.put(children, {?m, 0}, effective)}
        end

      _other ->
        root
    end
  end

  @doc """
  Binds a key sequence to a command in the trie.

  Returns an updated trie root. Intermediate nodes are created as needed.
  Rebinding an existing sequence overwrites the previous binding.

  ## Parameters

  * `root`        — the trie root node
  * `keys`        — non-empty list of `t:key/0` values representing the sequence
  * `command`     — atom name of the command to bind
  * `description` — human-readable description for which-key display

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?j, 0}], :move_down, "Move cursor down")
      iex> Minga.Keymap.Bindings.lookup(trie, {?j, 0})
      {:command, :move_down}
      iex> Minga.Keymap.Bindings.lookup(trie, {?k, 0})
      :not_found
  """
  @spec bind(node_t(), [key()], atom() | tuple(), String.t()) :: node_t()
  def bind(%Node{} = root, [_ | _] = keys, command, description)
      when (is_atom(command) or is_tuple(command)) and is_binary(description) do
    do_bind(root, keys, command, description)
  end

  @spec do_bind(node_t(), [key()], atom() | tuple(), String.t()) :: node_t()
  defp do_bind(%Node{children: children} = root, [key | rest], command, description) do
    child = Map.get(children, key, new())

    updated_child =
      case rest do
        [] ->
          %{child | command: command, description: description}

        _ ->
          do_bind(child, rest, command, description)
      end

    %{root | children: Map.put(children, key, updated_child)}
  end

  @doc "Returns a warning for an unreachable key sequence, or `nil` when the new binding does not overlap."
  @spec overlap_warning(node_t(), [key(), ...], atom() | tuple()) :: String.t() | nil
  def overlap_warning(%Node{} = root, [_ | _] = keys, command) do
    case overlap(root, keys) do
      {:shadows_longer, existing} ->
        "Keymap: binding #{inspect(command)} to #{format_keys(keys)} shadows " <>
          "longer sequence(s) under that prefix (e.g. #{format_keys(existing)}); " <>
          "the longer sequence(s) will be unreachable because the short binding wins."

      {:shadowed_by_shorter, existing_keys, existing_command} ->
        "Keymap: binding #{inspect(command)} to #{format_keys(keys)} is shadowed by " <>
          "existing command #{inspect(existing_command)} on prefix #{format_keys(existing_keys)}; " <>
          "the longer sequence will be unreachable because the short binding wins."

      :none ->
        nil
    end
  end

  # Walks the new key path against the current trie. Returns the first overlap
  # found, or :none. `acc` is the path consumed so far (reversed).
  @spec overlap(node_t(), [key()], [key()]) ::
          {:shadows_longer, [key()]}
          | {:shadowed_by_shorter, [key()], atom() | tuple()}
          | :none
  defp overlap(node, keys, acc \\ [])

  # Last key of the new binding: it shadows anything already nested below it.
  defp overlap(node, [key], acc) do
    case Map.fetch(node.children, key) do
      {:ok, %Node{children: children}} when map_size(children) > 0 ->
        {:shadows_longer, Enum.reverse([first_child_key(children), key | acc])}

      _ ->
        :none
    end
  end

  # Intermediate key: if an existing command sits on this node, the longer
  # new sequence is shadowed by it.
  defp overlap(node, [key | rest], acc) do
    case Map.fetch(node.children, key) do
      {:ok, %Node{command: nil} = child} ->
        overlap(child, rest, [key | acc])

      {:ok, %Node{command: command}} ->
        {:shadowed_by_shorter, Enum.reverse([key | acc]), command}

      :error ->
        :none
    end
  end

  @spec first_child_key(%{key() => node_t()}) :: key()
  defp first_child_key(children), do: children |> Map.keys() |> hd()

  @spec format_keys([key()]) :: String.t()
  defp format_keys(keys), do: keys |> Enum.map_join(" ", &format_key/1)

  @doc """
  Lays `high` over `low`: a key bound in `high` (as a command or a prefix) replaces the same key in `low`, and every other key of `low` shows through.

  This is how layered keymaps resolve a single key (the first layer that has the key wins it, with everything under it), so the result answers each key the way a layered lookup does.

  ## Examples

      iex> alias Minga.Keymap.Bindings
      iex> low = Bindings.new() |> Bindings.bind([{?a, 0}], :low_a, "a") |> Bindings.bind([{?b, 0}], :low_b, "b")
      iex> high = Bindings.bind(Bindings.new(), [{?a, 0}], :high_a, "A")
      iex> merged = Bindings.overlay(high, low)
      iex> {Bindings.lookup(merged, {?a, 0}), Bindings.lookup(merged, {?b, 0})}
      {{:command, :high_a}, {:command, :low_b}}
  """
  @spec overlay(node_t(), node_t()) :: node_t()
  def overlay(%Node{children: high}, %Node{children: low} = node),
    do: %Node{node | children: Map.merge(low, high)}

  @doc """
  Looks up a single key in the trie.

  Returns one of:

  * `{:command, atom()}` — the key sequence is complete and maps to a command
  * `{:prefix, node_t()}` — the key is a valid prefix; the returned node can
    be used as the new root for the next key
  * `:not_found` — the key does not exist in this trie node

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?g, 0}, {?g, 0}], :document_start, "Go to first line")
      iex> match?({:prefix, _}, Minga.Keymap.Bindings.lookup(trie, {?g, 0}))
      true
      iex> Minga.Keymap.Bindings.lookup(trie, {?z, 0})
      :not_found
  """
  @spec lookup(node_t(), key()) :: {:command, atom() | tuple()} | {:prefix, node_t()} | :not_found
  def lookup(%Node{children: children}, key) do
    case Map.fetch(children, key) do
      :error ->
        :not_found

      {:ok, %Node{command: nil} = child} ->
        {:prefix, child}

      {:ok, %Node{command: command}} ->
        {:command, command}
    end
  end

  @doc """
  Removes a key sequence binding from the trie.

  Clears the command and description on the terminal node. Prunes empty
  intermediate nodes (nodes with no command and no children) on the way
  back up so the trie doesn't accumulate dead branches.

  Returns the updated trie. No-op if the sequence doesn't exist.

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?j, 0}], :move_down, "Move cursor down")
      iex> trie = Minga.Keymap.Bindings.unbind(trie, [{?j, 0}])
      iex> Minga.Keymap.Bindings.lookup(trie, {?j, 0})
      :not_found
  """
  @spec unbind(node_t(), [key()]) :: node_t()
  def unbind(root, []), do: root

  def unbind(%Node{children: children} = root, [key | rest]) do
    case Map.fetch(children, key) do
      :error ->
        root

      {:ok, child} ->
        updated_child =
          case rest do
            [] ->
              %{child | command: nil, description: nil}

            _ ->
              unbind(child, rest)
          end

        if empty_node?(updated_child) do
          %{root | children: Map.delete(children, key)}
        else
          %{root | children: Map.put(children, key, updated_child)}
        end
    end
  end

  @spec empty_node?(node_t()) :: boolean()
  defp empty_node?(%Node{command: nil, children: children}), do: map_size(children) == 0
  defp empty_node?(_), do: false

  @doc """
  Sets a human-readable description on an intermediate (prefix) node without
  binding a command. Useful for labelling leader-key groups like `f → "Files"`.

  Creates intermediate nodes as needed.
  """
  @spec bind_prefix(node_t(), [key()], String.t()) :: node_t()
  def bind_prefix(%Node{children: children} = root, [key | rest], description)
      when is_binary(description) do
    child = Map.get(children, key, new())

    updated_child =
      case rest do
        [] ->
          %{child | description: description}

        _ ->
          bind_prefix(child, rest, description)
      end

    %{root | children: Map.put(children, key, updated_child)}
  end

  @doc """
  Looks up a full key sequence in the trie, walking node by node.

  Returns one of:

  * `{:command, atom(), String.t()}` — the sequence maps to a command with its description
  * `{:prefix, node_t()}` — the sequence is a valid prefix (more keys needed)
  * `:not_found` — no match at some point in the sequence

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?g, 0}, {?g, 0}], :document_start, "Go to first line")
      iex> Minga.Keymap.Bindings.lookup_sequence(trie, [{?g, 0}, {?g, 0}])
      {:command, :document_start, "Go to first line"}
      iex> Minga.Keymap.Bindings.lookup_sequence(trie, [{?g, 0}])
      {:prefix, %Minga.Keymap.Bindings.Node{children: %{{103, 0} => %Minga.Keymap.Bindings.Node{children: %{}, command: :document_start, description: "Go to first line"}}, command: nil, description: nil}}
      iex> Minga.Keymap.Bindings.lookup_sequence(trie, [{?z, 0}])
      :not_found
  """
  @spec lookup_sequence(node_t(), [key()]) ::
          {:command, atom() | tuple(), String.t()} | {:prefix, node_t()} | :not_found
  def lookup_sequence(_node, []), do: :not_found

  def lookup_sequence(%Node{children: children}, [key]) do
    case Map.fetch(children, key) do
      {:ok, %Node{command: nil} = child} ->
        {:prefix, child}

      {:ok, %Node{command: command, description: description}} ->
        {:command, command, description || ""}

      :error ->
        :not_found
    end
  end

  def lookup_sequence(node, [key | rest]) do
    # Fetch the child node directly rather than via lookup/2, which collapses a
    # node that has both a command and children into {:command, _}. A
    # command-bearing intermediate node can still be a prefix for longer
    # sequences, so keep walking through it.
    case Map.fetch(node.children, key) do
      {:ok, child} -> lookup_sequence(child, rest)
      :error -> :not_found
    end
  end

  @doc """
  Merges a list of binding tuples into a trie.

  Each binding is a `{key_sequence, command, description}` tuple. Bindings
  are applied in order, so later entries override earlier ones on conflict.

  This is the bulk registration helper for shared binding groups. Scope
  modules call this to include a group's bindings, then apply scope-specific
  bindings on top (which override group bindings on conflict).

  ## Examples

      iex> bindings = [
      ...>   {[{?j, 0}], :move_down, "Move down"},
      ...>   {[{?k, 0}], :move_up, "Move up"}
      ...> ]
      iex> trie = Minga.Keymap.Bindings.merge_bindings(Minga.Keymap.Bindings.new(), bindings)
      iex> {:command, :move_down} = Minga.Keymap.Bindings.lookup(trie, {?j, 0})
      iex> {:command, :move_up} = Minga.Keymap.Bindings.lookup(trie, {?k, 0})
  """
  @spec merge_bindings(node_t(), [{[key()], atom() | tuple(), String.t()}]) :: node_t()
  def merge_bindings(trie, bindings) when is_list(bindings) do
    Enum.reduce(bindings, trie, fn {keys, command, description}, acc ->
      bind(acc, keys, command, description)
    end)
  end

  @doc """
  Merges a list of binding tuples into a trie, excluding specific commands.

  Same as `merge_bindings/2` but skips any binding whose command atom
  appears in the `exclude` list. Use this when a scope includes a shared
  group but needs to override specific commands with different semantics.

  ## Examples

      iex> bindings = [
      ...>   {[{?j, 0}], :move_down, "Move down"},
      ...>   {[{?q, 0}], :quit_editor, "Quit"}
      ...> ]
      iex> trie = Minga.Keymap.Bindings.merge_bindings(Minga.Keymap.Bindings.new(), bindings, exclude: [:quit_editor])
      iex> {:command, :move_down} = Minga.Keymap.Bindings.lookup(trie, {?j, 0})
      iex> :not_found = Minga.Keymap.Bindings.lookup(trie, {?q, 0})
  """
  @spec merge_bindings(node_t(), [{[key()], atom() | tuple(), String.t()}], keyword()) ::
          node_t()
  def merge_bindings(trie, bindings, opts) when is_list(bindings) and is_list(opts) do
    excluded = MapSet.new(Keyword.get(opts, :exclude, []))

    Enum.reduce(bindings, trie, fn {keys, command, description}, acc ->
      if MapSet.member?(excluded, command) do
        acc
      else
        bind(acc, keys, command, description)
      end
    end)
  end

  @doc """
  Merges a named shared group into a trie.

  Convenience wrapper that calls `SharedGroups.get/1` and `merge_bindings/2`.

  ## Examples

      trie = Bindings.new()
      |> Bindings.merge_group(:cua_navigation)
      |> Bindings.bind([{?q, 0}], :quit, "Quit")
  """
  @spec merge_group(node_t(), atom()) :: node_t()
  def merge_group(trie, group_name) when is_atom(group_name) do
    merge_bindings(trie, Minga.Keymap.SharedGroups.get(group_name))
  end

  @doc """
  Merges a named shared group into a trie with exclusions.

  ## Examples

      trie = Bindings.new()
      |> Bindings.merge_group(:cua_navigation, exclude: [:move_up])
  """
  @spec merge_group(node_t(), atom(), keyword()) :: node_t()
  def merge_group(trie, group_name, opts) when is_atom(group_name) and is_list(opts) do
    merge_bindings(trie, Minga.Keymap.SharedGroups.get(group_name), opts)
  end

  # ── Reverse lookup ───────────────────────────────────────────────────────────

  @doc """
  Returns all key sequences bound to `command`, shortest first.

  Walks the trie collecting every path whose node carries `command`. Used to
  render hints (launchpad, help surfaces) from the user's live keymap
  instead of hardcoded defaults.

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?f, 0}, {?f, 0}], :find_file, "Find file")
      iex> Minga.Keymap.Bindings.sequences_for_command(trie, :find_file)
      [[{?f, 0}, {?f, 0}]]
      iex> Minga.Keymap.Bindings.sequences_for_command(trie, :missing)
      []
  """
  @spec sequences_for_command(node_t(), atom() | tuple()) :: [[key()]]
  def sequences_for_command(%Node{} = root, command) do
    root
    |> collect_sequences([], command)
    |> Enum.sort_by(&length/1)
  end

  @spec collect_sequences(Node.t(), [key()], atom() | tuple()) :: [[key()]]
  defp collect_sequences(%Node{} = node, path_rev, command) do
    own =
      if node.command == command and path_rev != [] do
        [Enum.reverse(path_rev)]
      else
        []
      end

    child_matches =
      Enum.flat_map(node.children, fn {key, child} ->
        collect_sequences(child, [key | path_rev], command)
      end)

    own ++ child_matches
  end

  @doc """
  Every bound sequence in the trie with its command, shortest sequences first.

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?f, 0}, {?f, 0}], :find_file, "Find file")
      iex> Minga.Keymap.Bindings.commands(trie)
      [{[{?f, 0}, {?f, 0}], :find_file}]
  """
  @spec commands(node_t()) :: [{[key()], atom() | tuple()}]
  def commands(%Node{} = root) do
    root
    |> collect_commands([])
    |> Enum.sort_by(fn {keys, _command} -> length(keys) end)
  end

  # Walks like `collect_sequences/3`, so equal-length ties order as in `sequences_for_command/2`.
  @spec collect_commands(Node.t(), [key()]) :: [{[key()], atom() | tuple()}]
  defp collect_commands(%Node{} = node, path_rev) do
    own =
      if node.command && path_rev != [], do: [{Enum.reverse(path_rev), node.command}], else: []

    own ++
      Enum.flat_map(node.children, fn {key, child} ->
        collect_commands(child, [key | path_rev])
      end)
  end

  @doc """
  Formats a key sequence as a space-separated human-readable string.

  ## Examples

      iex> Minga.Keymap.Bindings.format_sequence([{32, 0}, {?f, 0}, {?f, 0}])
      "SPC f f"
  """
  @spec format_sequence([key()]) :: String.t()
  def format_sequence(keys) when is_list(keys) do
    Enum.map_join(keys, " ", &format_key/1)
  end

  # ── Key formatting ───────────────────────────────────────────────────────────

  import Bitwise, only: [band: 2]

  @doc """
  Formats a single `t:key/0` tuple into a human-readable string.

  ## Examples

      iex> Minga.Keymap.Bindings.format_key({32, 0})
      "SPC"

      iex> Minga.Keymap.Bindings.format_key({?s, 0x02})
      "C-s"

      iex> Minga.Keymap.Bindings.format_key({?j, 0x00})
      "j"
  """
  @spec format_key(key()) :: String.t()
  def format_key({32, 0}), do: "SPC"
  def format_key({9, _}), do: "TAB"
  def format_key({13, _}), do: "RET"
  def format_key({27, _}), do: "ESC"

  # Arrows and paging keys, in both encodings the frontends send (Kitty keyboard protocol and macOS function keys).
  def format_key({code, 0}) when code in [57_352, 0xF700], do: "↑"
  def format_key({code, 0}) when code in [57_353, 0xF701], do: "↓"
  def format_key({code, 0}) when code in [57_350, 0xF702], do: "←"
  def format_key({code, 0}) when code in [57_351, 0xF703], do: "→"
  def format_key({57_362, 0}), do: "PgUp"
  def format_key({57_363, 0}), do: "PgDn"

  def format_key({codepoint, modifiers}) do
    char = <<codepoint::utf8>>
    modifier_prefix(modifiers) <> char
  end

  @spec modifier_prefix(non_neg_integer()) :: String.t()
  defp modifier_prefix(modifiers) do
    ctrl = band(modifiers, 0x02) != 0
    alt = band(modifiers, 0x04) != 0
    modifier_string(ctrl, alt)
  end

  @spec modifier_string(boolean(), boolean()) :: String.t()
  defp modifier_string(true, true), do: "C-M-"
  defp modifier_string(true, false), do: "C-"
  defp modifier_string(false, true), do: "M-"
  defp modifier_string(false, false), do: ""

  # ── Children / which-key display ───────────────────────────────────────────

  @doc """
  Returns the direct children of a trie node for which-key display.

  Each entry is a `{key, label, kind}` tuple. `label` is the description string, or the command atom (or `:prefix`) for an unnamed node. `kind` is `:group` for a node that only leads to more keys and `:command` for a node that runs a command. Which-key tells groups from leaves by `kind`, never by the label's text.

  A group label with no command bound beneath it is omitted. For example, `SPC g c` does not appear until an extension contributes a commit binding to the group.

  ## Examples

      iex> trie = Minga.Keymap.Bindings.new()
      iex> trie = Minga.Keymap.Bindings.bind(trie, [{?j, 0}], :move_down, "Move cursor down")
      iex> Minga.Keymap.Bindings.children(trie)
      [{{106, 0}, "Move cursor down", :command}]
  """
  @spec children(node_t()) :: [{key(), String.t() | atom(), :command | :group}]
  def children(%Node{} = node) do
    map_children(node, fn
      key, label, :group -> {key, label, :group}
      key, label, {:command, _command} -> {key, label, :command}
    end)
  end

  @doc "Projects each reachable direct child with its display label and direct action."
  @spec map_children(
          node_t(),
          (key(), String.t() | atom(), :group | {:command, atom() | tuple()} -> result)
        ) :: [result]
        when result: var
  def map_children(%Node{children: children}, project) when is_function(project, 3) do
    for {key, child} <- children, reachable?(child) do
      %Node{command: command, description: description} = child

      label =
        cond do
          description != nil -> description
          command != nil -> command
          true -> :prefix
        end

      action = if is_nil(command), do: :group, else: {:command, command}
      project.(key, label, action)
    end
  end

  @spec reachable?(node_t()) :: boolean()
  defp reachable?(%Node{command: command}) when command != nil, do: true

  defp reachable?(%Node{children: children}),
    do: Enum.any?(children, fn {_key, node} -> reachable?(node) end)
end
