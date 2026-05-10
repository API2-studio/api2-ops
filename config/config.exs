import Config

config :api2_core,
  ecto_repos: [Api2Core.Repo]

config :api2_web, Api2Web.Endpoint,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: Api2Web.ErrorHTML, json: Api2Web.ErrorJSON],
    layout: false
  ],
  pubsub_server: Api2Web.PubSub,
  live_view: [signing_salt: "api2_web_salt"]

config :phoenix, :json_library, Jason

config :api2_promotion,
  mcp_port: 4010,
  mcp_api_key: nil

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:node]
