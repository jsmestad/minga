defmodule MingaEditor.UI.Theme.SlotsTest do
  use ExUnit.Case, async: true

  alias Minga.Design.Tokens
  alias MingaEditor.UI.Theme
  alias MingaEditor.UI.Theme.Slots

  describe "to_color_pairs/1" do
    test "returns a list of {slot_id, color} tuples for a complete theme" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)

      assert is_list(pairs)
      assert Enum.count(pairs) > 30

      # Every entry is a {integer, integer | nil} tuple
      for {slot_id, color} <- pairs do
        assert is_integer(slot_id)
        assert is_nil(color) or is_integer(color)
      end
    end

    test "editor bg/fg map to the correct slot IDs" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      # Slot 0x01 = editor bg, 0x02 = editor fg
      assert pair_map[0x01] == theme.editor.bg
      assert pair_map[0x02] == theme.editor.fg
    end

    test "tree colors map to expected slots" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      assert pair_map[0x03] == theme.tree.bg
      assert pair_map[0x04] == theme.tree.fg
      assert pair_map[0x05] == theme.tree.cursor_bg
      assert pair_map[0x06] == theme.tree.dir_fg
      assert pair_map[0x07] == theme.tree.active_fg
      assert pair_map[0x0A] == theme.tree.separator_fg
    end

    test "tab bar slots are nil when tab_bar is nil" do
      theme = %{MingaEditor.UI.Theme.get!(:doom_one) | tab_bar: nil}
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      # Tab bar slots 0x10-0x17 should all be nil
      for slot <- 0x10..0x17 do
        assert is_nil(pair_map[slot]),
               "expected slot #{inspect(slot)} to be nil when tab_bar is nil"
      end
    end

    test "mode colors use fallback when mode_colors map is empty" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      modeline = %{theme.modeline | mode_colors: %{}}
      theme = %{theme | modeline: modeline}

      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      # With empty mode_colors, all mode colors should fall back to bar_fg/bar_bg
      assert pair_map[0x34] == modeline.bar_bg
      assert pair_map[0x35] == modeline.bar_fg
      assert pair_map[0x36] == modeline.bar_bg
      assert pair_map[0x37] == modeline.bar_fg
      assert pair_map[0x38] == modeline.bar_bg
      assert pair_map[0x39] == modeline.bar_fg
    end

    test "mode colors use theme values when present" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      {normal_fg, normal_bg} = theme.modeline.mode_colors[:normal]
      assert pair_map[0x34] == normal_bg
      assert pair_map[0x35] == normal_fg
    end

    test "popup colors map to expected slots" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      assert pair_map[0x20] == theme.popup.bg
      assert pair_map[0x21] == theme.popup.fg
      assert pair_map[0x22] == theme.popup.border_fg
      assert pair_map[0x23] == theme.popup.sel_bg
      assert pair_map[0x2A] == theme.popup.sel_fg
    end

    test "the alternate surface keeps the modeline background and retired slots stay unused" do
      theme = Theme.get!(:doom_one)
      pair_map = Map.new(Slots.to_color_pairs(theme))

      assert pair_map[0x27] == theme.modeline.bar_bg
      refute Map.has_key?(pair_map, 0x28)
      refute Map.has_key?(pair_map, 0x29)
    end

    test "accent color maps to popup title color instead of tree active color" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      assert pair_map[0x40] == theme.popup.title_fg
      assert pair_map[0x40] != theme.tree.active_fg
    end

    test "accent falls back to modeline filetype color when popup title is nil" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      theme = %{theme | popup: %{theme.popup | title_fg: nil}}
      pair_map = Map.new(Slots.to_color_pairs(theme))

      assert pair_map[0x40] == theme.modeline.filetype_fg
    end

    test "highlight, selection, and fold slots map to expected IDs" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      pair_map = Map.new(pairs)

      assert pair_map[0x59] == theme.editor.highlight_read_bg
      assert pair_map[0x5A] == theme.editor.highlight_write_bg
      assert pair_map[0x5B] == theme.editor.selection_bg
      assert pair_map[0x62] == theme.gutter.fold_fg
    end

    test "all themes define highlight and selection colors (no nils)" do
      for theme_name <- [:doom_one, :catppuccin_mocha, :one_dark, :one_light] do
        theme = MingaEditor.UI.Theme.get!(theme_name)
        pair_map = Map.new(Slots.to_color_pairs(theme))

        assert pair_map[0x59] != nil, "#{theme_name} missing highlight_read_bg"
        assert pair_map[0x5A] != nil, "#{theme_name} missing highlight_write_bg"
        assert pair_map[0x5B] != nil, "#{theme_name} missing selection_bg"
        assert pair_map[0x2A] != nil, "#{theme_name} missing popup_sel_fg"
      end
    end

    test "agent status slots carry the colour role of the state they show" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pair_map = Map.new(Slots.to_color_pairs(theme))

      for {slot, state} <- [
            {0x5C, :waiting},
            {0x5D, :working},
            {0x5E, :working},
            {0x5F, :needs_you},
            {0x60, :done},
            {0x61, :failed}
          ] do
        assert pair_map[slot] == Theme.role_color(theme, Tokens.state_role(state))
      end
    end

    test "agent status needs_you keeps the needs_you role when tab_bar is nil" do
      theme = %{MingaEditor.UI.Theme.get!(:doom_one) | tab_bar: nil}
      pair_map = Map.new(Slots.to_color_pairs(theme))

      assert pair_map[0x5F] == Theme.role_color(theme, :needs_you)
    end

    test "every design token colour role has its slot, carrying the theme's role colour" do
      for theme_name <- [:catppuccin_frappe, :astrodark, :catppuccin_latte] do
        theme = MingaEditor.UI.Theme.get!(theme_name)
        pair_map = Map.new(Slots.to_color_pairs(theme))

        for role <- Tokens.color_roles() do
          slot = Tokens.color_role_slot(role)
          assert slot in 0x70..0x8F
          assert pair_map[slot] == Theme.role_color(theme, role), "#{theme_name} #{role}"
          assert is_integer(pair_map[slot]), "#{theme_name} sends no colour for #{role}"
        end
      end
    end

    test "all slot IDs are unique" do
      theme = MingaEditor.UI.Theme.get!(:doom_one)
      pairs = Slots.to_color_pairs(theme)
      slot_ids = Enum.map(pairs, fn {slot, _} -> slot end)

      assert Enum.count(slot_ids) == Enum.count(Enum.uniq(slot_ids)),
             "duplicate slot IDs found: #{inspect(slot_ids -- Enum.uniq(slot_ids))}"
    end

    test "works with all built-in themes" do
      for theme_name <- [:doom_one, :catppuccin_mocha, :one_dark, :one_light] do
        theme = MingaEditor.UI.Theme.get!(theme_name)
        pairs = Slots.to_color_pairs(theme)
        assert Enum.count(pairs) > 30, "#{theme_name} should produce 30+ color pairs"
      end
    end
  end
end
