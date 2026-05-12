defmodule Api2Promotion.ChangeTracker do
  @moduledoc """
  Tracks data-change events per table/environment/version and compares environment drift.
  """

  import Ecto.Query

  alias Api2Core.{ChangeEvent, Repo, TableMeta}
  alias Ecto.Adapters.SQL

  @doc """
  Records a change event for `table/env/version`.

  Options:
  - `:change_type` (default: `"manual"`)
  - `:source` (default: `"api2_promotion"`)
  - `:details` (default: `%{}`)
  """
  def record_change(table, env, version, opts \\ []) do
    attrs = %{
      table: to_string(table),
      env: to_string(env),
      version: to_string(version),
      change_type: opts |> Keyword.get(:change_type, "manual") |> to_string(),
      source: opts |> Keyword.get(:source, "api2_promotion") |> to_string(),
      details: Keyword.get(opts, :details, %{})
    }

    %ChangeEvent{}
    |> ChangeEvent.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Compares two environments for a version and reports which side is ahead per table.
  """
  def env_status(left_env, right_env, version) do
    left_env = to_string(left_env)
    right_env = to_string(right_env)
    version = to_string(version)

    tables =
      (tables_for_env(left_env, version) ++
         tables_for_env(right_env, version))
      |> Enum.uniq()
      |> Enum.sort()

    comparisons =
      Enum.map(tables, fn table ->
        left = event_summary(table, left_env, version)
        right = event_summary(table, right_env, version)

        %{
          table: table,
          left: left,
          right: right,
          ahead: ahead_env(left_env, left, right_env, right)
        }
      end)

    {:ok,
     %{
       version: version,
       left_env: left_env,
       right_env: right_env,
       tables: comparisons
     }}
  end

  defp event_summary(table, env, version) do
    presence = table_presence(table, env, version)

    case records_summary(table, env, version) do
      {:ok, summary} ->
        Map.merge(summary, presence)

      _ ->
        stats =
          ChangeEvent
          |> where([e], e.table == ^table and e.env == ^env and e.version == ^version)
          |> select([e], %{count: count(e.id), last_change_at: max(e.inserted_at)})
          |> Repo.one()

        %{
          changes: stats.count || 0,
          last_change_at: stats.last_change_at,
          table_exists: presence.table_exists,
          table_row_count: presence.table_row_count
        }
    end
  end

  defp ahead_env(left_env, left, right_env, right) do
    cond do
      left.table_exists && !right.table_exists ->
        left_env

      right.table_exists && !left.table_exists ->
        right_env

      left.last_change_at && right.last_change_at && DateTime.compare(left.last_change_at, right.last_change_at) == :gt ->
        left_env

      left.last_change_at && right.last_change_at && DateTime.compare(left.last_change_at, right.last_change_at) == :lt ->
        right_env

      left.changes > right.changes ->
        left_env

      right.changes > left.changes ->
        right_env

      left.table_row_count > right.table_row_count ->
        left_env

      right.table_row_count > left.table_row_count ->
        right_env

      true ->
        "even"
    end
  end

  defp table_presence(table, env, version) do
    candidates = candidate_table_names(table, env, version)

    case Enum.find(candidates, &table_exists?/1) do
      nil ->
        %{table_exists: false, table_row_count: 0}

      table_name ->
        %{table_exists: true, table_row_count: table_row_count(table_name)}
    end
  end

  defp candidate_table_names(table, env, version) do
    table = to_string(table)
    env = to_string(env)
    version = to_string(version)

    ["#{table}_#{env}_#{version}"]
    |> Kernel.++(env_alias_candidates(table, env, version))
    |> Kernel.++(["#{table}_#{env}", "#{table}_#{version}", "#{table}"])
    |> Enum.uniq()
  end

  defp env_alias_candidates(table, env, version) do
    case env do
      "staging" -> ["#{table}_dev_#{version}"]
      "production" -> ["#{table}_prod_#{version}"]
      _ -> []
    end
  end

  defp table_exists?(table_name) do
    case SQL.query(Repo, "SELECT to_regclass($1)", ["public.#{table_name}"]) do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  defp table_row_count(table_name) do
    sql = "SELECT COUNT(*) FROM #{quote_identifier(table_name)}"

    case SQL.query(Repo, sql, []) do
      {:ok, %{rows: [[count]]}} when is_integer(count) -> count
      _ -> 0
    end
  end

  defp tables_for_env(env, version) do
    from_meta = TableMeta.tables_for_env_version(env, version)
    from_catalog = TableMeta.catalog_tables()
    from_discovery = TableMeta.discover_tables_for_env_version(env, version)
    from_records = records_tables(env, version)

    TableMeta.sanitize_table_names(from_meta ++ from_catalog ++ from_discovery ++ from_records)
  end

  defp records_tables(env, version) do
    with {:ok, columns} <- records_columns(),
         {:ok, table_col} <- pick_column(columns, ["table", "table_name", "entity", "source_table"]),
         {:ok, env_col} <- pick_optional_column(columns, ["env", "environment"]),
         {:ok, version_col} <- pick_optional_column(columns, ["version"]),
         {:ok, {sql, params}} <- build_records_tables_sql(table_col, env_col, version_col, env, version),
         {:ok, %{rows: rows}} <- SQL.query(Repo, sql, params) do
      rows
      |> Enum.map(fn [name] -> name end)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)
    else
      _ -> []
    end
  end

  defp records_summary(table, env, version) do
    with {:ok, columns} <- records_columns(),
         {:ok, table_col} <- pick_column(columns, ["table", "table_name", "entity", "source_table"]),
         {:ok, env_col} <- pick_optional_column(columns, ["env", "environment"]),
         {:ok, version_col} <- pick_optional_column(columns, ["version"]),
         {:ok, ts_col} <- pick_optional_column(columns, ["inserted_at", "created_at", "updated_at", "timestamp", "occurred_at", "event_at"]),
         {:ok, {sql, params}} <- build_records_summary_sql(table_col, env_col, version_col, ts_col, table, env, version),
         {:ok, %{rows: [[count_value, max_ts]]}} <- SQL.query(Repo, sql, params) do
      {:ok, %{changes: count_value || 0, last_change_at: normalize_timestamp(max_ts)}}
    else
      _ -> {:error, :records_unavailable}
    end
  end

  defp records_columns do
    sql = """
    SELECT column_name
    FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'records'
    """

    case SQL.query(Repo, sql, []) do
      {:ok, %{rows: rows}} -> {:ok, MapSet.new(Enum.map(rows, fn [c] -> c end))}
      {:error, _reason} -> {:error, :records_missing}
    end
  end

  defp pick_column(columns, candidates) do
    case Enum.find(candidates, &MapSet.member?(columns, &1)) do
      nil -> {:error, :missing_column}
      found -> {:ok, found}
    end
  end

  defp pick_optional_column(columns, candidates) do
    case Enum.find(candidates, &MapSet.member?(columns, &1)) do
      nil -> {:ok, nil}
      found -> {:ok, found}
    end
  end

  defp build_records_summary_sql(table_col, env_col, version_col, nil, table, env, version) do
    {clauses, params} = records_where_clauses(table_col, env_col, version_col, table, env, version)

    {:ok,
     {"SELECT COUNT(*), NULL FROM records WHERE " <> Enum.join(clauses, " AND "),
      params}}
  end

  defp build_records_summary_sql(table_col, env_col, version_col, ts_col, table, env, version) do
    {clauses, params} = records_where_clauses(table_col, env_col, version_col, table, env, version)

    {:ok,
     {"SELECT COUNT(*), MAX(#{quote_identifier(ts_col)}) FROM records WHERE " <> Enum.join(clauses, " AND "),
      params}}
  end

  defp records_where_clauses(table_col, env_col, version_col, table, env, version) do
    base_clauses = ["#{quote_identifier(table_col)} = $1"]
    base_params = [to_string(table)]
    {clauses, params, idx} = {base_clauses, base_params, 2}

    {clauses, params, idx} =
      if is_binary(env_col) do
        {clauses ++ ["#{quote_identifier(env_col)} = $#{idx}"], params ++ [to_string(env)], idx + 1}
      else
        {clauses, params, idx}
      end

    {clauses, params, _idx} =
      if is_binary(version_col) do
        {clauses ++ ["#{quote_identifier(version_col)} = $#{idx}"], params ++ [to_string(version)], idx + 1}
      else
        {clauses, params, idx}
      end

    {clauses, params}
  end

  defp build_records_tables_sql(table_col, env_col, version_col, env, version) do
    base_clauses = ["#{quote_identifier(table_col)} IS NOT NULL"]
    base_params = []
    {clauses, params, idx} = {base_clauses, base_params, 1}

    {clauses, params, idx} =
      if is_binary(env_col) do
        {clauses ++ ["#{quote_identifier(env_col)} = $#{idx}"], params ++ [to_string(env)], idx + 1}
      else
        {clauses, params, idx}
      end

    {clauses, params, _idx} =
      if is_binary(version_col) do
        {clauses ++ ["#{quote_identifier(version_col)} = $#{idx}"], params ++ [to_string(version)], idx + 1}
      else
        {clauses, params, idx}
      end

    {:ok,
     {"SELECT DISTINCT #{quote_identifier(table_col)} FROM records WHERE " <> Enum.join(clauses, " AND "),
      params}}
  end

  defp normalize_timestamp(%DateTime{} = dt), do: dt

  defp normalize_timestamp(%NaiveDateTime{} = ndt) do
    DateTime.from_naive!(ndt, "Etc/UTC")
  end

  defp normalize_timestamp(_), do: nil

  defp quote_identifier(identifier), do: "\"#{String.replace(identifier, "\"", "\"\"")}\""
end
