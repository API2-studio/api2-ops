defmodule Api2Promotion.Sync do
  @moduledoc """
  Handles data export/import for promotion.
  """

  require Logger

  alias Api2Core.{PromotionLog, Repo}
  alias Ecto.Adapters.SQL

  @identifier_regex ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Exports all rows for a logical table/environment/version.
  """
  def export(table, env, version) do
    with {:ok, table_name} <- build_table_name(table, env, version),
         {:ok, physical_table} <- resolve_physical_table_name(table, env, version, table_name),
         {:ok, result} <- SQL.query(Repo, "SELECT * FROM #{quote_identifier(physical_table)}", []) do
      {:ok, %{columns: result.columns, rows: result.rows}}
    end
  end

  @doc """
  Resolves the physical source table for a logical table/environment/version.

  This is a lightweight preflight check used by promotion planners to ensure
  a source table actually exists before attempting export/import.
  """
  def source_table_exists(table, env, version) do
    with {:ok, table_name} <- build_table_name(table, env, version),
         {:ok, physical_table} <- resolve_physical_table_name(table, env, version, table_name) do
      {:ok, physical_table}
    end
  end

  @doc """
  Imports rows into a logical table/environment/version.

  Returns `{:ok, row_count}` when successful.
  """
  def import(data, table, env, version, opts \\ [])

  def import(%{columns: cols, rows: rows}, table, env, version, opts)
      when is_list(cols) and is_list(rows) do
    rows = maybe_reject_system_user_rows(table, cols, rows)

    with {:ok, table_name} <- build_table_name(table, env, version),
         {:ok, physical_table} <- resolve_target_table_name(table, env, version, table_name),
         :ok <- validate_columns(cols),
         :ok <- validate_rows(rows, length(cols)),
         {:ok, target_columns} <- table_columns(physical_table),
         {:ok, aligned_columns, aligned_rows} <- align_rows_to_target(cols, rows, target_columns) do
      Repo.transaction(fn ->
        maybe_log_undo_snapshot(physical_table, table, env, version, opts)

        Enum.reduce_while(aligned_rows, 0, fn row, count ->
          primary_remapped_row =
            remap_primary_id_for_existing_record(row, table, aligned_columns)

          case remap_relation_ids(table, aligned_columns, primary_remapped_row) do
            {:ok, remapped_row} ->
              normalized_row = maybe_normalize_tables_metadata_row(table, aligned_columns, remapped_row)

              case upsert_row(physical_table, aligned_columns, normalized_row) do
                :ok ->
                  maybe_cache_entity_id_mapping(table, aligned_columns, row, normalized_row)
                  maybe_sync_record_and_document_meta(table, aligned_columns, normalized_row)
                  {:cont, count + 1}

                {:error, reason} ->
                  Repo.rollback(reason)
              end

            {:error, reason} ->
              Repo.rollback(reason)
          end
        end)
      end)
      |> case do
        {:ok, row_count} -> {:ok, row_count}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def import(_data, _table, _env, _version, _opts), do: {:error, :invalid_payload}

  @doc false
  def build_table_name(table, env, version) do
    table_name = "#{table}_#{env}_#{version}"

    if valid_identifier?(table_name) do
      {:ok, table_name}
    else
      {:error, {:invalid_table_name, table_name}}
    end
  end

  defp maybe_log_undo_snapshot(table_name, table, env, version, opts) do
    if Keyword.get(opts, :log_undo, false) do
      from_env = Keyword.get(opts, :from_env)

      with {:ok, snapshot} <- get_snapshot(table_name),
           {:ok, _log} <- log_undo_snapshot(table, from_env, env, version, snapshot) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    else
      :ok
    end
  end

  defp get_snapshot(table_name) do
    case SQL.query(Repo, "SELECT * FROM #{quote_identifier(table_name)}", []) do
      {:ok, result} -> {:ok, %{columns: result.columns, rows: result.rows}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp log_undo_snapshot(table, from_env, to_env, version, snapshot) do
    safe_snapshot = sanitize_snapshot(snapshot)

    %PromotionLog{}
    |> PromotionLog.changeset(%{
      table: to_string(table),
      from_env: normalize_optional(from_env),
      to_env: to_string(to_env),
      version: to_string(version),
      timestamp: DateTime.utc_now() |> DateTime.truncate(:second),
      data_snapshot: safe_snapshot
    })
    |> Repo.insert()
  end

  defp upsert_row(table_name, columns, row_values) do
    quoted_table = quote_identifier(table_name)
    quoted_columns = Enum.map_join(columns, ", ", &quote_identifier/1)
    placeholders = placeholder_list(length(columns))
    conflict_sql = " ON CONFLICT DO NOTHING"

    sql = "INSERT INTO #{quoted_table} (#{quoted_columns}) VALUES (#{placeholders})#{conflict_sql}"

    case SQL.query(Repo, sql, row_values) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp placeholder_list(size) do
    1..size
    |> Enum.map_join(", ", &"$#{&1}")
  end

  defp validate_columns(columns) do
    if Enum.all?(columns, &valid_identifier?/1) do
      :ok
    else
      {:error, :invalid_columns}
    end
  end

  defp validate_rows(rows, expected_row_size) do
    if Enum.all?(rows, &(is_list(&1) and length(&1) == expected_row_size)) do
      :ok
    else
      {:error, :invalid_rows}
    end
  end

  defp quote_identifier(identifier) when is_binary(identifier) do
    "\"#{String.replace(identifier, "\"", "\"\"")}\""
  end

  defp valid_identifier?(value), do: is_binary(value) and String.match?(value, @identifier_regex)

  defp normalize_optional(nil), do: nil
  defp normalize_optional(value), do: to_string(value)

  defp sanitize_snapshot(%{columns: columns, rows: rows}) when is_list(columns) and is_list(rows) do
    %{
      columns: Enum.map(columns, &sanitize_value/1),
      rows: Enum.map(rows, fn row -> Enum.map(row, &sanitize_value/1) end)
    }
  end

  defp sanitize_snapshot(value), do: sanitize_value(value)

  defp sanitize_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp sanitize_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp sanitize_value(%Date{} = d), do: Date.to_iso8601(d)
  defp sanitize_value(%Time{} = t), do: Time.to_iso8601(t)
  defp sanitize_value(%Decimal{} = d), do: Decimal.to_string(d)

  defp sanitize_value(value) when is_map(value) do
    value
    |> Enum.map(fn {k, v} -> {sanitize_value(k), sanitize_value(v)} end)
    |> Enum.into(%{})
  end

  defp sanitize_value(value) when is_list(value), do: Enum.map(value, &sanitize_value/1)

  defp sanitize_value(value) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>) do
      value
    else
      %{__binary_base64__: Base.encode64(value)}
    end
  end

  defp sanitize_value(value), do: value

  defp resolve_physical_table_name(table, env, version, generated_name) do
    candidates =
      ["#{table}", "#{table}_#{env}", "#{table}_#{version}"]
      |> Kernel.++(env_alias_candidates(table, env, version))
      |> Kernel.++([generated_name])
      |> Enum.uniq()

    case Enum.find(candidates, &table_exists?/1) do
      nil -> {:error, {:source_table_not_found, candidates}}
      found -> {:ok, found}
    end
  end

  defp resolve_target_table_name(table, env, version, generated_name) do
    candidates =
      ["#{table}", "#{table}_#{env}", "#{table}_#{version}"]
      |> Kernel.++(env_alias_candidates(table, env, version))
      |> Kernel.++([generated_name])
      |> Enum.uniq()

    case Enum.find(candidates, &table_exists?/1) do
      nil -> {:error, {:target_table_not_found, candidates}}
      found -> {:ok, found}
    end
  end

  defp env_alias_candidates(table, env, version) do
    case env do
      "staging" -> ["#{table}_dev_#{version}"]
      "production" -> ["#{table}_prod_#{version}"]
      _ -> []
    end
  end

  defp table_exists?(table_name) do
    case SQL.query(Repo, "SELECT to_regclass($1)", ["public.#{table_name}"]) do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  defp maybe_reject_system_user_rows(table, columns, rows) do
    if to_string(table) == "users" do
      system_id = System.get_env("SYSTEM_ID")
      id_index = Enum.find_index(columns, &(&1 == "id"))

      cond do
        is_nil(system_id) or system_id == "" or is_nil(id_index) ->
          rows

        true ->
          Enum.reject(rows, fn row ->
            row
            |> Enum.at(id_index)
            |> same_uuid?(system_id)
          end)
      end
    else
      rows
    end
  end

  defp same_uuid?(value, uuid_string) when is_binary(value) and is_binary(uuid_string) do
    value == uuid_string or
      case Ecto.UUID.dump(uuid_string) do
        {:ok, dumped} -> dumped == value
        :error -> false
      end
  end

  defp same_uuid?(_value, _uuid_string), do: false

  @id_map_table :api2_promotion_id_map

  defp remap_relation_ids(table, columns, row) do
    case safe_table_name(table) do
      nil ->
        {:ok, row}

      table_name ->
        fk_targets = relation_fk_targets(table_name)

        Enum.reduce_while(Enum.with_index(columns), {:ok, row}, fn {col, idx}, {:ok, acc} ->
          case Map.get(fk_targets, col) do
            nil ->
              {:cont, {:ok, acc}}

            target_table ->
              source_id = Enum.at(acc, idx)

              case resolve_fk_target_id(target_table, source_id) do
                {:ok, nil} ->
                  {:cont, {:ok, acc}}

                {:ok, mapped_id} ->
                  {:cont, {:ok, List.replace_at(acc, idx, mapped_id)}}

                {:error, :unresolved} ->
                  {:halt,
                   {:error,
                    {:unresolved_foreign_key_mapping,
                     %{
                       table: table_name,
                       fk_column: col,
                       target_table: target_table,
                       source_id: source_id
                     }}}}
              end
          end
        end)
    end
  end

  defp resolve_fk_target_id(_target_table, nil), do: {:ok, nil}

  defp resolve_fk_target_id(target_table, source_id) do
    case lookup_id_mapping(target_table, source_id) do
      mapped_id when not is_nil(mapped_id) ->
        {:ok, mapped_id}

      nil ->
        if target_id_exists?(target_table, source_id) do
          {:ok, source_id}
        else
          {:error, :unresolved}
        end
    end
  end

  defp target_id_exists?(table, id) do
    sql = "SELECT 1 FROM #{quote_identifier(table)} WHERE id = $1 LIMIT 1"

    case SQL.query(Repo, sql, [id]) do
      {:ok, %{rows: [[1]]}} -> true
      {:ok, _} -> false
      {:error, _} -> false
    end
  end

  defp maybe_cache_entity_id_mapping(table, columns, source_row, final_row) do
    entity = safe_table_name(table)
    source_id = column_value(columns, source_row, "id")
    final_id = column_value(columns, final_row, "id")

    cond do
      is_nil(entity) ->
        :ok

      is_nil(source_id) ->
        :ok

      not is_nil(final_id) and source_id != final_id ->
        cache_id_mapping(entity, source_id, final_id)

      true ->
        case find_target_id_by_best_natural_key(entity, columns, source_row) do
          {:ok, target_id} when not is_nil(target_id) ->
            cache_id_mapping(entity, source_id, target_id)

          _ ->
            :ok
        end
    end
  end

  defp remap_primary_id_for_existing_record(row, table, columns) do
    source_id = column_value(columns, row, "id")

    if is_nil(source_id) do
      row
    else
      entity = safe_table_name(table)

      if is_nil(entity) do
        row
      else
        case find_target_id_by_best_natural_key(entity, columns, row) do
          {:ok, target_id} when not is_nil(target_id) and target_id != source_id ->
            cache_id_mapping(entity, source_id, target_id)
            replace_column_value(columns, row, "id", target_id)

          _ ->
            row
        end
      end
    end
  end

  defp replace_column_value(columns, row, col_name, new_value) do
    case Enum.find_index(columns, &(&1 == col_name)) do
      nil -> row
      idx -> List.replace_at(row, idx, new_value)
    end
  end

  defp natural_key_candidates do
    ["slug", "email", "name", "key", "code", "record_id"]
  end

  defp find_target_id_by_best_natural_key(table, columns, row) do
    available = MapSet.new(columns)

    natural_key_candidates()
    |> Enum.find(fn col ->
      MapSet.member?(available, col) and scalar_key_value?(column_value(columns, row, col))
    end)
    |> case do
      nil ->
        {:ok, nil}

      key_col ->
        find_target_id_by_natural_key(table, key_col, column_value(columns, row, key_col))
    end
  end

  defp scalar_key_value?(value) when is_binary(value), do: true
  defp scalar_key_value?(value) when is_integer(value), do: true
  defp scalar_key_value?(value) when is_float(value), do: true
  defp scalar_key_value?(value) when is_boolean(value), do: true
  defp scalar_key_value?(_), do: false

  defp find_target_id_by_natural_key(table, key_col, key_value) do
    sql =
      "SELECT id FROM #{quote_identifier(table)} WHERE #{quote_identifier(key_col)} = $1 LIMIT 1"

    case SQL.query(Repo, sql, [key_value]) do
      {:ok, %{rows: [[id]]}} -> {:ok, id}
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp column_value(columns, row, col_name) do
    case Enum.find_index(columns, &(&1 == col_name)) do
      nil -> nil
      idx -> Enum.at(row, idx)
    end
  end

  defp ensure_id_map_table do
    case :ets.whereis(@id_map_table) do
      :undefined -> :ets.new(@id_map_table, [:named_table, :public, :set, read_concurrency: true])
      _tid -> @id_map_table
    end
  end

  defp cache_id_mapping(table, source_id, target_id) do
    ensure_id_map_table()
    :ets.insert(@id_map_table, {{to_string(table), source_id}, target_id})
    :ok
  end

  defp lookup_id_mapping(_table, nil), do: nil

  defp lookup_id_mapping(table, source_id) do
    ensure_id_map_table()

    case :ets.lookup(@id_map_table, {to_string(table), source_id}) do
      [{{_, _}, target_id}] -> target_id
      _ -> nil
    end
  end

  defp maybe_sync_record_and_document_meta(table, columns, row) do
    case safe_table_name(table) do
      nil ->
        :ok

      table_name ->
        if table_name in ["records", "documents", "table_meta", "change_events", "promotion_logs"] do
          :ok
        else
          case column_value(columns, row, "id") do
            nil ->
              :ok

            record_id ->
              with {:ok, table_meta} <- fetch_table_meta(table_name),
                   payload <- row_payload(columns, row),
                   :ok <- insert_record_meta(table_meta, record_id, payload),
                   :ok <- upsert_document_meta(table_meta, record_id, payload) do
                :ok
              else
                _ -> :ok
              end
          end
        end
    end
  end

  defp safe_table_name(value) when is_binary(value), do: value
  defp safe_table_name(value) when is_atom(value), do: Atom.to_string(value)
  defp safe_table_name(_), do: nil

  defp maybe_normalize_tables_metadata_row(table, columns, row) do
    if safe_table_name(table) == "tables" do
      name = column_value(columns, row, "name")
      relations = column_value(columns, row, "relations")

      case Enum.find_index(columns, &(&1 == "relations")) do
        nil ->
          row

        rel_idx ->
          relation_rows = normalize_relations(relations)
          name_to_id = tables_name_to_id_map()
          {normalized_relations, dropped_count} = normalize_relation_metadata(relation_rows, name_to_id)

          if dropped_count > 0 and is_binary(name) do
            Logger.warning("Dropped #{dropped_count} invalid relation entr#{if dropped_count == 1, do: "y", else: "ies"} while importing tables row #{name}")
          end

          List.replace_at(row, rel_idx, normalized_relations)
      end
    else
      row
    end
  end

  defp tables_name_to_id_map do
    case SQL.query(Repo, "SELECT name, id::text FROM tables WHERE name IS NOT NULL", []) do
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, %{}, fn [name, id], acc ->
          if is_binary(name) and is_binary(id), do: Map.put(acc, name, id), else: acc
        end)

      _ ->
        %{}
    end
  end

  defp normalize_relation_metadata(relations, name_to_id) when is_list(relations) do
    Enum.reduce(relations, {[], 0}, fn rel, {acc, dropped} ->
      case normalize_relation_entry(rel, name_to_id) do
        nil -> {acc, dropped + 1}
        value -> {[value | acc], dropped}
      end
    end)
    |> then(fn {acc, dropped} -> {Enum.reverse(acc), dropped} end)
  end

  defp normalize_relation_entry(rel, name_to_id) when is_map(rel) do
    with {:ok, rel1} <- normalize_relation_side(rel, "table", name_to_id, true),
         {:ok, rel2} <- normalize_relation_side(rel1, "references_table", name_to_id, true),
         {:ok, rel3} <- normalize_relation_side(rel2, "through_table", name_to_id, relation_requires_through_table?(rel2)) do
      rel3
    else
      :drop -> nil
    end
  end

  defp normalize_relation_entry(_rel, _name_to_id), do: nil

  defp normalize_relation_side(rel, key, name_to_id, required?) do
    case map_get(rel, key) do
      %{} = side ->
        side_name = map_get(side, "name")
        resolved_id = if is_binary(side_name), do: Map.get(name_to_id, side_name), else: nil

        cond do
          not is_binary(side_name) or side_name == "" ->
            if required?, do: :drop, else: {:ok, rel}

          is_binary(resolved_id) ->
            {:ok, Map.put(rel, key, Map.put(side, "id", resolved_id))}

          true ->
            :drop
        end

      _ ->
        if required?, do: :drop, else: {:ok, rel}
    end
  end

  defp relation_requires_through_table?(rel) when is_map(rel) do
    map_get(rel, "relation_type") == "many-to-many"
  end

  defp fetch_table_meta(table_name) do
    sql = "SELECT id, acl_default FROM tables WHERE name = $1 LIMIT 1"

    case SQL.query(Repo, sql, [table_name]) do
      {:ok, %{rows: [[table_id, acl_default]]}} ->
        {:ok, %{id: table_id, acl_default: acl_default || default_acl(), name: table_name}}

      _ ->
        {:error, :table_meta_not_found}
    end
  end

  defp insert_record_meta(table_meta, record_id, payload) do
    system_id = system_id_binary()

    sql = """
    INSERT INTO records
    (id, inserted_at, updated_at, acl, created_by, updated_by, table_name, record_id, table_id, old_value, new_value, data_type)
    VALUES (gen_random_uuid(), timezone('utc', now()), timezone('utc', now()), $1, $2, $2, $3, $4, $5, $6, $6, 'record')
    """

    case SQL.query(Repo, sql, [table_meta.acl_default, system_id, table_meta.name, record_id, table_meta.id, payload]) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
  end

  defp upsert_document_meta(table_meta, record_id, payload) do
    system_id = system_id_binary()

    sql = """
    INSERT INTO documents
    (id, inserted_at, updated_at, acl, created_by, updated_by, table_name, record_id, table_id, value, data_type)
    VALUES (gen_random_uuid(), timezone('utc', now()), timezone('utc', now()), $1, $2, $2, $3, $4, $5, $6, 'record')
    ON CONFLICT (table_name, record_id) DO UPDATE
      SET value = EXCLUDED.value,
          acl = EXCLUDED.acl,
          updated_by = EXCLUDED.updated_by,
          updated_at = EXCLUDED.updated_at
    """

    case SQL.query(Repo, sql, [table_meta.acl_default, system_id, table_meta.name, record_id, table_meta.id, payload]) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
  end

  defp row_payload(columns, row) do
    columns
    |> Enum.zip(row)
    |> Enum.into(%{}, fn {k, v} -> {k, sanitize_json_value(v)} end)
  end

  defp sanitize_json_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp sanitize_json_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp sanitize_json_value(%Date{} = d), do: Date.to_iso8601(d)
  defp sanitize_json_value(%Time{} = t), do: Time.to_iso8601(t)
  defp sanitize_json_value(%Decimal{} = d), do: Decimal.to_string(d)

  defp sanitize_json_value(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        uuid

      :error ->
        if String.valid?(value) and not String.contains?(value, <<0>>) do
          value
        else
          %{__binary_base64__: Base.encode64(value)}
        end
    end
  end

  defp sanitize_json_value(value) when is_map(value) do
    value
    |> Enum.map(fn {k, v} -> {sanitize_json_value(k), sanitize_json_value(v)} end)
    |> Enum.into(%{})
  end

  defp sanitize_json_value(value) when is_list(value), do: Enum.map(value, &sanitize_json_value/1)
  defp sanitize_json_value(value), do: value

  defp system_id do
    case System.get_env("SYSTEM_ID") do
      nil -> "00000000-0000-0000-0000-000000000000"
      "" -> "00000000-0000-0000-0000-000000000000"
      value -> value
    end
  end

  defp system_id_binary do
    system_id()
    |> Ecto.UUID.dump()
    |> case do
      {:ok, dumped} -> dumped
      :error -> Ecto.UUID.dump!("00000000-0000-0000-0000-000000000000")
    end
  end

  defp default_acl do
    %{
      "roles" => [],
      "users" => [],
      "groups" => [],
      "match_all" => false,
      "match_any" => false,
      "match_none" => true
    }
  end

  defp relation_fk_targets(table) do
    relations_for_table(table)
    |> Enum.reduce(%{}, fn rel, acc ->
      table_meta = map_get(rel, "table")
      refs_meta = map_get(rel, "references_table")

      with true <- is_map(table_meta),
           true <- is_map(refs_meta),
           ^table <- map_get(table_meta, "name"),
           fk_col when is_binary(fk_col) <- map_get(table_meta, "column"),
           ref_table when is_binary(ref_table) <- map_get(refs_meta, "name"),
           "id" <- map_get(refs_meta, "column") do
        Map.put(acc, fk_col, ref_table)
      else
        _ -> acc
      end
    end)
  end

  defp relations_for_table(table) do
    ensure_id_map_table()
    cache_key = {:relations, table}

    case :ets.lookup(@id_map_table, cache_key) do
      [{^cache_key, relations}] ->
        relations

      _ ->
        sql = "SELECT relations FROM tables WHERE name = $1 LIMIT 1"

        relations =
          case SQL.query(Repo, sql, [table]) do
            {:ok, %{rows: [[rels]]}} -> normalize_relations(rels)
            _ -> []
          end

        :ets.insert(@id_map_table, {cache_key, relations})
        relations
    end
  end

  defp normalize_relations(rels) when is_list(rels) do
    Enum.filter(rels, &is_map/1)
  end

  defp normalize_relations(rels) when is_map(rels), do: [rels]
  defp normalize_relations(_), do: []

  defp map_get(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(map, fn
          {k, v} when is_atom(k) ->
            if Atom.to_string(k) == key, do: v, else: nil

          _ -> nil
        end)
    end
  end

  defp table_columns(table_name) do
    sql = """
    SELECT column_name
    FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = $1
    ORDER BY ordinal_position
    """

    case SQL.query(Repo, sql, [table_name]) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [c] -> c end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp align_rows_to_target(source_columns, source_rows, target_columns) do
    target_set = MapSet.new(target_columns)

    kept =
      source_columns
      |> Enum.with_index()
      |> Enum.filter(fn {col, _idx} -> MapSet.member?(target_set, col) end)

    kept_columns = Enum.map(kept, fn {col, _idx} -> col end)
    kept_indices = Enum.map(kept, fn {_col, idx} -> idx end)

    cond do
      kept_columns == [] ->
        {:error, :no_shared_columns}

      "id" not in kept_columns ->
        {:error, :id_column_missing_in_target}

      true ->
        aligned_rows =
          Enum.map(source_rows, fn row ->
            Enum.map(kept_indices, &Enum.at(row, &1))
          end)

        {:ok, kept_columns, aligned_rows}
    end
  end
end
