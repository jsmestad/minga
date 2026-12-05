defmodule MingaEditor.FocusTreeLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.FocusTree
  alias MingaEditor.FocusTree.Node, as: TreeNode

  @moduletag timeout: 120_000

  laws "a pointer path belongs to the visible split, including its half-open edges" do
    cutoff_impls(Enumerable, except: [List])
    cutoff(&Kernel.inspect/1)
    cutoff(&IO.warn/1)
    cutoff(&Range.to_list/1)
    cutoff(&Enum.take_every_list/3)

    @depth_proof ~LEAN"""
    refine ⟨32, ?_⟩
    intro depth h
    obtain ⟨extra, rfl⟩ := Nat.exists_eq_add_of_le h
    rw [Nat.add_comm]
    rfl
    """

    law(left_content_edge(),
      expects:
        paths(split_tree(), 5, 39) === {
          [{:buffer_content, 1}, {:window, 1}, :editor_area, :viewport],
          [{:buffer_content, 1}, {:window, 1}, :editor_area, :viewport]
        },
      proof: @depth_proof
    )

    law(separator(),
      expects: paths(split_tree(), 5, 40) === {[:editor_area, :viewport], []},
      proof: @depth_proof
    )

    law(right_content_edge(),
      expects:
        paths(split_tree(), 5, 41) === {
          [{:buffer_content, 2}, {:window, 2}, :editor_area, :viewport],
          [{:buffer_content, 2}, {:window, 2}, :editor_area, :viewport]
        },
      proof: @depth_proof
    )

    law(upper_non_scrollable_overlay_shields_wheel(),
      expects: paths(overlaid_tree(), 8, 41) === {[:signature_help, :viewport], []},
      proof: @depth_proof
    )

    law(lower_overlay_outside_upper_bounds(),
      expects:
        paths(overlaid_tree(), 7, 41) === {
          [:hover_popup, :viewport],
          [:hover_popup, :viewport]
        },
      proof: @depth_proof
    )

    law(modal_backdrop_shields_both_splits(),
      expects:
        {paths(modal_tree(), 5, 20), paths(modal_tree(), 5, 60)} === {
          {[:picker_backdrop, :viewport], [:picker_backdrop, :viewport]},
          {[:picker_backdrop, :viewport], [:picker_backdrop, :viewport]}
        },
      proof: @depth_proof
    )

    law(modal_content_bubbles_to_backdrop_only(),
      expects:
        paths(modal_tree(), 8, 20) === {
          [:picker, :picker_backdrop, :viewport],
          [:picker, :picker_backdrop, :viewport]
        },
      proof: @depth_proof
    )
  end

  # Concrete 80x24 geometry of a two-pane layout, with a one-cell divider. IDs
  # and scrollability match the production focus-tree builders. This isolates
  # traversal; the layout builder and frame cache are not part of these laws.
  defp split_tree do
    %TreeNode{
      id: :viewport,
      content_type: :viewport,
      rect: {0, 0, 80, 24},
      children: [
        %TreeNode{id: :tab_bar, content_type: :tab_bar, rect: {0, 0, 80, 1}},
        %TreeNode{
          id: :editor_area,
          content_type: :editor_area,
          rect: {1, 0, 80, 21},
          children: [window(1, {1, 0, 40, 21}), window(2, {1, 41, 39, 21})]
        },
        %TreeNode{id: :status_bar, content_type: :status_bar, rect: {22, 0, 80, 1}},
        %TreeNode{id: :minibuffer, content_type: :minibuffer, rect: {23, 0, 80, 1}}
      ]
    }
  end

  defp window(id, rect) do
    %TreeNode{
      id: {:window, id},
      content_type: :window,
      rect: rect,
      ref: id,
      children: [
        %TreeNode{
          id: {:buffer_content, id},
          content_type: :buffer_content,
          rect: rect,
          ref: id,
          scrollable?: true
        }
      ]
    }
  end

  defp overlaid_tree do
    tree = split_tree()

    %{
      tree
      | children:
          tree.children ++
            [
              %TreeNode{
                id: :hover_popup,
                content_type: :hover_popup,
                rect: {6, 30, 30, 8},
                scrollable?: true
              },
              %TreeNode{id: :signature_help, content_type: :signature_help, rect: {8, 40, 25, 2}}
            ]
    }
  end

  defp modal_tree do
    tree = split_tree()

    %{
      tree
      | children:
          tree.children ++
            [
              %TreeNode{
                id: :picker_backdrop,
                content_type: :picker_backdrop,
                rect: tree.rect,
                scrollable?: true,
                children: [
                  %TreeNode{
                    id: :picker,
                    content_type: :picker,
                    rect: {8, 20, 40, 8},
                    scrollable?: true
                  }
                ]
              }
            ]
    }
  end

  defp paths(tree, row, col) do
    {ids(FocusTree.hit_path(tree, row, col)), ids(FocusTree.scroll_path(tree, row, col))}
  end

  defp ids([]), do: []
  defp ids([%TreeNode{id: id} | rest]), do: [id | ids(rest)]
end
