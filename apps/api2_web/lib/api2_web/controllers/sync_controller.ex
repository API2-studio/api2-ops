defmodule Api2Web.SyncController do
  use Api2Web, :controller

  alias Api2Promotion

  def promote(conn, params) do
    from_env = required!(params, "from_env")
    to_env = required!(params, "to_env")
    version = required!(params, "version")
    remote_node = params |> required!("remote_node") |> String.to_atom()

    opts =
      []
      |> maybe_put(params, "schema_sync", :schema_sync)
      |> maybe_put(params, "schema_sync_dry_run", :schema_sync_dry_run)
      |> maybe_put(params, "schema", :schema)
      |> maybe_put(params, "source_db_url", :source_db_url)
      |> maybe_put(params, "post_promotion_rpc_node", :post_promotion_rpc_node)

    json(conn, wrap(Api2Promotion.promote(from_env, to_env, version, remote_node, opts)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def export(conn, params) do
    table = required!(params, "table")
    env = required!(params, "env")
    version = required!(params, "version")
    json(conn, wrap(Api2Promotion.export(table, env, version)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def import(conn, params) do
    data = required!(params, "data")
    table = required!(params, "table")
    env = required!(params, "env")
    version = required!(params, "version")
    opts = [] |> maybe_put(params, "log_undo", :log_undo) |> maybe_put(params, "from_env", :from_env)
    json(conn, wrap(Api2Promotion.import(data, table, env, version, opts)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def rollback(conn, params) do
    table = required!(params, "table")
    env = required!(params, "env")
    version = required!(params, "version")
    json(conn, wrap(Api2Promotion.rollback(table, env, version)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def rollback_to(conn, params) do
    table = required!(params, "table")
    env = required!(params, "env")
    version = required!(params, "version")
    selector = required!(params, "selector")
    json(conn, wrap(Api2Promotion.rollback_to(table, env, version, parse_selector(selector))))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def track_change(conn, params) do
    table = required!(params, "table")
    env = required!(params, "env")
    version = required!(params, "version")

    opts =
      []
      |> maybe_put(params, "change_type", :change_type)
      |> maybe_put(params, "source", :source)
      |> maybe_put(params, "details", :details)

    json(conn, wrap(Api2Promotion.track_change(table, env, version, opts)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def env_status(conn, params) do
    left_env = required!(params, "left_env")
    right_env = required!(params, "right_env")
    version = required!(params, "version")
    json(conn, wrap(Api2Promotion.env_status(left_env, right_env, version)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def sync_database(conn, params) do
    source_db_url = required!(params, "source_db_url")
    dest_db_url = required!(params, "dest_db_url")

    opts =
      [source_db_url: source_db_url, dest_db_url: dest_db_url]
      |> maybe_put(params, "mode", :mode)
      |> maybe_put(params, "include_globals", :include_globals)
      |> maybe_put(params, "dry_run", :dry_run)

    json(conn, wrap(Api2Promotion.sync_database(opts)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  def create_version(conn, params) do
    env = required!(params, "env")
    from_version = required!(params, "from_version")
    to_version = required!(params, "to_version")

    opts =
      []
      |> maybe_put(params, "tables", :tables)
      |> maybe_put(params, "copy_data", :copy_data)
      |> maybe_put(params, "if_exists", :if_exists)
      |> maybe_put(params, "schema", :schema)

    json(conn, wrap(Api2Promotion.create_version(env, from_version, to_version, opts)))
  rescue
    e in RuntimeError -> bad_request(conn, e.message)
  end

  defp wrap({:ok, payload}), do: %{ok: true, result: payload}
  defp wrap({:error, payload}), do: %{ok: false, error: payload}
  defp wrap(other), do: %{ok: false, error: %{unexpected_response: inspect(other)}}

  defp required!(params, key) do
    case Map.get(params, key) do
      value when value not in [nil, ""] -> value
      _ -> raise "Missing required parameter: #{key}"
    end
  end

  defp maybe_put(opts, params, key, opt_key) do
    case Map.fetch(params, key) do
      {:ok, value} -> Keyword.put(opts, opt_key, value)
      :error -> opts
    end
  end

  defp parse_selector("latest"), do: :latest

  defp parse_selector(%{"log_id" => id}) when is_integer(id), do: {:log_id, id}
  defp parse_selector(%{"at" => at}) when is_binary(at), do: {:at, at}
  defp parse_selector(_), do: :latest

  defp bad_request(conn, message) do
    conn
    |> put_status(:bad_request)
    |> json(%{ok: false, error: message})
  end
end
