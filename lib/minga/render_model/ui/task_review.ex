defmodule Minga.RenderModel.UI.TaskReview do
  @moduledoc """
  Semantic document for the mounted Review pane. Logical lines and UTF-8 byte ranges refer to the same committed window content; they do not confer decision authority. An opaque document generation names the resident nodes, and a separate offer names the exact decision shown.
  """

  @type role :: atom() | {:state, Minga.Design.Tokens.state_id()}
  @type field :: %{
          text: String.t(),
          role: role(),
          range: {non_neg_integer(), non_neg_integer()},
          action: nil | {:select, term()} | {:disclose, term()} | {:command, atom()},
          requires_current?: boolean()
        }
  @type review_node :: %{
          id: tuple(),
          parent: tuple() | nil,
          kind: atom(),
          line: non_neg_integer(),
          fields: [field()],
          data: map()
        }
  @type t :: %__MODULE__{
          window_id: non_neg_integer(),
          generation: non_neg_integer(),
          offer: non_neg_integer(),
          selected_line: non_neg_integer() | nil,
          closed_groups: [non_neg_integer()],
          expandable_groups: map(),
          nodes: [review_node()]
        }

  defstruct window_id: 0,
            generation: 0,
            offer: 0,
            selected_line: nil,
            closed_groups: [],
            expandable_groups: %{},
            nodes: []
end
