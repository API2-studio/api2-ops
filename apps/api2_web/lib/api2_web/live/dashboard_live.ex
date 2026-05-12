defmodule Api2Web.DashboardLive do
  use Api2Web, :live_view

  alias Api2Promotion

  @ops [
    "promote",
    "export",
    "import",
    "rollback",
    "rollback_to",
    "track_change",
    "env_status",
    "sync_database",
    "create_version"
  ]

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:ops, @ops)
      |> assign(:selected_op, "promote")
      |> assign(:form, %{})
      |> assign(:result, nil)
      |> assign(:error, nil)

    {:ok, socket}
  end

  @impl true
  def handle_event("select_op", %{"op" => op}, socket) do
    {:noreply, assign(socket, selected_op: op, result: nil, error: nil)}
  end

  def handle_event("run", %{"payload" => payload}, socket) do
    with {:ok, params} <- decode_payload(payload),
         {:ok, result} <- execute(socket.assigns.selected_op, params) do
      {:noreply, assign(socket, result: sanitize_for_json(result), error: nil)}
    else
      {:error, reason} ->
        {:noreply, assign(socket, error: inspect(reason, pretty: true), result: nil)}
    end
  end

  defp execute("promote", p) do
    opts =
      []
      |> maybe_put(p, "schema_sync", :schema_sync)
      |> maybe_put(p, "schema_sync_dry_run", :schema_sync_dry_run)
      |> maybe_put(p, "schema", :schema)
      |> maybe_put(p, "source_db_url", :source_db_url)

    Api2Promotion.promote(req!(p, "from_env"), req!(p, "to_env"), req!(p, "version"), req!(p, "remote_node") |> String.to_atom(), opts)
    |> normalize()
  end

  defp execute("export", p), do: Api2Promotion.export(req!(p, "table"), req!(p, "env"), req!(p, "version")) |> normalize()

  defp execute("import", p) do
    opts = [] |> maybe_put(p, "log_undo", :log_undo) |> maybe_put(p, "from_env", :from_env)

    Api2Promotion.import(req!(p, "data"), req!(p, "table"), req!(p, "env"), req!(p, "version"), opts)
    |> normalize()
  end

  defp execute("rollback", p), do: Api2Promotion.rollback(req!(p, "table"), req!(p, "env"), req!(p, "version")) |> normalize()

  defp execute("rollback_to", p) do
    Api2Promotion.rollback_to(req!(p, "table"), req!(p, "env"), req!(p, "version"), parse_selector(req!(p, "selector")))
    |> normalize()
  end

  defp execute("track_change", p) do
    opts = [] |> maybe_put(p, "change_type", :change_type) |> maybe_put(p, "source", :source) |> maybe_put(p, "details", :details)

    Api2Promotion.track_change(req!(p, "table"), req!(p, "env"), req!(p, "version"), opts)
    |> normalize()
  end

  defp execute("env_status", p) do
    Api2Promotion.env_status(req!(p, "left_env"), req!(p, "right_env"), req!(p, "version"))
    |> normalize()
  end

  defp execute("sync_database", p) do
    opts =
      [source_db_url: req!(p, "source_db_url"), dest_db_url: req!(p, "dest_db_url")]
      |> maybe_put(p, "mode", :mode)
      |> maybe_put(p, "include_globals", :include_globals)
      |> maybe_put(p, "dry_run", :dry_run)

    Api2Promotion.sync_database(opts) |> normalize()
  end

  defp execute("create_version", p) do
    opts = [] |> maybe_put(p, "tables", :tables) |> maybe_put(p, "copy_data", :copy_data) |> maybe_put(p, "if_exists", :if_exists) |> maybe_put(p, "schema", :schema)

    Api2Promotion.create_version(req!(p, "env"), req!(p, "from_version"), req!(p, "to_version"), opts)
    |> normalize()
  end

  defp execute(_, _), do: {:error, :unknown_operation}

  defp normalize({:ok, val}), do: {:ok, val}
  defp normalize({:error, val}), do: {:error, val}

  defp maybe_put(opts, params, key, opt_key) do
    case Map.fetch(params, key) do
      {:ok, value} -> Keyword.put(opts, opt_key, value)
      :error -> opts
    end
  end

  defp parse_selector("latest"), do: :latest
  defp parse_selector(%{"log_id" => id}) when is_integer(id), do: {:log_id, id}
  defp parse_selector(%{"at" => at}) when is_binary(at), do: {:at, at}
  defp parse_selector(value), do: value

  defp req!(params, key) do
    case Map.get(params, key) do
      nil -> raise "missing #{key}"
      v -> v
    end
  end

  defp decode_payload(payload) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, _} -> {:error, "Payload must be a JSON object"}
      {:error, reason} -> {:error, reason}
    end
  end

  def sample_payload("promote") do
    Jason.encode!(%{
      "from_env" => "staging",
      "to_env" => "production",
      "version" => "v1",
      "remote_node" => "dynamic@staging",
      "source_db_url" => "postgres://postgres:po5tgre5@postgres_staging:5432/canopus_staging",
      "post_promotion_rpc_node" => "production"
    }, pretty: true)
  end

  def sample_payload("export"), do: Jason.encode!(%{"table" => "users", "env" => "staging", "version" => "v1"}, pretty: true)
  def sample_payload("import"), do: Jason.encode!(%{"table" => "users", "env" => "production", "version" => "v1", "data" => %{"columns" => ["id", "name"], "rows" => [[1, "Alice"]]}}, pretty: true)
  def sample_payload("rollback"), do: Jason.encode!(%{"table" => "users", "env" => "production", "version" => "v1"}, pretty: true)
  def sample_payload("rollback_to"), do: Jason.encode!(%{"table" => "users", "env" => "production", "version" => "v1", "selector" => "latest"}, pretty: true)
  def sample_payload("track_change"), do: Jason.encode!(%{"table" => "users", "env" => "staging", "version" => "v1", "change_type" => "manual", "source" => "ui", "details" => %{"user_id" => 1}}, pretty: true)
  def sample_payload("env_status"), do: Jason.encode!(%{"left_env" => "staging", "right_env" => "production", "version" => "v1"}, pretty: true)
  def sample_payload("sync_database"), do: Jason.encode!(%{"source_db_url" => "postgres://postgres:postgres@postgres_staging:5432/canopus_staging", "dest_db_url" => "postgres://postgres:postgres@postgres_production:5432/canopus_production", "dry_run" => true}, pretty: true)
  def sample_payload("create_version"), do: Jason.encode!(%{"env" => "staging", "from_version" => "v1", "to_version" => "v2", "copy_data" => true}, pretty: true)

  defp sanitize_for_json(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp sanitize_for_json(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt)
  defp sanitize_for_json(%Date{} = d), do: Date.to_iso8601(d)
  defp sanitize_for_json(%Time{} = t), do: Time.to_iso8601(t)
  defp sanitize_for_json(%Decimal{} = d), do: Decimal.to_string(d)
  defp sanitize_for_json(%{__struct__: _} = struct), do: struct |> Map.from_struct() |> sanitize_for_json()

  defp sanitize_for_json(value) when is_map(value) do
    value
    |> Enum.map(fn {k, v} -> {sanitize_for_json(k), sanitize_for_json(v)} end)
    |> Enum.into(%{})
  end

  defp sanitize_for_json(value) when is_list(value), do: Enum.map(value, &sanitize_for_json/1)

  defp sanitize_for_json(value) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>) do
      value
    else
      %{__binary_base64__: Base.encode64(value)}
    end
  end

  defp sanitize_for_json(value), do: value

  @impl true
  def render(assigns) do
    ~H"""
    <section class="page">
      <header class="hero">
        <h1>API2 Promotion Control Plane</h1>
        <p>LiveView console for promotion, rollback, drift tracking, and database synchronization.</p>
      </header>

      <div class="ops-grid">
        <%= for op <- @ops do %>
          <button
            type="button"
            class={"op-chip " <> if(op == @selected_op, do: "active", else: "")}
            phx-click="select_op"
            phx-value-op={op}
          ><%= op %></button>
        <% end %>
      </div>

      <div class="card">
        <h2>Run <code><%= @selected_op %></code></h2>
        <form phx-submit="run">
          <label for="payload">Payload JSON</label>
          <textarea id="payload" name="payload" rows="14"><%= sample_payload(@selected_op) %></textarea>
          <button type="submit">Execute</button>
        </form>
      </div>

      <%= if @error do %>
        <div class="card error">
          <h3>Error</h3>
          <pre><%= @error %></pre>
        </div>
      <% end %>

      <%= if @result do %>
        <div class="card">
          <h3>Result</h3>
          <pre><%= Jason.encode!(@result, pretty: true) %></pre>
        </div>
      <% end %>

      <div class="card">
        <h3>HTTP Endpoints</h3>
        <ul>
          <li><code>POST /api/sync/promote</code></li>
          <li><code>POST /api/sync/export</code></li>
          <li><code>POST /api/sync/import</code></li>
          <li><code>POST /api/sync/rollback</code></li>
          <li><code>POST /api/sync/rollback_to</code></li>
          <li><code>POST /api/sync/track_change</code></li>
          <li><code>POST /api/sync/env_status</code></li>
          <li><code>POST /api/sync/sync_database</code></li>
          <li><code>POST /api/sync/create_version</code></li>
        </ul>
      </div>
    </section>
    """
  end
end
