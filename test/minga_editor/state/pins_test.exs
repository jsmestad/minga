defmodule MingaEditor.State.PinsTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Pins

  defp pinned(paths), do: Pins.restore("/p", paths)

  describe "toggle/2" do
    test "pins a file at the first free slot" do
      assert {:pinned, 1, pins} = Pins.toggle(Pins.new("/p"), "/p/a.ex")
      assert {:pinned, 2, pins} = Pins.toggle(pins, "/p/b.ex")
      assert Pins.paths(pins) == ["/p/a.ex", "/p/b.ex"]
    end

    test "unpinning closes the gap, so later pins move up one slot" do
      pins = pinned(["/p/a.ex", "/p/b.ex", "/p/c.ex"])

      assert {:unpinned, pins} = Pins.toggle(pins, "/p/a.ex")
      assert Pins.paths(pins) == ["/p/b.ex", "/p/c.ex"]
      assert Pins.slot(pins, "/p/c.ex") == 2
    end

    test "a fifth pin is refused and nothing changes" do
      pins = pinned(["/p/1", "/p/2", "/p/3", "/p/4"])

      assert {:full, ^pins} = Pins.toggle(pins, "/p/5")
    end

    test "a pinned file is unpinned even when every slot is taken" do
      pins = pinned(["/p/1", "/p/2", "/p/3", "/p/4"])

      assert {:unpinned, pins} = Pins.toggle(pins, "/p/4")
      assert Pins.paths(pins) == ["/p/1", "/p/2", "/p/3"]
    end
  end

  describe "at/2 and slot/2" do
    test "slots count from one and an empty slot is nil" do
      pins = pinned(["/p/a.ex", "/p/b.ex"])

      assert Pins.at(pins, 1) == "/p/a.ex"
      assert Pins.at(pins, 2) == "/p/b.ex"
      assert Pins.at(pins, 3) == nil
      assert Pins.slot(pins, "/p/b.ex") == 2
      assert Pins.slot(pins, "/p/nope.ex") == nil
      assert Pins.pinned?(pins, "/p/a.ex")
      refute Pins.pinned?(pins, "/p/nope.ex")
    end
  end

  describe "restore/2" do
    test "keeps the first four distinct paths and drops what is not a path" do
      saved = ["/p/1", "/p/1", 7, "", nil, "/p/2", "/p/3", "/p/4", "/p/5"]

      assert Pins.paths(Pins.restore("/p", saved)) == ["/p/1", "/p/2", "/p/3", "/p/4"]
    end

    test "a snapshot without pins restores none" do
      for saved <- [nil, %{}, "x"] do
        assert Pins.paths(Pins.restore("/p", saved)) == []
      end
    end
  end

  describe "for_project/3" do
    test "the same project keeps its pins" do
      pins = pinned(["/p/a.ex"])

      assert Pins.for_project(pins, "/p", ["/p/saved.ex"]) == pins
    end

    test "another project starts from its own saved pins" do
      pins = pinned(["/p/a.ex"])

      assert %Pins{root: "/q", paths: ["/q/b.ex"]} = Pins.for_project(pins, "/q", ["/q/b.ex"])
      assert %Pins{root: nil, paths: []} = Pins.for_project(pins, nil, nil)
    end
  end
end
