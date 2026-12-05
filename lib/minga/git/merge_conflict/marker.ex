defmodule Minga.Git.MergeConflict.Marker do
  @moduledoc "Classifies Git merge conflict marker lines independently of their surrounding content."

  @type kind :: :start | :base | :separator | :end
  @type t :: {kind(), pos_integer(), String.t()}

  @doc "Classifies a complete marker line, retaining its width and untrimmed label."
  @spec classify(String.t()) :: t() | nil
  def classify("<<<<<<<" <> rest), do: suffix(:start, ?<, rest, 7)
  def classify("|||||||" <> rest), do: suffix(:base, ?|, rest, 7)
  def classify("=======" <> rest), do: suffix(:separator, ?=, rest, 7)
  def classify(">>>>>>>" <> rest), do: suffix(:end, ?>, rest, 7)
  def classify(_line), do: nil

  @spec suffix(kind(), byte(), binary(), pos_integer()) :: t() | nil
  defp suffix(kind, char, <<char, rest::binary>>, width),
    do: suffix(kind, char, rest, width + 1)

  defp suffix(kind, _char, rest, width) when rest in ["", "\r"],
    do: {kind, width, ""}

  defp suffix(kind, _char, " " <> label, width) when kind != :separator,
    do: {kind, width, label}

  defp suffix(_kind, _char, _rest, _width), do: nil
end
