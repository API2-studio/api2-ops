defmodule Api2Promotion.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Task.Supervisor, name: Api2Promotion.TaskSupervisor},
      {Plug.Cowboy, scheme: :http, plug: Api2Promotion.MCP.MCPRouter, options: [port: mcp_port()]}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Api2Promotion.Supervisor)
  end

  defp mcp_port do
    Application.get_env(:api2_promotion, :mcp_port, 4010)
  end
end
