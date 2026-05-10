defmodule Api2Web.ErrorHTML do
  use Api2Web, :html

  def render(_template, _assigns), do: "Something went wrong"
end
