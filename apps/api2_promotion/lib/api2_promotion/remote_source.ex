defmodule Api2Promotion.RemoteSource do
  @moduledoc false

  alias Api2Promotion.Sync

  @spec list_tables(String.t(), String.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_tables(source_db_url, env, version) when is_binary(source_db_url) do
    with {:ok, pid} <- start_conn(source_db_url),
         {:ok, %{rows: rows}} <-
           Postgrex.query(
             pid,
             "SELECT name FROM table_meta WHERE environment = $1 AND version = $2 ORDER BY name",
             [to_string(env), to_string(version)]
           ) do
      tables =
        rows
        |> Enum.map(fn [name] -> name end)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()

      if tables == [] do
        discover_tables(pid, env, version)
      else
        {:ok, tables}
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec list_tables_from_records(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_tables_from_records(source_db_url) when is_binary(source_db_url) do
    with {:ok, pid} <- start_conn(source_db_url),
         {:ok, %{rows: rows}} <-
           Postgrex.query(
             pid,
             "SELECT DISTINCT table_name FROM records WHERE table_name IS NOT NULL ORDER BY table_name",
             []
           ) do
      tables =
        rows
        |> Enum.map(fn [name] -> name end)
        |> Enum.reject(&is_nil/1)
        |> Enum.map(&to_string/1)
        |> Enum.reject(&internal_table?/1)
        |> Enum.uniq()
        |> Enum.sort()

      {:ok, tables}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec export_table(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{columns: [String.t()], rows: [list()]}} | {:error, term()}
  def export_table(source_db_url, table, env, version) when is_binary(source_db_url) do
    with {:ok, pid} <- start_conn(source_db_url),
         {:ok, table_name} <- Sync.build_table_name(table, env, version),
         {:ok, physical_table} <- resolve_physical_table_name(pid, table, env, version, table_name),
         {:ok, result} <- Postgrex.query(pid, "SELECT * FROM #{quote_identifier(physical_table)}", []) do
      {:ok, %{columns: result.columns, rows: result.rows}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp start_conn(source_db_url) do
    with {:ok, opts} <- db_url_to_opts(source_db_url) do
      Postgrex.start_link(opts)
    end
  end

  defp quote_identifier(identifier) when is_binary(identifier) do
    "\"#{String.replace(identifier, "\"", "\"\"")}\""
  end

  defp discover_tables(pid, env, version) do
    suffixes = env_suffix_candidates(env, version)

    sql = """
    SELECT tablename
    FROM pg_catalog.pg_tables
    WHERE schemaname = 'public'
      AND (#{Enum.map_join(1..length(suffixes), " OR ", fn i -> "tablename LIKE $#{i}" end)})
    ORDER BY tablename
    """

    like_params = Enum.map(suffixes, &"%#{&1}")

    case Postgrex.query(pid, sql, like_params) do
      {:ok, %{rows: rows}} ->
        tables =
          rows
          |> Enum.map(fn [tablename] -> tablename end)
          |> Enum.flat_map(fn tablename ->
            Enum.map(suffixes, fn suffix ->
              if String.ends_with?(tablename, suffix) do
                String.trim_trailing(tablename, suffix)
              else
                nil
              end
            end)
          end)
          |> Enum.reject(&(&1 == ""))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort()

        {:ok, tables}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp db_url_to_opts(url) when is_binary(url) do
    uri = URI.parse(url)

    database =
      case uri.path do
        "/" <> db when db != "" -> db
        _ -> nil
      end

    username =
      case uri.userinfo do
        nil -> nil
        userinfo -> userinfo |> String.split(":", parts: 2) |> List.first()
      end

    password =
      case uri.userinfo do
        nil -> nil
        userinfo ->
          case String.split(userinfo, ":", parts: 2) do
            [_user, pass] -> pass
            [_user] -> nil
          end
      end

    if is_nil(uri.host) or is_nil(database) do
      {:error, {:invalid_source_db_url, url}}
    else
      {:ok,
       [
         hostname: uri.host,
         port: uri.port || 5432,
         username: username,
         password: password,
         database: database,
         ssl: uri.scheme == "postgresql+ssl"
      ]}
    end
  end

  defp resolve_physical_table_name(pid, table, env, version, generated_name) do
    candidates =
      ["#{table}", "#{table}_#{env}", "#{table}_#{version}"]
      |> Kernel.++(env_alias_candidates(table, env, version))
      |> Kernel.++([generated_name])
      |> Enum.uniq()

    case Enum.find(candidates, &table_exists?(pid, &1)) do
      nil -> {:error, {:source_table_not_found, candidates}}
      found -> {:ok, found}
    end
  end

  defp env_alias_candidates(table, env, version) do
    case env do
      "staging" -> ["#{table}_dev_#{version}"]
      "production" -> ["#{table}_prod_#{version}"]
      _ -> []
    end
  end

  defp env_suffix_candidates(env, version) do
    case env do
      "staging" -> ["_#{env}_#{version}", "_dev_#{version}"]
      "production" -> ["_#{env}_#{version}", "_prod_#{version}"]
      _ -> ["_#{env}_#{version}"]
    end
  end

  defp table_exists?(pid, table_name) do
    case Postgrex.query(pid, "SELECT to_regclass($1)", ["public.#{table_name}"]) do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  defp internal_table?(name) do
    name in ["schema_migrations", "table_meta", "change_events", "promotion_logs", "records", "documents"] or
      String.starts_with?(name, "oban_")
  end
end
