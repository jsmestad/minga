defmodule MingaEditor.ConfigCompletionAcceptanceTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options

  for {source, keys, expected, option, filetype, value} <- [
        {"  set :, 4", "f:atab_w", "  set :tab_width, 4", :tab_width, nil, 4},
        {"set :line_numbers, :", "Arel", "set :line_numbers, :relative", :line_numbers, nil,
         :relative},
        {"  set :line_numbers,  ", "Arel", "  set :line_numbers,  :relative", :line_numbers, nil,
         :relative},
        {"set :line_numbers, ", "A:rel", "set :line_numbers, :relative", :line_numbers, nil,
         :relative},
        {"set :theme, :", "Adoom_one", "set :theme, :doom_one", :theme, nil, :doom_one},
        {"set :theme, ", "Adoom_one", "set :theme, :doom_one", :theme, nil, :doom_one},
        {"for_filetype :, tab_width: 4", "f:aelix", "for_filetype :elixir, tab_width: 4",
         :tab_width, :elixir, 4},
        {"set :autopair, ", "Afal", "set :autopair, false", :autopair, nil, false},
        {"set :autopair, :", "Afal", "set :autopair, false", :autopair, nil, false}
      ] do
    @tag :tmp_dir
    test "accepting completion from #{inspect(source)} with #{inspect(keys)}", %{tmp_dir: root} do
      path = Path.join(root, ".minga.exs")
      File.write!(path, unquote(source))
      ctx = start_editor(unquote(source), file_path: path, project_root: root)

      send_keys_sync(ctx, unquote(keys))
      assert completion_visible?(ctx)
      send_key_sync(ctx, 13)

      actual = buffer_content(ctx)
      assert actual == unquote(expected)

      # Evaluate the resulting expression with the same DSL the loader uses,
      # against a private options registry rather than the running editor's.
      options = start_supervised!({Options, name: nil})
      Process.put(:minga_config_options, options)
      assert {:ok, _binding} = Code.eval_string("use Minga.Config\n" <> actual, [], file: path)

      assert Options.get_for_filetype(options, unquote(option), unquote(filetype)) ==
               unquote(value)
    end
  end
end
