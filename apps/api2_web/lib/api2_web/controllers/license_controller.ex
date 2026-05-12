defmodule Api2Web.LicenseController do
  use Api2Web, :controller

  alias Api2Core.Licensing

  def status(conn, _params) do
    json(conn, Licensing.status())
  end
end
