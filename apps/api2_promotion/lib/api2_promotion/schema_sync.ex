defmodule Api2Promotion.SchemaSync do
  @moduledoc """
  Best-effort PostgreSQL schema synchronization for versioned promotion tables.

  Exports source table DDL (columns, constraints, indexes, trigger functions, triggers)
  and applies it on the destination prior to data import.
  """

  alias Api2Core.Repo
  alias Api2Promotion.Sync
  alias Ecto.Adapters.SQL

  @doc """
  Exports schema DDL for a logical table/env/version from the local node.
  """
  def export_table_schema(table, env, version, opts \\ []) do
    schema = Keyword.get(opts, :schema, "public")

    with {:ok, table_name} <- Sync.build_table_name(table, env, version),
         {:ok, columns} <- fetch_columns(schema, table_name) do
      constraints = fetch_constraints(schema, table_name)
      indexes = fetch_indexes(schema, table_name)
      trigger_functions = fetch_trigger_functions(schema, table_name)
      triggers = fetch_triggers(schema, table_name)

      {:ok,
       %{
         table: table_name,
         schema: schema,
         create_table: create_table_sql(schema, table_name, columns),
         trigger_functions: Enum.map(trigger_functions, & &1.definition),
         constraints: Enum.map(constraints, &constraint_sql(schema, table_name, &1)),
         indexes: Enum.map(indexes, & &1.indexdef),
         triggers: Enum.map(triggers, & &1.definition)
       }}
    end
  end

  @doc """
  Synchronizes destination schema for a logical table/env/version from a remote source node.

  Options:
  - `:schema` (default: `"public"`)
  - `:dry_run` (default: `false`)
  """
  def sync_table_schema(table, from_env, to_env, version, remote_node, opts \\ []) do
    schema = Keyword.get(opts, :schema, "public")
    dry_run = Keyword.get(opts, :dry_run, false)

    with {:ok, bundle} <-
           :rpc.call(remote_node, __MODULE__, :export_table_schema, [table, from_env, version, [schema: schema]]),
         {:ok, target_table} <- Sync.build_table_name(table, to_env, version) do
      apply_bundle(bundle, schema, target_table, dry_run)
    else
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
      other -> {:error, {:schema_export_failed, other}}
    end
  end

  defp apply_bundle(bundle, schema, target_table, true) do
    ddls = rewrite_bundle_for_target(bundle, schema, target_table)
    {:ok, %{dry_run: true, statements: ddls, statement_count: length(ddls)}}
  end

  defp apply_bundle(bundle, schema, target_table, false) do
    ddls = rewrite_bundle_for_target(bundle, schema, target_table)

    Enum.reduce_while(ddls, {:ok, 0}, fn ddl, {:ok, count} ->
      case SQL.query(Repo, ddl, []) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, reason} ->
          if ignorable_ddl_error?(reason) do
            {:cont, {:ok, count}}
          else
            {:halt, {:error, {:ddl_failed, ddl, reason}}}
          end
      end
    end)
    |> case do
      {:ok, applied_count} -> {:ok, %{dry_run: false, applied_count: applied_count}}
      error -> error
    end
  end

  defp rewrite_bundle_for_target(bundle, schema, target_table) do
    source_qualified = qualified(bundle.schema, bundle.table)
    target_qualified = qualified(schema, target_table)

    [bundle.create_table | bundle.trigger_functions ++ bundle.constraints ++ bundle.indexes ++ bundle.triggers]
    |> Enum.map(&String.replace(&1, source_qualified, target_qualified))
  end

  defp fetch_columns(schema, table_name) do
    sql = """
    SELECT
      a.attname AS column_name,
      pg_catalog.format_type(a.atttypid, a.atttypmod) AS formatted_type,
      pg_get_expr(ad.adbin, ad.adrelid) AS column_default,
      a.attnotnull AS not_null
    FROM pg_attribute a
    JOIN pg_class c ON c.oid = a.attrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
    WHERE n.nspname = $1
      AND c.relname = $2
      AND a.attnum > 0
      AND NOT a.attisdropped
    ORDER BY a.attnum
    """

    case SQL.query(Repo, sql, [schema, table_name]) do
      {:ok, %{rows: []}} -> {:error, :source_table_not_found}
      {:ok, %{columns: columns, rows: rows}} -> {:ok, rows_to_maps(columns, rows)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_constraints(schema, table_name) do
    sql = """
    SELECT conname, pg_get_constraintdef(con.oid, true) AS definition
    FROM pg_constraint con
    WHERE con.conrelid = to_regclass($1)
      AND con.contype IN ('p', 'u', 'f', 'c', 'x')
    ORDER BY CASE con.contype WHEN 'p' THEN 0 ELSE 1 END, conname
    """

    qualified_name = qualified(schema, table_name)

    case SQL.query(Repo, sql, [qualified_name]) do
      {:ok, %{columns: columns, rows: rows}} -> rows_to_maps(columns, rows)
      {:error, _} -> []
    end
  end

  defp fetch_indexes(schema, table_name) do
    sql = """
    SELECT i.indexname, i.indexdef
    FROM pg_indexes i
    WHERE i.schemaname = $1
      AND i.tablename = $2
      AND i.indexname NOT IN (
        SELECT ci.relname
        FROM pg_constraint con
        JOIN pg_class ci ON ci.oid = con.conindid
        JOIN pg_class ct ON ct.oid = con.conrelid
        JOIN pg_namespace ns ON ns.oid = ct.relnamespace
        WHERE ns.nspname = $1
          AND ct.relname = $2
          AND con.conindid <> 0
      )
    ORDER BY i.indexname
    """

    case SQL.query(Repo, sql, [schema, table_name]) do
      {:ok, %{columns: columns, rows: rows}} -> rows_to_maps(columns, rows)
      {:error, _} -> []
    end
  end

  defp fetch_trigger_functions(schema, table_name) do
    sql = """
    SELECT DISTINCT p.oid, pg_get_functiondef(p.oid) AS definition
    FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_proc p ON p.oid = t.tgfoid
    WHERE n.nspname = $1
      AND c.relname = $2
      AND NOT t.tgisinternal
    ORDER BY p.oid
    """

    case SQL.query(Repo, sql, [schema, table_name]) do
      {:ok, %{columns: columns, rows: rows}} -> rows_to_maps(columns, rows)
      {:error, _} -> []
    end
  end

  defp fetch_triggers(schema, table_name) do
    sql = """
    SELECT t.tgname, pg_get_triggerdef(t.oid, true) AS definition
    FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = $1
      AND c.relname = $2
      AND NOT t.tgisinternal
    ORDER BY t.tgname
    """

    case SQL.query(Repo, sql, [schema, table_name]) do
      {:ok, %{columns: columns, rows: rows}} -> rows_to_maps(columns, rows)
      {:error, _} -> []
    end
  end

  defp create_table_sql(schema, table_name, columns) do
    column_sql =
      columns
      |> Enum.map_join(", ", fn col ->
        default_clause = if col["column_default"], do: " DEFAULT #{col["column_default"]}", else: ""
        null_clause = if col["not_null"], do: " NOT NULL", else: ""

        "#{quote_identifier(col["column_name"])} #{col["formatted_type"]}#{default_clause}#{null_clause}"
      end)

    "CREATE TABLE IF NOT EXISTS #{qualified(schema, table_name)} (#{column_sql})"
  end

  defp constraint_sql(schema, table_name, %{"conname" => conname, "definition" => definition}) do
    "ALTER TABLE #{qualified(schema, table_name)} ADD CONSTRAINT #{quote_identifier(conname)} #{definition}"
  end

  defp rows_to_maps(columns, rows) do
    Enum.map(rows, fn row ->
      columns
      |> Enum.zip(row)
      |> Map.new()
    end)
  end

  defp ignorable_ddl_error?(%Postgrex.Error{postgres: %{code: code}})
       when code in [:duplicate_table, :duplicate_object, :duplicate_function, :duplicate_relation],
       do: true

  defp ignorable_ddl_error?(_), do: false

  defp quote_identifier(identifier), do: "\"#{String.replace(identifier, "\"", "\"\"")}\""

  defp qualified(schema, table_name),
    do: "#{quote_identifier(schema)}.#{quote_identifier(table_name)}"
end
