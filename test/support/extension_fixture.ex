defmodule Minga.Test.ExtensionFixture do
  @moduledoc false

  @doc "Makes trusted test source available for ordinary module-source admission."
  @spec resident!(String.t()) :: module()
  def resident!(source) do
    [{module, _bytecode}] = Code.compile_string(source)
    application = :"minga_test_extension_#{System.unique_integer([:positive])}"

    ExUnit.Callbacks.on_exit(fn ->
      _ = Application.stop(application)
      _ = Application.unload(application)
      :code.delete(module)
      :code.purge(module)
    end)

    spec =
      {:application, application,
       [
         description: ~c"Extension test fixture",
         vsn: ~c"1",
         modules: [module],
         applications: [:kernel, :stdlib]
       ]}

    :ok = :application.load(spec)

    {:ok, _started} = Application.ensure_all_started(application)
    module
  end
end
