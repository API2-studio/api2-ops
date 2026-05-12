defmodule Mix.Tasks.Api2.License do
  use Mix.Task

  @shortdoc "Deprecated: license issuance moved to canopus-lic"

  @moduledoc false

  @impl true
  def run(_args) do
    Mix.raise("""
    License issuance has moved out of this repo.

    Use the dedicated issuer project:
      cd ~/Sites/canopus-lic
      mix deps.get
      mix canopus.license gen_keys --out-dir ./keys
      mix canopus.license issue --private-key ./keys/private_key.b64 --subject <subject> --plan enterprise --days 365 --installation-id <installation_id>
    """)
  end
end
