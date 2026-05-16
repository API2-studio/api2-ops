defmodule Api2Promotion.PostPromotion do
  @moduledoc """
  Runs dependency-aware post-promotion rebuild/cache refresh actions.

  Logical table triggers:
  - `tables`    -> rebuild `tables`, refresh `tables_cache`, recompile `table_view_schemas`
  - `views`     -> rebuild `views`, refresh `views_cache`, recompile `table_view_schemas`
  - `endpoints` -> rebuild `endpoints`, refresh `endpoints_cache`
  - `channels`  -> rebuild `channels`, refresh `channels_cache`

  Action handlers are configured via application env:

      config :api2_promotion, :post_promotion_actions,
        rebuild_tables: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_tables, []}],
        refresh_tables_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_tables_cache, []}],
        recompile_table_view_schemas: [{Api2Promotion.CanopusRuntimeHooks, :recompile_table_view_schemas, []}],
        rebuild_views: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_views, []}],
        refresh_views_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_views_cache, []}],
        rebuild_endpoints: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_endpoints, []}],
        refresh_endpoints_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_endpoints_cache, []}],
        rebuild_channels: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_channels, []}],
        refresh_channels_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_channels_cache, []}]

  Every callback receives one argument map with promotion context.
  """

  require Logger

  @type action :: atom()

  @spec run([String.t() | atom()], keyword()) :: {:ok, map()} | {:error, map()}
  def run(promoted_tables, opts \\ []) do
    normalized_tables = normalize_tables(promoted_tables)
    actions = actions_for_tables(normalized_tables)
    context = build_context(normalized_tables, opts)

    if actions == [] do
      {:ok,
       %{
         status: :ok,
         promoted_tables: normalized_tables,
         triggered_actions: [],
         callbacks: []
       }}
    else
      callback_results = execute_actions(actions, context)

      status =
        if Enum.all?(callback_results, &(&1.status == :ok)) do
          :ok
        else
          :error
        end

      payload = %{
        status: status,
        promoted_tables: normalized_tables,
        triggered_actions: actions,
        callbacks: callback_results
      }

      case status do
        :ok -> {:ok, payload}
        :error -> {:error, payload}
      end
    end
  end

  @doc false
  def actions_for_tables(tables) do
    mapped =
      tables
      |> Enum.reduce(MapSet.new(), fn table, acc ->
        deps =
          case table do
            "tables" -> [:rebuild_tables, :recompile_table_view_schemas]
            "views" -> [:rebuild_views, :recompile_table_view_schemas]
            "endpoints" -> [:rebuild_endpoints]
            "channels" -> [:rebuild_channels]
            _ -> []
          end

        Enum.reduce(deps, acc, &MapSet.put(&2, &1))
      end)

    mapped =
      if tables == [] do
        mapped
      else
        # Always report a schema recompile callback when promotion touched tables,
        # even if table names are not one of the static metadata tables.
        MapSet.put(mapped, :recompile_table_view_schemas)
      end

    mapped
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp execute_actions(actions, context) do
    configured = Application.get_env(:api2_promotion, :post_promotion_actions, %{})

    Enum.flat_map(actions, fn action ->
      callbacks = resolve_action_callbacks(configured, action)

      if callbacks == [] do
        [%{action: action, callback: nil, status: :skipped, reason: :no_callback_configured}]
      else
        Enum.map(callbacks, fn callback ->
          run_callback(action, callback, context)
        end)
      end
    end)
  end

  defp resolve_action_callbacks(configured, action) do
    case Map.get(configured, action) do
      nil -> []
      list when is_list(list) -> list
      one -> [one]
    end
  end

  defp run_callback(action, {module, function, extra_args}, context)
       when is_atom(module) and is_atom(function) and is_list(extra_args) do
    args = [context | extra_args]

    try do
      result = apply(module, function, args)

      case normalize_callback_result(result) do
        :ok -> %{action: action, callback: callback_ref(module, function, length(args)), status: :ok}
        {:error, reason} -> %{action: action, callback: callback_ref(module, function, length(args)), status: :error, reason: safe_term(reason)}
      end
    rescue
      error ->
        Logger.error("Post-promotion callback failed for #{inspect(action)}: #{Exception.message(error)}")

        %{action: action, callback: callback_ref(module, function, length(args)), status: :error, reason: "exception: #{Exception.message(error)}"}
    catch
      kind, reason ->
        %{action: action, callback: callback_ref(module, function, length(args)), status: :error, reason: safe_term({kind, reason})}
    end
  end

  defp run_callback(action, bad_callback, _context) do
    %{action: action, callback: bad_callback, status: :error, reason: :invalid_callback_spec}
  end

  defp normalize_callback_result(:ok), do: :ok
  defp normalize_callback_result({:ok, _}), do: :ok
  defp normalize_callback_result(true), do: :ok
  defp normalize_callback_result({:error, reason}), do: {:error, reason}
  defp normalize_callback_result(false), do: {:error, :callback_returned_false}
  defp normalize_callback_result(other), do: {:error, {:unexpected_callback_return, other}}

  defp build_context(promoted_tables, opts) do
    to_env = opts[:to_env] |> normalize_value()
    promote_opts = opts[:opts] || []

    %{
      promoted_tables: promoted_tables,
      from_env: opts[:from_env] |> normalize_value(),
      to_env: to_env,
      version: opts[:version] |> normalize_value(),
      promote_opts: promote_opts,
      rpc_node: rpc_node_from_opts(promote_opts, to_env)
    }
  end

  defp normalize_tables(tables) do
    tables
    |> List.wrap()
    |> Enum.map(&normalize_value/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_value(value) when is_binary(value), do: value
  defp normalize_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_value(_), do: nil

  defp rpc_node_from_opts(promote_opts, to_env) do
    case Keyword.get(promote_opts, :post_promotion_rpc_node) do
      node when is_atom(node) and not is_nil(node) -> node
      node when is_binary(node) and node != "" -> node
      _ -> derive_node_from_env(to_env)
    end
  end

  defp derive_node_from_env(nil), do: nil
  defp derive_node_from_env(""), do: nil
  defp derive_node_from_env(env), do: "#{env}@#{env}"

  defp callback_ref(module, function, arity) do
    "#{inspect(module)}.#{function}/#{arity}"
  end

  defp safe_term(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&safe_term/1)
  defp safe_term(value) when is_list(value), do: Enum.map(value, &safe_term/1)

  defp safe_term(value) when is_map(value) do
    value
    |> Enum.map(fn {k, v} -> {safe_term(k), safe_term(v)} end)
    |> Enum.into(%{})
  end

  defp safe_term(value) when is_atom(value), do: Atom.to_string(value)
  defp safe_term(value), do: value
end
