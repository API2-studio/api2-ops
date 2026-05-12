defmodule Api2Web.Plugs.LicenseEnforcer do
  @moduledoc false

  import Plug.Conn

  alias Api2Core.Licensing

  def init(opts), do: opts

  def call(conn, _opts) do
    if bypass?(conn) do
      conn
    else
      case Licensing.verify() do
        {:ok, claims} -> assign(conn, :license_claims, claims)
        {:error, %{reason: reason}} -> reject(conn, reason)
      end
    end
  end

  defp bypass?(_conn) do
    case System.get_env("API2_LICENSE_ENFORCEMENT") do
      "off" -> true
      "false" -> true
      _ -> false
    end
  end

  defp reject(conn, reason) do
    conn
    |> put_status(:payment_required)
    |> put_resp_content_type("application/json")
    |> send_resp(402, Jason.encode!(%{ok: false, error: "license_check_failed", reason: reason}))
    |> halt()
  end
end
