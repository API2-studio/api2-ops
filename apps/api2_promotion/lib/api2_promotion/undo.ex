defmodule Api2Promotion.Undo do
  @moduledoc """
  Restores a destination table from promotion snapshots.
  """

  import Ecto.Query

  alias Api2Core.{PromotionLog, Repo}
  alias Api2Promotion.Sync
  alias Ecto.Adapters.SQL

  @doc """
  Rolls back a promoted table to the most recent snapshot for `env/version`.
  """
  def rollback(table, env, version) do
    rollback_to(table, env, version, :latest)
  end

  @doc """
  Rolls back a promoted table to a specific snapshot.

  `selector` supports:
  - `:latest`
  - `{:log_id, id}`
  - `{:at, datetime}` where `datetime` is a `DateTime`, `NaiveDateTime`, or ISO8601 string.
  """
  def rollback_to(table, env, version, selector) do
    table = to_string(table)
    env = to_string(env)
    version = to_string(version)

    with {:ok, table_name} <- Sync.build_table_name(table, env, version),
         {:ok, log} <- snapshot_for_selector(table, env, version, selector),
         {:ok, restored_rows} <- restore_snapshot(table_name, table, env, version, log.data_snapshot) do
      {:ok,
       %{
         table: table,
         env: env,
         version: version,
         restored_rows: restored_rows,
         snapshot_at: log.timestamp,
         snapshot_id: log.id
       }}
    end
  end

  defp latest_snapshot(table, env, version) do
    result =
      PromotionLog
      |> where([l], l.table == ^table and l.to_env == ^env and l.version == ^version)
      |> order_by([l], desc: l.timestamp)
      |> limit(1)
      |> Repo.one()

    case result do
      nil -> {:error, :snapshot_not_found}
      log -> {:ok, log}
    end
  end

  defp snapshot_for_selector(table, env, version, :latest),
    do: latest_snapshot(table, env, version)

  defp snapshot_for_selector(table, env, version, {:log_id, id}) when is_integer(id) do
    result =
      PromotionLog
      |> where([l], l.id == ^id and l.table == ^table and l.to_env == ^env and l.version == ^version)
      |> limit(1)
      |> Repo.one()

    case result do
      nil -> {:error, :snapshot_not_found}
      log -> {:ok, log}
    end
  end

  defp snapshot_for_selector(table, env, version, {:at, datetime_selector}) do
    with {:ok, datetime} <- cast_datetime(datetime_selector) do
      result =
        PromotionLog
        |> where(
          [l],
          l.table == ^table and
            l.to_env == ^env and
            l.version == ^version and
            l.timestamp <= ^datetime
        )
        |> order_by([l], [desc: l.timestamp, desc: l.id])
        |> limit(1)
        |> Repo.one()

      case result do
        nil -> {:error, :snapshot_not_found}
        log -> {:ok, log}
      end
    end
  end

  defp snapshot_for_selector(_table, _env, _version, _selector),
    do: {:error, :invalid_selector}

  defp restore_snapshot(table_name, table, env, version, %{columns: _cols, rows: _rows} = snapshot) do
    Repo.transaction(fn ->
      case SQL.query(Repo, "DELETE FROM #{quote_identifier(table_name)}", []) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end

      case Sync.import(snapshot, table, env, version, log_undo: false) do
        {:ok, row_count} -> row_count
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, row_count} -> {:ok, row_count}
      {:error, reason} -> {:error, reason}
    end
  end

  defp restore_snapshot(_table_name, _table, _env, _version, _snapshot),
    do: {:error, :invalid_snapshot}

  defp cast_datetime(%DateTime{} = datetime), do: {:ok, datetime}
  defp cast_datetime(%NaiveDateTime{} = naive), do: DateTime.from_naive(naive, "Etc/UTC")

  defp cast_datetime(datetime) when is_binary(datetime) do
    case DateTime.from_iso8601(datetime) do
      {:ok, parsed, _offset} -> {:ok, parsed}
      {:error, _reason} -> {:error, :invalid_datetime}
    end
  end

  defp cast_datetime(_), do: {:error, :invalid_datetime}

  defp quote_identifier(identifier) when is_binary(identifier) do
    "\"#{String.replace(identifier, "\"", "\"\"")}\""
  end
end
