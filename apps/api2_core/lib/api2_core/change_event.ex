defmodule Api2Core.ChangeEvent do
  use Ecto.Schema
  import Ecto.Changeset

  @derive {Jason.Encoder, only: [:table, :env, :version, :change_type, :source, :details]}

  schema "change_events" do
    field :table, :string
    field :env, :string
    field :version, :string
    field :change_type, :string
    field :source, :string
    field :details, :map

    timestamps(updated_at: false, type: :utc_datetime)
  end

  @doc """
  Builds a changeset for change tracking events.
  """
  def changeset(event, attrs) do
    event
    |> cast(attrs, [:table, :env, :version, :change_type, :source, :details])
    |> validate_required([:table, :env, :version, :change_type])
  end
end
