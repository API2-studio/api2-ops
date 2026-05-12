defmodule Api2Promotion.MCP.MCPServer do
  @moduledoc false

  alias Api2Core.{PromotionLog, Repo, TableMeta}
  alias Api2Promotion
  import Ecto.Query

  @protocol_version "2025-06-18"
  @server_info %{name: "api2-promotion-mcp", version: "0.1.0"}

  def protocol_version, do: @protocol_version
  def server_info, do: @server_info

  def capabilities do
    %{
      "tools" => %{"listChanged" => false},
      "resources" => %{"listChanged" => false},
      "prompts" => %{"listChanged" => false}
    }
  end

  def prompts do
    [
      %{
        "name" => "promotion_discovery",
        "title" => "Promotion Discovery",
        "description" => "Inspect tables, versions, and promotion history before running migration tools.",
        "arguments" => []
      }
    ]
  end

  def get_prompt("promotion_discovery", _args) do
    {:ok,
     %{
       "description" => "Guide for promotion planning.",
       "messages" => [
         %{
           "role" => "user",
           "content" => %{
             "type" => "text",
             "text" =>
               "Call resources/list, then read api2://overview and api2://tables, then use tools describe_promotion_surface and env_status before promote_env."
           }
         }
       ]
     }}
  end

  def get_prompt(name, _args), do: {:error, "Unknown prompt: #{name}"}

  def resources do
    [
      resource("api2://overview", "Promotion Overview", "Summary of promotion entities and MCP capabilities."),
      resource("api2://tables", "Versioned Tables", "Table meta rows used by promotion pipelines."),
      resource("api2://promotion-logs", "Promotion Logs", "Latest promotion snapshots and audit data.")
    ]
  end

  def read_resource("api2://overview") do
    payload = %{
      protocol_version: @protocol_version,
      tables_count: Repo.aggregate(TableMeta, :count, :name),
      promotion_logs_count: Repo.aggregate(PromotionLog, :count, :id),
      tools: Enum.map(tools(), & &1["name"])
    }

    ok_resource("api2://overview", payload)
  end

  def read_resource("api2://tables") do
    rows =
      Repo.all(from t in TableMeta, order_by: [asc: t.environment, asc: t.version, asc: t.name])
      |> Enum.map(fn t -> %{name: t.name, environment: t.environment, version: t.version} end)

    ok_resource("api2://tables", rows)
  end

  def read_resource("api2://promotion-logs") do
    rows =
      Repo.all(from l in PromotionLog, order_by: [desc: l.timestamp], limit: 100)
      |> Enum.map(fn l ->
        %{
          id: l.id,
          table: l.table,
          from_env: l.from_env,
          to_env: l.to_env,
          version: l.version,
          timestamp: l.timestamp
        }
      end)

    ok_resource("api2://promotion-logs", rows)
  end

  def read_resource(uri), do: {:error, "Unknown resource: #{uri}"}

  def tools do
    [
      tool("describe_promotion_surface", "Describe Promotion Surface", "Summarize MCP promotion capabilities.", empty_schema()),
      tool("list_tables_for_env_version", "List Tables", "Return table names for environment/version.", env_version_schema()),
      tool("export_table_data", "Export Table Data", "Export rows from a versioned table.", table_env_version_schema()),
      tool("promote_env", "Promote Environment", "Promote all tables from source env to target env via remote node.", promote_schema()),
      tool("rollback_table", "Rollback Table", "Rollback one table to latest snapshot.", table_env_version_schema()),
      tool("env_status", "Environment Drift", "Compare change drift between two environments.", env_compare_schema())
    ]
  end

  def call_tool("describe_promotion_surface", _args) do
    {:ok,
     %{
       protocol_version: @protocol_version,
       resources: Enum.map(resources(), & &1["uri"]),
       tools: Enum.map(tools(), & &1["name"])
     }}
  end

  def call_tool("list_tables_for_env_version", %{"env" => env, "version" => version}) do
    {:ok, %{env: env, version: version, tables: TableMeta.tables_for_env_version(env, version)}}
  end

  def call_tool("export_table_data", %{"table" => table, "env" => env, "version" => version}) do
    Api2Promotion.export(table, env, version)
  end

  def call_tool("promote_env", %{"from_env" => from_env, "to_env" => to_env, "version" => version, "remote_node" => remote_node}) do
    opts = build_promote_opts(%{"from_env" => from_env, "to_env" => to_env, "version" => version, "remote_node" => remote_node})

    Api2Promotion.promote(from_env, to_env, version, to_atom_node(remote_node), opts)
  end

  def call_tool("promote_env", args) when is_map(args) do
    with {:ok, from_env} <- fetch_required(args, "from_env"),
         {:ok, to_env} <- fetch_required(args, "to_env"),
         {:ok, version} <- fetch_required(args, "version"),
         {:ok, remote_node} <- fetch_required(args, "remote_node") do
      opts = build_promote_opts(args)
      Api2Promotion.promote(from_env, to_env, version, to_atom_node(remote_node), opts)
    end
  end

  def call_tool("rollback_table", %{"table" => table, "env" => env, "version" => version}) do
    Api2Promotion.rollback(table, env, version)
  end

  def call_tool("env_status", %{"left_env" => left_env, "right_env" => right_env, "version" => version}) do
    Api2Promotion.env_status(left_env, right_env, version)
  end

  def call_tool(name, _args), do: {:error, "Unknown tool: #{name}"}

  defp build_promote_opts(args) do
    []
    |> maybe_put(args, "schema_sync", :schema_sync)
    |> maybe_put(args, "schema_sync_dry_run", :schema_sync_dry_run)
    |> maybe_put(args, "schema", :schema)
  end

  defp maybe_put(opts, args, arg_key, opt_key) do
    case Map.fetch(args, arg_key) do
      {:ok, value} -> Keyword.put(opts, opt_key, value)
      :error -> opts
    end
  end

  defp fetch_required(args, key) do
    case Map.get(args, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "Missing required argument: #{key}"}
    end
  end

  defp resource(uri, name, description, mime_type \\ "application/json") do
    %{
      "uri" => uri,
      "name" => name,
      "description" => description,
      "mimeType" => mime_type
    }
  end

  defp ok_resource(uri, payload) do
    {:ok, %{"uri" => uri, "mimeType" => "application/json", "text" => Jason.encode!(payload)}}
  end

  defp tool(name, title, description, schema) do
    %{
      "name" => name,
      "title" => title,
      "description" => description,
      "inputSchema" => schema
    }
  end

  defp empty_schema, do: %{"type" => "object", "properties" => %{}}

  defp env_version_schema do
    %{
      "type" => "object",
      "required" => ["env", "version"],
      "properties" => %{
        "env" => %{"type" => "string"},
        "version" => %{"type" => "string"}
      }
    }
  end

  defp table_env_version_schema do
    %{
      "type" => "object",
      "required" => ["table", "env", "version"],
      "properties" => %{
        "table" => %{"type" => "string"},
        "env" => %{"type" => "string"},
        "version" => %{"type" => "string"}
      }
    }
  end

  defp promote_schema do
    %{
      "type" => "object",
      "required" => ["from_env", "to_env", "version", "remote_node"],
      "properties" => %{
        "from_env" => %{"type" => "string"},
        "to_env" => %{"type" => "string"},
        "version" => %{"type" => "string"},
        "remote_node" => %{"type" => "string"},
        "schema_sync" => %{"type" => "boolean"},
        "schema_sync_dry_run" => %{"type" => "boolean"},
        "schema" => %{"type" => "string"},
        "post_promotion_rpc_node" => %{"type" => "string"}
      }
    }
  end

  defp env_compare_schema do
    %{
      "type" => "object",
      "required" => ["left_env", "right_env", "version"],
      "properties" => %{
        "left_env" => %{"type" => "string"},
        "right_env" => %{"type" => "string"},
        "version" => %{"type" => "string"}
      }
    }
  end

  defp to_atom_node(node_name) when is_binary(node_name), do: String.to_atom(node_name)
end
