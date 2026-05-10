defmodule Api2Core.TableMeta do
  use Ecto.Schema

  import Ecto.Query

  alias Api2Core.Repo
  alias Ecto.Adapters.SQL

  @derive {Jason.Encoder, only: [:name, :environment, :version]}



  schema "table_meta" do
    field :name, :string
    field :environment, :string
    field :version, :string
  end

  @doc """
  Returns logical table names configured for an environment/version pair.
  """
  def tables_for_env_version(env, version) do
    __MODULE__
    |> where([t], t.environment == ^to_string(env) and t.version == ^to_string(version))
    |> select([t], t.name)
    |> Repo.all()
    |> sanitize_table_names()
  end

  @doc """
  Returns logical table names from the dynamic `tables` catalog.
  """
  def catalog_tables do
    sql = """
    SELECT name
    FROM tables
    ORDER BY name
    """

    case SQL.query(Repo, sql, []) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.map(fn [name] -> name end)
        |> sanitize_table_names()

      {:error, _reason} ->
        []
    end
  end

  @doc """
  Discovers logical table names by scanning physical tables in public schema
  with common version suffixes. If no suffixed tables are found, falls back to
  plain public tables (non-internal).
  """
  def discover_tables_for_env_version(env, version) do
    suffixes = suffix_candidates(env, version)

    sql = """
    SELECT tablename
    FROM pg_catalog.pg_tables
    WHERE schemaname = 'public'
      AND (#{Enum.map_join(1..length(suffixes), " OR ", fn i -> "tablename LIKE $#{i}" end)})
    ORDER BY tablename
    """

    like_params = Enum.map(suffixes, &"%#{&1}")

    case SQL.query(Repo, sql, like_params) do
      {:ok, %{rows: rows}} ->
        discovered =
          rows
          |> Enum.map(fn [tablename] -> tablename end)
          |> Enum.flat_map(fn tablename ->
            Enum.map(suffixes, fn suffix ->
              if String.ends_with?(tablename, suffix), do: String.trim_trailing(tablename, suffix), else: nil
            end)
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()
          |> Enum.sort()

        if discovered == [] do
          list_public_tables()
        else
          sanitize_table_names(discovered)
        end

      {:error, _reason} ->
        []
    end
  end

  defp list_public_tables do
    sql = """
    SELECT tablename
    FROM pg_catalog.pg_tables
    WHERE schemaname = 'public'
    ORDER BY tablename
    """

    case SQL.query(Repo, sql, []) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.map(fn [tablename] -> tablename end)
        |> Enum.reject(&internal_table?/1)
        |> sanitize_table_names()

      {:error, _reason} ->
        []
    end
  end

  defp internal_table?(name) do
    name in ["schema_migrations", "table_meta", "change_events", "promotion_logs"] or
      String.starts_with?(name, "oban_")
  end

  defp suffix_candidates(env, version) do
    env = to_string(env)
    version = to_string(version)

    case env do
      "staging" -> ["_#{env}_#{version}", "_dev_#{version}"]
      "production" -> ["_#{env}_#{version}", "_prod_#{version}"]
      _ -> ["_#{env}_#{version}"]
    end
  end

  def sanitize_table_names(names) when is_list(names) do
    names
    |> Enum.map(&canonical_table_name/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reject(&internal_table?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def canonical_table_name(name) when is_binary(name) do
    do_canonical_table_name(name)
  end

  def canonical_table_name(_), do: nil

  defp do_canonical_table_name(name) do
    next =
      Regex.replace(~r/_(?:staging|production|dev|prod)_v\d+$/, name, "")

    if next == name do
      name
    else
      do_canonical_table_name(next)
    end
  end
end
