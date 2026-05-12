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
  mcp_api_key: nil,
  post_promotion_actions: %{
    rebuild_tables: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_tables, []}],
    refresh_tables_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_tables_cache, []}],
    recompile_table_view_schemas: [{Api2Promotion.CanopusRuntimeHooks, :recompile_table_view_schemas, []}],
    rebuild_views: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_views, []}],
    refresh_views_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_views_cache, []}],
    rebuild_endpoints: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_endpoints, []}],
    refresh_endpoints_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_endpoints_cache, []}],
    rebuild_channels: [{Api2Promotion.CanopusRuntimeHooks, :rebuild_channels, []}],
    refresh_channels_cache: [{Api2Promotion.CanopusRuntimeHooks, :refresh_channels_cache, []}]
  }

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:node]
