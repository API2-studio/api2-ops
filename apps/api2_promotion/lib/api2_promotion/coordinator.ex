defmodule Api2Promotion.Coordinator do
  @moduledoc """
  Coordinates environment/version promotions across nodes.
  """

  require Logger

  alias Api2Core.{Repo, TableMeta}
  alias Api2Promotion.{CanopusRuntimeHooks, ChangeTracker, PostPromotion, RemoteSource, SchemaSync, Sync}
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
      ordered_tables = order_tables_by_dependencies(resolved_remote_node, tables, from_env, version)

      summary =
        Enum.reduce(ordered_tables, %{succeeded: [], failed: [], ignored: []}, fn table, acc ->
          case promote_table(resolved_remote_node, table, from_env, to_env, version, opts) do
            {:ok, row_count} ->
              record_promotion_change(table, from_env, to_env, version, row_count)
              Logger.info("Promoted table #{table} (#{row_count} rows)")
              %{acc | succeeded: [%{table: table, rows: row_count} | acc.succeeded]}

            {:ignored, reason} ->
              Logger.warning("Ignoring table #{table}: #{inspect(reason)}")
              %{acc | ignored: [%{table: table, reason: safe_term(reason)} | acc.ignored]}

            {:error, reason} ->
              Logger.warning("Promotion failed for #{table}: #{inspect(reason)}")
              %{acc | failed: [%{table: table, reason: safe_term(reason)} | acc.failed]}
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

  @doc """
  Runs on source node to return relation-based dependencies for logical tables.
  """
  def list_table_dependencies(tables) when is_list(tables) do
    names =
      tables
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case names do
      [] ->
        {:ok, %{}}

      _ ->
        sql = "SELECT name, relations FROM tables WHERE name = ANY($1::text[])"

        case SQL.query(Repo, sql, [names]) do
          {:ok, %{rows: rows}} ->
            deps =
              rows
              |> Enum.reduce(%{}, fn [name, relations], acc ->
                Map.put(acc, name, relation_dependency_names(name, relations))
              end)

            {:ok, deps}

          _ ->
            {:ok, %{}}
        end
    end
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

  defp order_tables_by_dependencies(remote_node, tables, from_env, version) do
    names =
      tables
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    dep_map =
      case :rpc.call(remote_node, __MODULE__, :list_table_dependencies, [names]) do
        {:ok, map} when is_map(map) -> map
        _ -> %{}
      end

    expanded_names =
      names
      |> maybe_include_dependency_tables(remote_node, dep_map, from_env, version)
      |> Enum.uniq()

    topo_sort_tables(expanded_names, dep_map)
  end

  defp maybe_include_dependency_tables(names, remote_node, dep_map, from_env, version) do
    known = MapSet.new(names)

    extras =
      dep_map
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(known, &1))
      |> Enum.filter(fn dep ->
        case :rpc.call(remote_node, Sync, :source_table_exists, [dep, from_env, version]) do
          {:ok, _} -> true
          _ -> false
        end
      end)

    names ++ extras
  end

  defp topo_sort_tables(tables, dep_map) do
    table_set = MapSet.new(tables)

    deps =
      tables
      |> Enum.reduce(%{}, fn table, acc ->
        table_deps =
          dep_map
          |> Map.get(table, [])
          |> Enum.filter(&MapSet.member?(table_set, &1))
          |> Enum.uniq()

        Map.put(acc, table, table_deps)
      end)

    order =
      topo_sort_loop(
        deps,
        tables,
        []
      )

    if length(order) == length(tables) do
      order
    else
      tables
    end
  end

  defp topo_sort_loop(deps, pending, acc) do
    ready =
      pending
      |> Enum.filter(fn table ->
        Map.get(deps, table, []) == []
      end)

    case ready do
      [] ->
        Enum.reverse(acc)

      _ ->
        remaining = pending -- ready

        updated_deps =
          deps
          |> Enum.map(fn {table, table_deps} ->
            {table, table_deps -- ready}
          end)
          |> Enum.into(%{})

        topo_sort_loop(updated_deps, remaining, Enum.reverse(ready) ++ acc)
    end
  end

  defp relation_dependency_names(owner_table, relations) do
    relations
    |> normalize_relations()
    |> Enum.reduce([], fn rel, acc ->
      table_meta = map_fetch_any(rel, ["table", :table])
      refs_meta = map_fetch_any(rel, ["references_table", :references_table])
      rel_owner_name = map_fetch_any(table_meta, ["name", :name])
      ref_table_name = map_fetch_any(refs_meta, ["name", :name])

      if rel_owner_name == owner_table and is_binary(ref_table_name) and ref_table_name != owner_table do
        [ref_table_name | acc]
      else
        acc
      end
    end)
    |> Enum.uniq()
  end

  defp normalize_relations(rels) when is_list(rels), do: Enum.filter(rels, &is_map/1)
  defp normalize_relations(rels) when is_map(rels), do: [rels]
  defp normalize_relations(_), do: []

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
      case Sync.import(data, table, to_env, version, log_undo: true, from_env: from_env) do
        {:ok, _row_count} = ok ->
          _ = maybe_trigger_runtime_cache_refresh_after_import(table, to_env, opts)
          ok

        other ->
          other
      end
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
    else
      {:error, {:source_table_definition_missing, _} = reason} ->
        {:ignored, reason}

      other ->
        other
    end
  end

  defp finalize_summary(summary, from_env, to_env, version, opts) do
    base_result = %{
      from_env: to_string(from_env),
      to_env: to_string(to_env),
      version: to_string(version),
      succeeded: Enum.reverse(summary.succeeded),
      failed: Enum.reverse(summary.failed),
      ignored: Enum.reverse(summary.ignored)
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
        filtered_schema =
          schema
          |> Enum.reject(fn column ->
            col_name =
              column
              |> map_fetch_any(["name", :name])
              |> normalize_column_name()

            col_name in base_managed_columns()
          end)

        sanitized_schema = dedupe_schema_columns(filtered_schema, name)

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

  defp dedupe_schema_columns(schema_columns, table_name) when is_list(schema_columns) do
    {deduped_reversed, _seen, duplicate_names} =
      Enum.reduce(schema_columns, {[], MapSet.new(), MapSet.new()}, fn column, {acc, seen, dups} ->
        normalized_name =
          column
          |> map_fetch_any(["name", :name])
          |> normalize_column_name()

        if is_binary(normalized_name) and MapSet.member?(seen, normalized_name) do
          {acc, seen, MapSet.put(dups, normalized_name)}
        else
          {[column | acc], MapSet.put(seen, normalized_name), dups}
        end
      end)

    maybe_log_duplicate_schema_columns(table_name, duplicate_names)
    Enum.reverse(deduped_reversed)
  end

  defp maybe_log_duplicate_schema_columns(table_name, duplicate_names) do
    if MapSet.size(duplicate_names) == 0 do
      :ok
    else
      names = duplicate_names |> MapSet.to_list() |> Enum.sort() |> Enum.join(", ")
      Logger.warning("Dropping duplicate schema columns for #{table_name}: #{names}")
    end
  end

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
        _ = run_runtime_hook_on_node(target_node, :refresh_tables_cache)

        _ = run_async(fn ->
          _ =
            :rpc.call(target_node, Dynamic.Utils, :remap_relations_ids, [
              %{dry_run: false}
            ])
        end)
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
      if is_binary(map_fetch_any(references_table, [:id, "id"])) do
        _ = run_async(fn ->
          _ =
            :rpc.call(target_node, Dynamic.Utils, :remap_relations_ids, [
              %{dry_run: false}
            ])
        end)
      end
    end)
  end

  defp maybe_trigger_runtime_cache_refresh_after_import(table, to_env, opts) do
    hook =
      case to_string(table) do
        "tables" -> :refresh_tables_cache
        "views" -> :refresh_views_cache
        "endpoints" -> :refresh_endpoints_cache
        "channels" -> :refresh_channels_cache
        _ -> nil
      end

    if is_nil(hook) do
      :ok
    else
      with {:ok, target_node} <- resolve_target_runtime_node(to_env, opts) do
        run_runtime_hook_on_node(target_node, hook)
      end
    end
  end

  
  defp run_runtime_hook_on_node(target_node, hook) do
    context = %{rpc_node: target_node}

    run_async(fn ->
      _ = :rpc.call(target_node, __MODULE__, :repair_relation_ids, [])

      case hook do
        :refresh_tables_cache -> CanopusRuntimeHooks.refresh_tables_cache(context)
        :refresh_views_cache -> CanopusRuntimeHooks.refresh_views_cache(context)
        :refresh_endpoints_cache -> CanopusRuntimeHooks.refresh_endpoints_cache(context)
        :refresh_channels_cache -> CanopusRuntimeHooks.refresh_channels_cache(context)
        _ -> :ok
      end
    end)
  end

  defp run_async(fun) when is_function(fun, 0) do
    case Process.whereis(Api2Promotion.TaskSupervisor) do
      nil -> Task.start(fun)
      _pid -> Task.Supervisor.start_child(Api2Promotion.TaskSupervisor, fun)
    end

    :ok
  end

  @doc """
  Repairs stale relation table IDs in `tables.relations` by resolving IDs from table names.

  This prevents runtime schema compilation crashes when relations point to deleted/recreated
  table UUIDs but still contain valid table names.
  """
  def repair_relation_ids do
    with {:ok, %{rows: rows}} <- SQL.query(Repo, "SELECT id::text, name, relations FROM tables", []) do
      name_to_id =
        rows
        |> Enum.reduce(%{}, fn [id, name, _relations], acc ->
          if is_binary(name) and is_binary(id), do: Map.put(acc, name, id), else: acc
        end)

      Enum.reduce(rows, {0, 0}, fn [table_id, table_name, relations], {changed_count, dropped_count} ->
        normalized = normalize_relations(relations)
        {repaired, dropped_for_table} = repair_relations_for_table(normalized, name_to_id)

        if repaired == normalized do
          {changed_count, dropped_count + dropped_for_table}
        else
          case SQL.query(Repo, "UPDATE tables SET relations = $1::jsonb WHERE id::text = $2", [Jason.encode!(repaired), table_id]) do
            {:ok, _} ->
              if dropped_for_table > 0 do
                Logger.warning("Dropped #{dropped_for_table} invalid relation(s) while repairing table #{table_name || table_id}")
              end

              {changed_count + 1, dropped_count + dropped_for_table}

            {:error, reason} ->
              Logger.warning("Failed updating repaired relations for table #{table_id}: #{inspect(reason)}")
              {changed_count, dropped_count}
          end
        end
      end)
      |> then(fn {changed_count, dropped_count} ->
        if changed_count > 0 do
          Logger.info("Repaired stale relation IDs in #{changed_count} table metadata row(s)")
        end

        if dropped_count > 0 do
          Logger.warning("Dropped #{dropped_count} invalid relation metadata entr#{if dropped_count == 1, do: "y", else: "ies"}")
        end

        :ok
      end)
    else
      {:error, reason} ->
        Logger.warning("Failed scanning relation metadata for stale IDs: #{inspect(reason)}")
        :ok
    end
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

  defp repair_relations_for_table(relations, name_to_id) when is_list(relations) do
    Enum.reduce(relations, {[], 0}, fn rel, {acc, dropped} ->
      case repair_relation_entry(rel, name_to_id) do
        nil -> {acc, dropped + 1}
        repaired -> {[repaired | acc], dropped}
      end
    end)
    |> then(fn {acc, dropped} -> {Enum.reverse(acc), dropped} end)
  end

  defp repair_relation_entry(rel, name_to_id) when is_map(rel) do
    with {:ok, rel1} <- maybe_repair_relation_table_ref(rel, "table", name_to_id, required?: true),
         {:ok, rel2} <- maybe_repair_relation_table_ref(rel1, "references_table", name_to_id, required?: true),
         {:ok, rel3} <- maybe_repair_relation_table_ref(rel2, "through_table", name_to_id, required?: relation_requires_through_table?(rel2)) do
      rel3
    else
      :drop -> nil
    end
  end

  defp repair_relation_entry(_rel, _name_to_id), do: nil

  defp maybe_repair_relation_table_ref(rel, key, name_to_id, opts) do
    required? = Keyword.get(opts, :required?, false)

    case Map.get(rel, key) do
      %{} = table_meta ->
        name = map_fetch_any(table_meta, ["name", :name])
        id = map_fetch_any(table_meta, ["id", :id])
        resolved_id = if is_binary(name), do: Map.get(name_to_id, name), else: nil

        cond do
          not is_binary(name) or name == "" ->
            if required?, do: :drop, else: {:ok, rel}

          is_binary(resolved_id) and resolved_id != id ->
            {:ok, Map.put(rel, key, Map.put(table_meta, "id", resolved_id))}

          is_binary(resolved_id) ->
            {:ok, rel}

          true ->
            :drop
        end

      _ ->
        if required?, do: :drop, else: {:ok, rel}
    end
  end

  defp relation_requires_through_table?(rel) when is_map(rel) do
    case map_fetch_any(rel, ["relation_type", :relation_type]) do
      "many-to-many" -> true
      _ -> false
    end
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

  defp safe_term(%_{} = value), do: value |> Map.from_struct() |> safe_term()
  defp safe_term(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&safe_term/1)
  defp safe_term(value) when is_list(value), do: Enum.map(value, &safe_term/1)
  defp safe_term(value) when is_atom(value), do: Atom.to_string(value)

  defp safe_term(value) when is_map(value) do
    value
    |> Enum.map(fn {k, v} -> {safe_term(k), safe_term(v)} end)
    |> Enum.into(%{})
  end

  defp safe_term(value), do: value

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
