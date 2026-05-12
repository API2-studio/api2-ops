defmodule Api2Promotion.CanopusRuntimeHooks do
  @moduledoc false

  require Logger

  def rebuild_tables(context) do
    with {:ok, node} <- ensure_rpc_node(context),
         :ok <- do_refresh_tables_cache(node),
         :ok <- refresh_permissions(node) do
      :ok
    end
  end

  def refresh_tables_cache(context) do
    with {:ok, node} <- ensure_rpc_node(context) do
      do_refresh_tables_cache(node)
    end
  end

  def rebuild_views(context) do
    with {:ok, node} <- ensure_rpc_node(context),
         :ok <- do_refresh_views_cache(node),
         :ok <- refresh_permissions(node) do
      :ok
    end
  end

  def refresh_views_cache(context) do
    with {:ok, node} <- ensure_rpc_node(context) do
      do_refresh_views_cache(node)
    end
  end

  def rebuild_endpoints(context) do
    with {:ok, node} <- ensure_rpc_node(context),
         :ok <- do_refresh_endpoints_cache(node),
         :ok <- refresh_permissions(node) do
      :ok
    end
  end

  def refresh_endpoints_cache(context) do
    with {:ok, node} <- ensure_rpc_node(context) do
      do_refresh_endpoints_cache(node)
    end
  end

  def rebuild_channels(context) do
    with {:ok, node} <- ensure_rpc_node(context),
         :ok <- rpc_call(node, Dynamic.CompileChannels, :compile_channels, []),
         :ok <- refresh_permissions(node) do
      :ok
    end
  end

  def refresh_channels_cache(context) do
    with {:ok, node} <- ensure_rpc_node(context),
         :ok <- rpc_call(node, Dynamic.ChannelRegistry, :reinitialize_registry, []) do
      :ok
    end
  end

  def recompile_table_view_schemas(context) do
    with {:ok, node} <- ensure_rpc_node(context),
         :ok <- rpc_call(node, GenServer, :cast, [Dynamic.SetSchemas, :recompile_table_schemas]),
         :ok <- rpc_call(node, GenServer, :cast, [Dynamic.SetSchemas, :recompile_view_schemas]) do
      :ok
    end
  end

  defp do_refresh_tables_cache(node) do
    with :ok <- rpc_call(node, Dynamic.TableCache, :clear_all, []),
         {:ok, tables} <- rpc_value(node, Dynamic.BaseStructures, :list_tables, []),
         :ok <- Enum.reduce_while(tables, :ok, fn table, _ ->
           case rpc_call(node, Dynamic.TableCache, :put, [table]) do
             :ok -> {:cont, :ok}
             {:error, reason} -> {:halt, {:error, reason}}
           end
         end) do
      :ok
    end
  end

  defp do_refresh_views_cache(node) do
    with :ok <- rpc_call(node, Dynamic.ViewCache, :clear_all, []),
         {:ok, views} <- rpc_value(node, Dynamic.BaseStructures, :list_views, []),
         :ok <- Enum.reduce_while(views, :ok, fn view, _ ->
           case rpc_call(node, Dynamic.ViewCache, :put, [view]) do
             :ok -> {:cont, :ok}
             {:error, reason} -> {:halt, {:error, reason}}
           end
         end) do
      :ok
    end
  end

  defp do_refresh_endpoints_cache(node) do
    with :ok <- rpc_call(node, Dynamic.EndpointCache, :clear_all, []),
         {:ok, endpoints} <- rpc_value(node, Dynamic.BaseStructures, :list_endpoints, []),
         :ok <- Enum.reduce_while(endpoints, :ok, fn endpoint, _ ->
           case rpc_call(node, Dynamic.EndpointCache, :put, [endpoint]) do
             :ok -> {:cont, :ok}
             {:error, reason} -> {:halt, {:error, reason}}
           end
         end) do
      :ok
    end
  end

  defp refresh_permissions(node) do
    rpc_call(node, GenServer, :cast, [Dynamic.SetPermissions, :refresh_permissions])
  end

  defp rpc_node(%{rpc_node: node}) when is_atom(node) and not is_nil(node), do: {:ok, node}

  defp rpc_node(%{rpc_node: node}) when is_binary(node) and node != "" do
    {:ok, String.to_atom(node)}
  end

  defp rpc_node(_), do: {:error, :missing_post_promotion_rpc_node}

  defp ensure_rpc_node(context) do
    with {:ok, node} <- rpc_node(context) do
      case Node.connect(node) do
        true -> {:ok, node}
        :ignored -> {:ok, node}
        false -> discover_and_connect(node)
      end
    end
  end

  defp discover_and_connect(node) when is_atom(node) do
    with {:ok, host} <- node_host(node),
         {:ok, discovered_node} <- discover_on_host(host) do
      {:ok, discovered_node}
    else
      _ -> {:error, {:post_promotion_node_connect_failed, node}}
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

  defp discover_on_host(host) when is_binary(host) do
    candidates =
      [host, host |> String.split(".", parts: 2) |> hd()]
      |> Enum.uniq()

    Enum.reduce_while(candidates, {:error, :node_discovery_failed}, fn candidate_host, _ ->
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

  defp rpc_call(node, mod, fun, args) do
    case :rpc.call(node, mod, fun, args) do
      {:badrpc, reason} ->
        Logger.error("post-promotion RPC failed #{inspect(mod)}.#{fun}/#{length(args)} on #{inspect(node)}: #{inspect(reason)}")
        {:error, {:badrpc, mod, fun, reason}}

      _ ->
        :ok
    end
  end

  defp rpc_value(node, mod, fun, args) do
    case :rpc.call(node, mod, fun, args) do
      {:badrpc, reason} -> {:error, {:badrpc, mod, fun, reason}}
      value -> {:ok, value}
    end
  end
end
