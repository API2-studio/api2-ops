defmodule Api2Promotion.Coordinator do
  @moduledoc """
  Coordinates environment/version promotions across nodes.
  """

  require Logger

  alias Api2Core.{Repo, TableMeta}
  alias Api2Promotion.{ChangeTracker, PostPromotion, RemoteSource, SchemaSync, Sync}
  alias Ecto.Adapters.SQL
  import Plug.Conn, only: [assign: 3]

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

      finalize_summary(summary, from_env, to_env, version, opts)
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
      {:ok, tables} when is_list(tables) -> filter_existing_source_tables(remote_node, tables, from_env, version, opts)
      {:badrpc, {:EXIT, {:undef, _}}} -> fetch_tables_from_source_db(opts, from_env, version)
      {:badrpc, reason} -> {:error, {:rpc_failed, reason}}
      other -> {:error, {:unexpected_table_list_response, other}}
    end
  end

  defp filter_existing_source_tables(remote_node, tables, from_env, version, opts) do
    source_db_tables = source_db_table_set(opts, from_env, version)

    valid_tables =
      Enum.filter(tables, fn table ->
        case :rpc.call(remote_node, Sync, :source_table_exists, [table, from_env, version]) do
          {:ok, _physical_table} ->
            true

          {:error, {:source_table_not_found, _candidates}} ->
            Logger.warning("Skipping stale discovered table with no physical source: #{table}")
            false

          {:badrpc, {:EXIT, {:undef, _}}} ->
            case source_db_tables do
              {:ok, set} ->
                if MapSet.member?(set, to_string(table)) do
                  true
                else
                  Logger.warning("Skipping stale discovered table via source_db preflight: #{table}")
                  false
                end

              _ ->
                true
            end

          {:badrpc, _reason} ->
            # Preserve behavior for connectivity/runtime issues; do not silently skip.
            true

          _ ->
            true
        end
      end)

    {:ok, valid_tables}
  end

  defp source_db_table_set(opts, from_env, version) do
    case Keyword.get(opts, :source_db_url) do
      url when is_binary(url) and url != "" ->
        case RemoteSource.list_tables(url, from_env, version) do
          {:ok, tables} when is_list(tables) ->
            {:ok, MapSet.new(Enum.map(tables, &to_string/1))}

          _ ->
            :error
        end

      _ ->
        :error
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
    with :ok <- maybe_create_missing_target_table(remote_node, table, to_env, version, opts),
         :ok <- maybe_sync_schema(remote_node, table, from_env, to_env, version, opts),
         {:ok, data} <- fetch_export(remote_node, table, from_env, version, opts) do
      Sync.import(data, table, to_env, version, log_undo: true, from_env: from_env)
    end
  end

  defp maybe_create_missing_target_table(source_node, table, to_env, version, opts) do
    with {:ok, target_node} <- resolve_target_runtime_node(to_env, opts),
         {:ok, source_table} <- fetch_source_table_definition(source_node, table),
         {:ok, payload} <- build_structure_create_payload(source_table),
         {:ok, current_user_id} <- fetch_target_admin_user_id(target_node) do
      if target_table_exists?(table, to_env, version) do
        ensure_target_table_catalog_entry(target_node, payload, source_table, current_user_id)
      else
        with {:ok, conn} <- run_remote_structure_create(target_node, payload, current_user_id) do
          if conn.status in [200, 201] do
            :ok
          else
            {:error, {:target_table_create_failed, conn.status, conn.resp_body}}
          end
        end
      end
    end
  end

  defp finalize_summary(summary, from_env, to_env, version, opts) do
    base_result = %{
      from_env: to_string(from_env),
      to_env: to_string(to_env),
      version: to_string(version),
      succeeded: Enum.reverse(summary.succeeded),
      failed: Enum.reverse(summary.failed)
    }

    result = maybe_run_post_promotion_hooks(base_result, opts)

    if result.failed == [] and post_promotion_ok?(result) do
      {:ok, result}
    else
      {:error, result}
    end
  end

  defp maybe_run_post_promotion_hooks(result, opts) do
    promoted_tables =
      result.succeeded
      |> Enum.map(&Map.get(&1, :table))
      |> Enum.reject(&is_nil/1)

    case PostPromotion.run(promoted_tables,
           from_env: result.from_env,
           to_env: result.to_env,
           version: result.version,
           opts: opts
         ) do
      {:ok, hook_result} ->
        Map.put(result, :post_promotion, hook_result)

      {:error, hook_result} ->
        Map.put(result, :post_promotion, hook_result)
    end
  end

  defp post_promotion_ok?(%{post_promotion: %{status: :ok}}), do: true
  defp post_promotion_ok?(%{post_promotion: %{status: "ok"}}), do: true
  defp post_promotion_ok?(%{post_promotion: _}), do: false
  defp post_promotion_ok?(_), do: true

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

  defp fetch_source_table_definition(source_node, table) do
    case :rpc.call(source_node, Dynamic.BaseStructures, :get_table_from_name, [to_string(table)]) do
      nil -> {:error, {:source_table_definition_missing, table}}
      {:badrpc, reason} -> {:error, {:source_table_definition_rpc_failed, reason}}
      struct_or_map -> {:ok, struct_or_map}
    end
  end

  defp build_structure_create_payload(source_table) do
    table_map =
      if is_map(source_table) and Map.has_key?(source_table, :__struct__) do
        Map.from_struct(source_table)
      else
        source_table
      end

    name = map_fetch_any(table_map, ["name", :name])
    schema = map_fetch_any(table_map, ["schema", :schema])
    parent = map_fetch_any(table_map, ["parent", :parent]) || "base"

    cond do
      !is_binary(name) or name == "" ->
        {:error, :source_table_name_missing}

      !is_list(schema) ->
        {:error, :source_table_schema_missing}

      true ->
        sanitized_schema =
          schema
          |> Enum.reject(fn column ->
            col_name =
              column
              |> map_fetch_any(["name", :name])
              |> normalize_column_name()

            col_name in base_managed_columns()
          end)

        {:ok, %{"name" => name, "parent" => to_string(parent), "schema" => sanitized_schema}}
    end
  end

  defp base_managed_columns do
    MapSet.new([
      "id",
      "inserted_at",
      "updated_at",
      "deleted_at",
      "archived_at",
      "acl",
      "created_by",
      "updated_by"
    ])
  end

  defp normalize_column_name(name) when is_binary(name), do: String.downcase(name)
  defp normalize_column_name(name) when is_atom(name), do: name |> Atom.to_string() |> String.downcase()
  defp normalize_column_name(_), do: nil

  defp fetch_target_admin_user_id(target_node) do
    sql = "SELECT id FROM users WHERE name = 'admin' ORDER BY inserted_at ASC LIMIT 1"

    case :rpc.call(target_node, Dynamic.Repo, :query, [sql, []]) do
      {:ok, %{rows: [[id]]}} when not is_nil(id) ->
        case normalize_uuid(id) do
          nil -> {:error, :target_admin_user_invalid_id}
          uuid -> {:ok, uuid}
        end

      {:ok, _} -> {:error, :target_admin_user_missing}
      {:badrpc, reason} -> {:error, {:target_admin_user_rpc_failed, reason}}
      other -> {:error, {:target_admin_user_unexpected, other}}
    end
  end

  defp run_remote_structure_create(target_node, payload, current_user_id) do
    conn =
      Plug.Test.conn("POST", "/api/v1/structure", "")
      |> Map.put(:params, %{"body" => payload})
      |> assign(:current_user, %{id: current_user_id})

    case :rpc.call(target_node, Dynamic.Structure.StructureHandler.Request, :create, [conn, %{}]) do
      %Plug.Conn{} = returned_conn -> {:ok, returned_conn}
      {:badrpc, reason} -> {:error, {:target_structure_create_rpc_failed, reason}}
      other -> {:error, {:target_structure_create_unexpected, other}}
    end
  end

  defp ensure_target_table_catalog_entry(target_node, payload, source_table, current_user_id) do
    table_name = payload["name"]

    case :rpc.call(target_node, Dynamic.BaseStructures, :get_table_from_name, [table_name]) do
      nil ->
        create_target_table_catalog_entry(target_node, payload, source_table, current_user_id)

      {:badrpc, reason} ->
        {:error, {:target_catalog_lookup_rpc_failed, reason}}

      _table ->
        :ok
    end
  end

  defp create_target_table_catalog_entry(target_node, payload, source_table, current_user_id) do
    table_name = payload["name"]
    schema = payload["schema"]
    parent = payload["parent"] || "base"

    permissions = %{String.to_atom(table_name) => [:create, :read, :update, :delete]}

    json_schema =
      :rpc.call(target_node, Dynamic.Docs.JsonSchemaCompiler, :compile_from_table_schema, [
        table_name,
        schema
      ])

    json_schema_ui =
      :rpc.call(target_node, Dynamic.Docs.JsonSchemaUiCompiler, :generate_ui_schema_from_schema, [
        json_schema,
        table_name
      ])

    attrs = %{
      name: table_name,
      parent: parent,
      schema: schema,
      created_by: current_user_id,
      updated_by: current_user_id,
      permissions: permissions,
      json_schema: json_schema,
      json_schema_ui: json_schema_ui
    }

    case :rpc.call(target_node, Dynamic.BaseStructures, :create_table, [attrs]) do
      {:ok, table} ->
        _ = :rpc.call(target_node, GenServer, :cast, [Dynamic.SetPermissions, :refresh_permissions])
        _ = :rpc.call(target_node, GenServer, :cast, [Dynamic.TableCache, {:add_table, table}])

        table_id = map_fetch_any(table, [:id, "id"])
        _ = :rpc.call(target_node, GenServer, :cast, [Dynamic.SetSchemas, {:recompile_table_schema, table_id}])
        recompile_relation_tables(target_node, source_table)
        :ok

      {:error, reason} ->
        {:error, {:target_catalog_create_failed, reason}}

      {:badrpc, reason} ->
        {:error, {:target_catalog_create_rpc_failed, reason}}

      other ->
        {:error, {:target_catalog_create_unexpected, other}}
    end
  end

  defp recompile_relation_tables(target_node, source_table) do
    relations = map_fetch_any(source_table, [:relations, "relations"]) || []

    Enum.each(relations, fn rel ->
      references_table = map_fetch_any(rel, [:references_table, "references_table"]) || %{}
      table_id = map_fetch_any(references_table, [:id, "id"])

      if is_binary(table_id) do
        _ = :rpc.call(target_node, GenServer, :cast, [Dynamic.SetSchemas, {:recompile_table_schema, table_id}])
      end
    end)
  end

  defp resolve_target_runtime_node(to_env, opts) do
    configured =
      Keyword.get(opts, :post_promotion_rpc_node) ||
        "#{to_string(to_env)}@#{to_string(to_env)}"

    node =
      case configured do
        atom when is_atom(atom) -> atom
        binary when is_binary(binary) and binary != "" -> String.to_atom(binary)
        _ -> nil
      end

    if is_nil(node), do: {:error, :invalid_target_runtime_node}, else: ensure_connected(node)
  end

  defp target_table_exists?(table, env, version) do
    candidates =
      ["#{table}_#{env}_#{version}"]
      |> Kernel.++(env_alias_candidates(table, env, version))
      |> Kernel.++(["#{table}_#{env}", "#{table}_#{version}", "#{table}"])
      |> Enum.uniq()

    Enum.any?(candidates, &table_exists?/1)
  end

  defp env_alias_candidates(table, env, version) do
    case to_string(env) do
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

  defp map_fetch_any(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, v} -> v
        :error -> nil
      end
    end)
  end

  defp normalize_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        uuid

      :error ->
        case Ecto.UUID.load(id) do
          {:ok, uuid} -> uuid
          :error -> nil
        end
    end
  end

  defp normalize_uuid(_), do: nil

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
