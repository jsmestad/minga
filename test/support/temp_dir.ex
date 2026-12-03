defmodule Minga.Test.TempDir do
  @moduledoc """
  A per-test directory on the system's temporary filesystem.

  Use it for fixtures that do durable writes so their cost does not depend on the checkout's filesystem. Like ExUnit's `:tmp_dir`, each test gets its own directory; this one is removed when the test exits.
  """

  @spec create!() :: Path.t()
  def create! do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(System.tmp_dir!(), "minga-test-case-#{suffix}")
    File.mkdir!(path)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    File.chmod!(path, 0o700)
    path
  end
end
