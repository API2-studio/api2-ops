defmodule Api2Promotion.Versioning do
  @moduledoc """
  Creates new environment versions by cloning versioned tables and metadata.
  """

  import Ecto.Query

  alias Api2Core.{Repo, TableMeta}
  alias Ecto.Adapters.SQL

  @identifier_regex ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Creates `to_version` from `from_version` for an environment.

  Options:
  - `:tables` list of logical table names; defaults to all tables in `table_meta` for `from_version`.
  - `:copy_data` boolean; defaults to `true`.
  - `:if_exists` one of `:error | :replace | :skip`; defaults to `:error`.
  - `:schema` database schema name; defaults to `"public"`.
  """
  def create_version(env, from_version, to_version, opts \\ []) do
    env = to_string(env)
    from_version = to_string(from_version)
    to_version = to_string(to_version)

    if from_version == to_version do
      {:error, :same_version}
    else
      with {:ok, schema} <- validate_identifier(Keyword.get(opts, :schema, "public")),
           {:ok, if_exists} <- validate_if_exists(Keyword.get(opts, :if_exists, :error)),
           {:ok, tables} <- resolve_tables(env, from_version, opts) do
        copy_data = Keyword.get(opts, :copy_data, true)

        Repo.transaction(fn ->
          Enum.reduce_while(tables, %{created: [], skipped: []}, fn table, acc ->
            case clone_table(schema, table, env, from_version, to_version, copy_data, if_exists) do
              {:ok, :created} ->
                register_table_meta(table, env, to_version)
                {:cont, %{acc | created: [table | acc.created]}}

              {:ok, :skipped} ->
                register_table_meta(table, env, to_version)
                {:cont, %{acc | skipped: [table | acc.skipped]}}

              {:error, reason} ->
                Repo.rollback({:table_clone_failed, table, reason})
            end
          end)
        end)
        |> case do
          {:ok, summary} ->
            {:ok,
             %{
               env: env,
               from_version: from_version,
               to_version: to_version,
               created: Enum.reverse(summary.created),
               skipped: Enum.reverse(summary.skipped)
             }}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  defp resolve_tables(env, from_version, opts) do
    source_tables =
      case TableMeta.tables_for_env_version(env, from_version) do
        [] -> TableMeta.discover_tables_for_env_version(env, from_version)
        tables -> tables
      end

    requested = Keyword.get(opts, :tables)

    tables =
      cond do
        is_list(requested) ->
          requested
          |> Enum.map(&to_string/1)
          |> TableMeta.sanitize_table_names()
          |> Enum.filter(&(&1 in source_tables))

        requested == nil ->
          source_tables

        true ->
          []
      end

    if tables == [] do
      {:error, :no_tables_for_source_version}
    else
      validate_table_names(tables)
    end
  end

  defp validate_table_names(tables) do
    if Enum.all?(tables, &String.match?(&1, @identifier_regex)) do
      {:ok, tables}
    else
      {:error, :invalid_table_name}
    end
  end

  defp clone_table(schema, table, env, from_version, to_version, copy_data, if_exists) do
    source_name = "#{table}_#{env}_#{from_version}"
    target_name = "#{table}_#{env}_#{to_version}"
    source_candidates =
      [source_name]
      |> Kernel.++(env_alias_candidates(table, env, from_version))
      |> Kernel.++(["#{table}_#{from_version}", "#{table}_#{env}", "#{table}"])
      |> Enum.uniq()

    source_qualified = resolve_source_table(schema, source_candidates)
    target_qualified = qualified(schema, target_name)

    with {:ok, source_qualified} <- source_qualified do
      if table_exists?(target_qualified) do
        handle_existing_target(if_exists, target_qualified, source_qualified, copy_data)
      else
        create_and_copy(target_qualified, source_qualified, copy_data)
      end
    end
  end

  defp handle_existing_target(:error, _target, _source, _copy_data),
    do: {:error, :target_table_exists}

  defp handle_existing_target(:skip, _target, _source, _copy_data),
    do: {:ok, :skipped}

  defp handle_existing_target(:replace, target_qualified, source_qualified, copy_data) do
    with {:ok, _} <- SQL.query(Repo, "DROP TABLE #{target_qualified} CASCADE", []),
         {:ok, :created} <- create_and_copy(target_qualified, source_qualified, copy_data) do
      {:ok, :created}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_and_copy(target_qualified, source_qualified, copy_data) do
    with {:ok, _} <-
           SQL.query(
             Repo,
             "CREATE TABLE #{target_qualified} (LIKE #{source_qualified} INCLUDING ALL)",
             []
           ),
         :ok <- maybe_copy_data(target_qualified, source_qualified, copy_data) do
      {:ok, :created}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_copy_data(_target, _source, false), do: :ok

  defp maybe_copy_data(target_qualified, source_qualified, true) do
    case SQL.query(Repo, "INSERT INTO #{target_qualified} SELECT * FROM #{source_qualified}", []) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp register_table_meta(table, env, version) do
    table = TableMeta.canonical_table_name(to_string(table))

    exists? =
      TableMeta
      |> where([t], t.name == ^table and t.environment == ^env and t.version == ^version)
      |> select([t], count(t.name))
      |> Repo.one()

    if exists? > 0 do
      :ok
    else
      case SQL.query(
             Repo,
             "INSERT INTO table_meta (name, environment, version) VALUES ($1, $2, $3)",
             [table, env, version]
           ) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback({:table_meta_insert_failed, table, reason})
      end
    end
  end

  defp table_exists?(qualified_name) do
    case SQL.query(Repo, "SELECT to_regclass($1)", [qualified_name]) do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  defp validate_if_exists(value) when value in [:error, :replace, :skip], do: {:ok, value}
  defp validate_if_exists(_), do: {:error, :invalid_if_exists}

  defp validate_identifier(value) when is_binary(value) and value != "" do
    if String.match?(value, @identifier_regex) do
      {:ok, value}
    else
      {:error, :invalid_identifier}
    end
  end

  defp validate_identifier(_), do: {:error, :invalid_identifier}

  defp quote_identifier(identifier), do: "\"#{String.replace(identifier, "\"", "\"\"")}\""
  defp qualified(schema, table), do: "#{quote_identifier(schema)}.#{quote_identifier(table)}"

  defp resolve_source_table(schema, candidates) do
    case Enum.find(candidates, fn candidate -> table_exists?(qualified(schema, candidate)) end) do
      nil -> {:error, {:source_table_not_found, candidates}}
      found -> {:ok, qualified(schema, found)}
    end
  end

  defp env_alias_candidates(table, env, version) do
    case env do
      "staging" -> ["#{table}_dev_#{version}"]
      "production" -> ["#{table}_prod_#{version}"]
      _ -> []
    end
  end
end
