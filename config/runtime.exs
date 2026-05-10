import Config

if config_env() in [:dev, :prod, :test] do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise "DATABASE_URL is missing. Example: ecto://postgres:postgres@db:5432/api2"

  pool_size =
    System.get_env("POOL_SIZE", "10")
    |> String.to_integer()

  config :api2_core, Api2Core.Repo,
    url: database_url,
    pool_size: pool_size,
    ssl: false,
    show_sensitive_data_on_connection_error: true,
    stacktrace: true

  mcp_port =
    System.get_env("MCP_PORT", "4010")
    |> String.to_integer()

  config :api2_promotion,
    mcp_port: mcp_port,
    mcp_api_key: System.get_env("MCP_API_KEY")

  web_port =
    System.get_env("WEB_PORT", "4001")
    |> String.to_integer()

  config :api2_web, Api2Web.Endpoint,
    server: true,
    http: [ip: {0, 0, 0, 0}, port: web_port],
    secret_key_base:
      System.get_env("PHX_SECRET_KEY_BASE") ||
        "uK4G8uYiC2Fd8A7D6XqQ9cM1LrT7sV3zP5bN0hJ2kW8mE4dR6fG1yH9tQ3nC7xB",
    check_origin: false
end
