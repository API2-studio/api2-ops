defmodule Api2Promotion.Coordinator do
  @moduledoc """
  Coordinates environment/version promotions across nodes.
  """

  require Logger

  alias Api2Core.{Repo, TableMeta}
  alias Api2Promotion.{ChangeTracker, RemoteSource, SchemaSync, Sync}
  alias Ecto.Adapters.SQL

  @doc """
  Promotes all configured tables for `from_env/version` from `remote_node` into `to_env`.

  Returns `{:ok, summary}` when all tables succeed, or `{:error, summary}` when at least one table fails.
  """
  def promote_env(from_env, to_env, version, remote_node, opts \\ []) do
    Logger.info("Starting environment promotion: #{from_env} -> #{to_env}, v#{version}")

    with {:ok, resolved_remote_node} <- ensure_connected(remote_node),
         {:ok, tables} <- fetch_tables(resolved_remote_node, from_env, version, opts) do
      summary =
        Enum.reduce(tables, %{succeeded: [], failed: []}, fn table, acc ->
          case promote_table(resolved_remote_node, table, from_env, to_env, version, opts) do
            {:ok, row_count} ->
              record_promotion_change(table, from_env, to_env, version, row_count)
              Logger.info("Promoted table #{table} (#{row_count} rows)")
              %{acc | succeeded: [%{table: table, rows: row_count} | acc.succeeded]}

            {:error, reason} ->
              Logger.warning("Promotion failed for #{table}: #{inspect(reason)}")
              %{acc | failed: [%{table: table, reason: reason} | acc.failed]}
          end
        end)

      finalize_summary(summary, from_env, to_env, version)
    end
  end

  @doc """
  Runs on source node to return logical tables for env/version.
  """
  def list_tables_for_env(env, version) do
    from_version =
      TableMeta.tables_for_env_version(env, version) ++
        TableMeta.discover_tables_for_env_version(env, version) ++
        TableMeta.catalog_tables()

    {:ok, TableMeta.sanitize_table_names(from_version)}
  end

  defp fetch_tables(remote_node, from_env, version, opts) do
    case :rpc.call(remote_node, __MODULE__, :list_tables_for_env, [from_env, version]) do
      {:ok, tables} when is_list(tables) -> {:ok, tables}
      {:badrpc, {:EXIT, {:undef, _}}} -> fetch_tables_from_source_db(opts, from_env, version)
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
      other -> {:error, {:unexpected_table_list_response, other}}
    end
  end

  defp ensure_connected(remote_node) when is_atom(remote_node) do
    case Node.connect(remote_node) do
      true ->
        {:ok, remote_node}

      false ->
        with {:ok, host} <- node_host(remote_node),
             {:ok, discovered_remote_node} <- discover_and_connect(host) do
          {:ok, discovered_remote_node}
        else
          _ ->
            {:error,
             {:node_connect_failed,
              %{
                remote_node: remote_node,
                current_node: Node.self(),
                connected_nodes: Node.list()
              }}}
        end

      :ignored ->
        {:ok, remote_node}
    end
  end

  defp node_host(remote_node) do
    remote_node
    |> Atom.to_string()
    |> String.split("@", parts: 2)
    |> case do
      [_name, host] when host != "" -> {:ok, host}
      _ -> {:error, :invalid_remote_node}
    end
  end

  defp discover_and_connect(host) when is_binary(host) do
    hosts =
      host
      |> candidate_hosts()
      |> Enum.uniq()

    hosts
    |> Enum.reduce_while({:error, :node_discovery_failed}, fn candidate_host, _acc ->
      case :net_adm.names(String.to_charlist(candidate_host)) do
        {:ok, names} when is_list(names) and names != [] ->
          node =
            names
            |> List.first()
            |> then(fn {name, _port} -> String.to_atom("#{List.to_string(name)}@#{candidate_host}") end)

          case Node.connect(node) do
            true -> {:halt, {:ok, node}}
            :ignored -> {:halt, {:ok, node}}
            false -> {:cont, {:error, :node_connect_failed}}
          end

        _ ->
          {:cont, {:error, :node_discovery_failed}}
      end
    end)
  end

  defp candidate_hosts(host) do
    short =
      host
      |> String.split(".", parts: 2)
      |> hd()

    [host, short]
  end

  defp promote_table(remote_node, table, from_env, to_env, version, opts) do
    with :ok <- maybe_sync_schema(remote_node, table, from_env, to_env, version, opts),
         {:ok, data} <- fetch_export(remote_node, table, from_env, version, opts) do
      Sync.import(data, table, to_env, version, log_undo: true, from_env: from_env)
    end
  end

  defp finalize_summary(summary, from_env, to_env, version) do
    result = %{
      from_env: to_string(from_env),
      to_env: to_string(to_env),
      version: to_string(version),
      succeeded: Enum.reverse(summary.succeeded),
      failed: Enum.reverse(summary.failed)
    }

    if result.failed == [] do
      {:ok, result}
    else
      {:error, result}
    end
  end

  defp maybe_sync_schema(remote_node, table, from_env, to_env, version, opts) do
    if Keyword.get(opts, :schema_sync, false) do
      schema = Keyword.get(opts, :schema, "public")
      dry_run = Keyword.get(opts, :schema_sync_dry_run, false)

      case SchemaSync.sync_table_schema(table, from_env, to_env, version, remote_node,
             schema: schema,
             dry_run: dry_run
           ) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, {:schema_sync_failed, reason}}
      end
    else
      :ok
    end
  end

  defp fetch_export(remote_node, table, from_env, version, opts) do
    case :rpc.call(remote_node, Sync, :export, [table, from_env, version]) do
      {:ok, data} -> {:ok, data}
      {:badrpc, {:EXIT, {:undef, _}}} -> fetch_export_from_source_db(opts, table, from_env, version)
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
      other -> {:error, {:unexpected_export_response, other}}
    end
  end

  defp fetch_tables_from_source_db(opts, from_env, version) do
    case Keyword.get(opts, :source_db_url) do
      url when is_binary(url) and url != "" ->
        with {:ok, source_tables} <- RemoteSource.list_tables_from_records(url),
             {:ok, destination_tables} <- local_tables_from_records() do
          tables =
            (source_tables ++ destination_tables)
            |> TableMeta.sanitize_table_names()

          if tables == [] do
            RemoteSource.list_tables(url, from_env, version)
          else
            {:ok, tables}
          end
        end

      _ ->
        {:error, {:rpc_failed, :undef_remote_and_missing_source_db_url}}
    end
  end

  defp fetch_export_from_source_db(opts, table, from_env, version) do
    case Keyword.get(opts, :source_db_url) do
      url when is_binary(url) and url != "" ->
        RemoteSource.export_table(url, table, from_env, version)

      _ ->
        {:error, {:rpc_failed, :undef_remote_and_missing_source_db_url}}
    end
  end

  defp record_promotion_change(table, from_env, to_env, version, row_count) do
    _ =
      ChangeTracker.record_change(table, to_env, version,
        change_type: "promotion_sync",
        source: "coordinator",
        details: %{
          from_env: to_string(from_env),
          row_count: row_count
        }
      )

    :ok
  end

  defp local_tables_from_records do
    sql = "SELECT DISTINCT table_name FROM records WHERE table_name IS NOT NULL ORDER BY table_name"

    case SQL.query(Repo, sql, []) do
      {:ok, %{rows: rows}} ->
        tables =
          rows
          |> Enum.map(fn [name] -> name end)
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&to_string/1)
          |> Enum.reject(&internal_table?/1)

        {:ok, tables}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp internal_table?(name) do
    name in ["schema_migrations", "table_meta", "change_events", "promotion_logs", "records", "documents"] or
      String.starts_with?(name, "oban_")
  end
end
