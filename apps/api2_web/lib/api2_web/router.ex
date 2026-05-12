defmodule Api2Web.Router do
  use Phoenix.Router

  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, {Api2Web.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug Api2Web.Plugs.LicenseEnforcer
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :licensed_api do
    plug Api2Web.Plugs.LicenseEnforcer
  end

  scope "/", Api2Web do
    pipe_through :browser

    live "/", DashboardLive, :index
  end

  scope "/api", Api2Web do
    pipe_through :api

    get "/license/status", LicenseController, :status
  end

  scope "/api/sync", Api2Web do
    pipe_through [:api, :licensed_api]

    post "/promote", SyncController, :promote
    post "/export", SyncController, :export
    post "/import", SyncController, :import
    post "/rollback", SyncController, :rollback
    post "/rollback_to", SyncController, :rollback_to
    post "/track_change", SyncController, :track_change
    post "/env_status", SyncController, :env_status
    post "/sync_database", SyncController, :sync_database
    post "/create_version", SyncController, :create_version
  end
end
