; Phoenix HTML template
((sigil
  (sigil_name) @_sigil_name
  (quoted_content) @injection.content)
 (#any-of? @_sigil_name "H" "LVN")
 (#set! injection.language "heex")
 (#set! injection.combined))

; Documentation: `@moduledoc`, `@doc`, `@typedoc` and `@shortdoc` strings are Markdown.
; Escapes and interpolations split a string's content into several nodes. The quoted_start and quoted_end
; fields hold one match to the whole string, so all its pieces are one region. The string and sigil forms
; are two patterns because an alternation between them would split that match again.
; `injection.dedent` (a Minga property) leaves the heredoc indentation of each line out of the region, as
; Elixir strips it, so a doc string inside a nested module is not one indented code block.
(unary_operator
  operator: "@"
  operand: (call
    target: ((identifier) @_identifier
      (#any-of? @_identifier "moduledoc" "typedoc" "shortdoc" "doc"))
    (arguments
      (string
        quoted_start: _
        [
          (quoted_content) @injection.content
          (escape_sequence)
          (interpolation)
        ]+
        quoted_end: _)))
  (#set! injection.language "markdown")
  (#set! injection.dedent))

(unary_operator
  operator: "@"
  operand: (call
    target: ((identifier) @_identifier
      (#any-of? @_identifier "moduledoc" "typedoc" "shortdoc" "doc"))
    (arguments
      (sigil
        quoted_start: _
        [
          (quoted_content) @injection.content
          (escape_sequence)
          (interpolation)
        ]+
        quoted_end: _)))
  (#set! injection.language "markdown")
  (#set! injection.dedent))
