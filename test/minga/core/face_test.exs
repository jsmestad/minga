defmodule Minga.Core.FaceTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Face

  doctest Minga.Core.Face

  test "the empty face is the face of an empty style" do
    assert Face.new() == Face.from_style("_", [])
    assert Face.new([]) == Face.from_style("_", [])
    assert Face.new(fg: 0x112233, bold: true) == Face.from_style("_", fg: 0x112233, bold: true)
  end
end
