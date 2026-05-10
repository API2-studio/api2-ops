defmodule Api2Promotion.MCP.MCPRouter do
  use Plug.Router
  use Plug.ErrorHandler

  import Plug.Conn
  alias Api2Promotion.MCP.MCPServer

  plug Plug.Parsers, parsers: [:json], pass: ["application/json"], json_decoder: Jason
  plug :match
  plug :require_api_key
  plug :dispatch

  post "/api/v1/mcp/" do
    conn = put_resp_content_type(conn, "application/json")

    case conn.body_params do
      %{"jsonrpc" => "2.0", "method" => method, "id" => id} = req ->
        handle_rpc(conn, req, method, id)

      _ ->
        send_resp(conn, 400, Jason.encode!(jsonrpc_error(nil, -32600, "Invalid Request")))
    end
  end

  match _ do
    send_resp(conn, 404, Jason.encode!(%{"error" => "Not found"}))
  end

  defp handle_rpc(conn, _req, "initialize", id) do
    result = %{
      "protocolVersion" => MCPServer.protocol_version(),
      "capabilities" => MCPServer.capabilities(),
      "serverInfo" => MCPServer.server_info()
    }

    send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, result)))
  end

  defp handle_rpc(conn, _req, "tools/list", id) do
    send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, %{"tools" => MCPServer.tools()})))
  end

  defp handle_rpc(conn, req, "tools/call", id) do
    params = Map.get(req, "params", %{})
    name = params["name"]
    arguments = Map.get(params, "arguments", %{})

    case MCPServer.call_tool(name, arguments) do
      {:ok, payload} ->
        result = %{
          "content" => [%{"type" => "text", "text" => Jason.encode!(payload)}],
          "isError" => false
        }

        send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, result)))

      {:error, reason} ->
        result = %{
          "content" => [%{"type" => "text", "text" => Jason.encode!(%{"error" => reason})}],
          "isError" => true
        }

        send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, result)))
    end
  end

  defp handle_rpc(conn, _req, "resources/list", id) do
    send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, %{"resources" => MCPServer.resources()})))
  end

  defp handle_rpc(conn, req, "resources/read", id) do
    uri = req |> Map.get("params", %{}) |> Map.get("uri")

    case MCPServer.read_resource(uri) do
      {:ok, content} ->
        send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, %{"contents" => [content]})))

      {:error, reason} ->
        send_resp(conn, 404, Jason.encode!(jsonrpc_error(id, -32002, reason)))
    end
  end

  defp handle_rpc(conn, _req, "prompts/list", id) do
    send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, %{"prompts" => MCPServer.prompts()})))
  end

  defp handle_rpc(conn, req, "prompts/get", id) do
    params = Map.get(req, "params", %{})
    name = params["name"]
    arguments = Map.get(params, "arguments", %{})

    case MCPServer.get_prompt(name, arguments) do
      {:ok, prompt} -> send_resp(conn, 200, Jason.encode!(jsonrpc_result(id, prompt)))
      {:error, reason} -> send_resp(conn, 404, Jason.encode!(jsonrpc_error(id, -32003, reason)))
    end
  end

  defp handle_rpc(conn, _req, _method, id) do
    send_resp(conn, 404, Jason.encode!(jsonrpc_error(id, -32601, "Method not found")))
  end

  defp require_api_key(conn, _opts) do
    expected = Application.get_env(:api2_promotion, :mcp_api_key)

    case {expected, get_req_header(conn, "x-api-key")} do
      {nil, _} ->
        conn

      {_, [present | _]} when is_binary(present) ->
        if Plug.Crypto.secure_compare(expected, present) do
          conn
        else
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(401, Jason.encode!(jsonrpc_error(nil, -32010, "Invalid API key")))
          |> halt()
        end

      {_, _} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(jsonrpc_error(nil, -32011, "Missing x-api-key header")))
        |> halt()
    end
  end

  defp jsonrpc_result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp jsonrpc_error(id, code, message) do
    %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
  end

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{reason: reason}) do
    send_resp(conn, conn.status || 500, Jason.encode!(jsonrpc_error(nil, -32603, inspect(reason))))
  end
end
