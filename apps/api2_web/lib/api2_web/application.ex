defmodule Api2Web.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Phoenix.PubSub, name: Api2Web.PubSub},
      Api2Web.Endpoint
    ]

    opts = [strategy: :one_for_one, name: Api2Web.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    Api2Web.Endpoint.config_change(changed, removed)
    :ok
  end
end
