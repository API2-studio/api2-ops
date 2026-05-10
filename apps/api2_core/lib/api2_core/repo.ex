defmodule Api2Core.Repo do
  use Ecto.Repo,
    otp_app: :api2_core,
    adapter: Ecto.Adapters.Postgres
end
