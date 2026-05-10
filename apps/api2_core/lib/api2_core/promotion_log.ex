defmodule Api2Core.PromotionLog do
  use Ecto.Schema
  import Ecto.Changeset
  @derive {Jason.Encoder, only: [:table, :from_env, :to_env, :version, :timestamp, :data_snapshot]}

  schema "promotion_logs" do
    field :table, :string
    field :from_env, :string
    field :to_env, :string
    field :version, :string
    field :timestamp, :utc_datetime
    field :data_snapshot, :map
  end

  @doc """
  Builds a changeset for promotion log entries.
  """
  def changeset(log, attrs) do
    log
    |> cast(attrs, [:table, :from_env, :to_env, :version, :timestamp, :data_snapshot])
    |> validate_required([:table, :to_env, :version, :timestamp, :data_snapshot])
  end
end
