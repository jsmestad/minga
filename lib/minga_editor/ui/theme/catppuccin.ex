defmodule MingaEditor.UI.Theme.Catppuccin do
  @moduledoc """
  Shared palette and theme builder for the Catppuccin theme family.

  Catppuccin is a community-driven pastel theme with four flavors:
  Latte (light), Frappe, Macchiato, and Mocha (darkest).
  Palette values sourced from https://github.com/catppuccin/catppuccin.

  Catppuccin recommends overlay2 at 20% to 30% opacity for selection backgrounds. Minga theme colors are opaque RGB values, so this builder uses surface2 as the solid selection approximation.
  """

  alias Minga.Core.Face
  alias MingaEditor.UI.Theme.Builder
  alias MingaEditor.UI.Theme.Palette

  @latte_accent_ink 0x1650C0

  @doc "Builds a full `MingaEditor.UI.Theme.t()` struct from a Catppuccin palette map."
  @spec build(atom(), map()) :: MingaEditor.UI.Theme.t()
  def build(name, p) do
    # Agent headings and REVIEW annotations keep the original mauve, independently of syntax contrast.
    overrides =
      Map.merge(overrides(name, p), %{
        syntax: syntax(p),
        agent: %{heading1_fg: p.mauve},
        hl_todo: %{review: Face.new(fg: p.mauve, bold: true)}
      })

    Builder.from_palette(name, palette(name, p), overrides)
  end

  @spec palette(atom(), map()) :: Palette.t()
  defp palette(name, p) do
    %{
      variant: variant(name),
      bg: p.base,
      fg: p.text,
      surface: p.surface0,
      overlay: p.mantle,
      muted: p.overlay1,
      subtle: p.surface1,
      accent: p.blue,
      highlight: p.blue,
      selection_bg: p.surface2,
      error: p.red,
      warning: p.yellow,
      info: p.teal,
      success: p.green,
      match: p.teal,
      link: p.blue,
      border: p.overlay1,
      contrast_fg: p.base,
      builtin: p.red,
      functions: p.blue,
      keywords: p.mauve,
      methods: p.blue,
      operators: p.sky,
      constants: p.peach,
      strings: p.green,
      numbers: p.peach,
      type: p.yellow,
      variables: p.text,
      comments: p.overlay2,
      minga: p.mauve,
      needs_you: p.peach,
      done: p.green,
      waiting: p.overlay1,
      group: p.lavender
    }
    |> Map.merge(contrast_fixes(name))
    |> Palette.new()
  end

  # Latte is the light flavour, where several Catppuccin hues miss the contrast targets in docs/design/themes.md against `base`. These darker values keep each hue and reach 3:1 for glyphs (needs_you, warning, waiting, done) and 4.5:1 for group labels on popups.
  @spec contrast_fixes(atom()) :: map()
  defp contrast_fixes(:catppuccin_latte) do
    %{
      needs_you: 0xD35400,
      warning: 0xA86D10,
      waiting: 0x7C7F93,
      done: 0x388E25,
      group: @latte_accent_ink,
      keywords: 0x582591,
      type: 0x633505
    }
  end

  # Both editor frontends draw Visual selection behind the original syntax ink.
  defp contrast_fixes(:catppuccin_frappe), do: %{keywords: 0xF5E6FF}

  defp contrast_fixes(_name), do: %{}

  @spec variant(atom()) :: Palette.variant()
  defp variant(:catppuccin_latte), do: :light
  defp variant(_name), do: :dark

  # Line numbers are secondary text, so they need 4.5:1 against `base`.
  # overlay2 reaches it on the dark flavours and subtext1 on Latte.
  # Latte's popup and pane borders also move to overlay2 to reach 3:1.
  # The fold mark uses the line-number colour: overlay1 misses the 3:1 glyph target on Latte's `base` and on
  # Frappé's cursor line, where the open-fold mark is drawn.
  # Severity roles also paint text in the modeline and over the terminal cursor line.
  @spec overrides(atom(), map()) :: map()
  defp overrides(:catppuccin_latte, p) do
    %{
      gutter: %{
        current_fg: @latte_accent_ink,
        fg: p.subtext1,
        fold_fg: p.subtext1,
        error_fg: 0xA80F2F,
        warning_fg: 0x694104
      },
      popup: %{border_fg: p.overlay2},
      editor: %{split_border_fg: p.overlay2},
      modeline: %{mode_colors: %{normal: {p.base, @latte_accent_ink}}}
    }
  end

  defp overrides(name, p) do
    gutter = %{current_fg: p.lavender, fg: p.overlay2, fold_fg: p.overlay2}
    gutter = if name == :catppuccin_frappe, do: Map.put(gutter, :error_fg, 0xF8ADB0), else: gutter

    %{gutter: gutter}
  end

  @spec syntax(map()) :: MingaEditor.UI.Theme.syntax()
  defp syntax(p) do
    %{
      "string.special.regex" => [fg: p.pink],
      "string.escape" => [fg: p.pink],
      "string.regex" => [fg: p.pink],
      "character" => [fg: p.red],
      "variable.parameter" => [fg: p.maroon],
      "variable.member" => [fg: p.blue],
      "parameter" => [fg: p.maroon],
      "field" => [fg: p.blue],
      "attribute" => [fg: p.yellow],
      "property" => [fg: p.blue],
      "tag.attribute" => [fg: p.yellow],
      "escape" => [fg: p.pink],
      "constructor" => [fg: p.sapphire, bold: true]
    }
  end
end
