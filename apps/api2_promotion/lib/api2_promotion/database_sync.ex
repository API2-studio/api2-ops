defmodule Api2Promotion.DatabaseSync do
  @moduledoc """
  Full PostgreSQL database sync using native dump/restore tools.

  This path is intended to cover broad DB surface area (DDL, constraints, indexes,
  triggers, functions, views, sequences, and optionally global objects like roles).
  """

  @type mode :: :schema_only | :full
  @type selector :: :latest | {:log_id, integer()} | {:at, DateTime.t() | NaiveDateTime.t() | String.t()}

  @doc """
  Syncs a source Postgres database into destination using `pg_dump` + `pg_restore`.

  Required options:
  - `:source_db_url`
  - `:dest_db_url`

  Optional options:
  - `:mode` (`:schema_only` or `:full`, default `:full`)
  - `:include_globals` (default `false`)
  - `:dry_run` (default `false`)
  - `:tmp_dir` (default system temp dir)
  """
  def sync(opts) do
    with :ok <- ensure_exec("pg_dump"),
         :ok <- ensure_exec("pg_restore"),
         {:ok, source_db_url} <- fetch_required(opts, :source_db_url),
         {:ok, dest_db_url} <- fetch_required(opts, :dest_db_url),
         {:ok, mode} <- validate_mode(Keyword.get(opts, :mode, :full)) do
      include_globals = Keyword.get(opts, :include_globals, false)
      dry_run = Keyword.get(opts, :dry_run, false)
      tmp_dir = Keyword.get(opts, :tmp_dir, System.tmp_dir!())

      if dry_run do
        {:ok, dry_run_plan(source_db_url, dest_db_url, mode, include_globals)}
      else
        run_sync(source_db_url, dest_db_url, mode, include_globals, tmp_dir)
      end
    end
  end

  defp run_sync(source_db_url, dest_db_url, mode, include_globals, tmp_dir) do
    run_id = System.unique_integer([:positive, :monotonic])
    dump_file = Path.join(tmp_dir, "api2_sync_#{run_id}.dump")
    globals_file = Path.join(tmp_dir, "api2_sync_#{run_id}_globals.sql")

    dump_args =
      ["--format=custom", "--no-owner", "--no-privileges", "--dbname=#{source_db_url}", "--file=#{dump_file}"] ++
        mode_args(mode)

    restore_args = ["--clean", "--if-exists", "--no-owner", "--no-privileges", "--dbname=#{dest_db_url}", dump_file]

    with {:ok, _} <- run_command("pg_dump", dump_args),
         {:ok, _} <- run_command("pg_restore", restore_args),
         {:ok, globals_result} <- maybe_sync_globals(source_db_url, dest_db_url, include_globals, globals_file) do
      cleanup_files([dump_file, globals_file])

      {:ok,
       %{
         mode: mode,
         include_globals: include_globals,
         globals: globals_result
       }}
    else
      {:error, reason} = error ->
        cleanup_files([dump_file, globals_file])
        {:error, reason || error}
    end
  end

  defp maybe_sync_globals(_source_db_url, _dest_db_url, false, _globals_file), do: {:ok, :skipped}

  defp maybe_sync_globals(source_db_url, dest_db_url, true, globals_file) do
    with :ok <- ensure_exec("pg_dumpall"),
         :ok <- ensure_exec("psql"),
         {:ok, source_conn} <- dbname_to_host_args(source_db_url),
         {:ok, dest_conn} <- dbname_to_host_args(dest_db_url),
         {:ok, _} <- run_command("pg_dumpall", source_conn ++ ["--globals-only", "--file=#{globals_file}"]),
         {:ok, _} <- run_command("psql", dest_conn ++ ["--set=ON_ERROR_STOP=1", "--file=#{globals_file}"]) do
      {:ok, :applied}
    end
  end

  defp mode_args(:schema_only), do: ["--schema-only"]
  defp mode_args(:full), do: []

  defp validate_mode(mode) when mode in [:schema_only, :full], do: {:ok, mode}
  defp validate_mode(_), do: {:error, {:invalid_mode, "expected :schema_only or :full"}}

  defp fetch_required(opts, key) do
    case Keyword.get(opts, key) do
      nil -> {:error, {:missing_option, key}}
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:invalid_option, key}}
    end
  end

  defp dry_run_plan(source_db_url, dest_db_url, mode, include_globals) do
    dump_file = "/tmp/api2_sync.dump"
    globals_file = "/tmp/api2_sync_globals.sql"

    commands = [
      ["pg_dump", ["--format=custom", "--no-owner", "--no-privileges", "--dbname=#{redact_db_url(source_db_url)}", "--file=#{dump_file}"] ++ mode_args(mode)],
      ["pg_restore", ["--clean", "--if-exists", "--no-owner", "--no-privileges", "--dbname=#{redact_db_url(dest_db_url)}", dump_file]]
    ]

    globals =
      if include_globals do
        [
          ["pg_dumpall", (dbname_to_host_args_for_display(source_db_url) ++ ["--globals-only", "--file=#{globals_file}"])],
          ["psql", (dbname_to_host_args_for_display(dest_db_url) ++ ["--set=ON_ERROR_STOP=1", "--file=#{globals_file}"])]
        ]
      else
        []
      end

    %{
      mode: mode,
      include_globals: include_globals,
      commands: commands ++ globals
    }
  end

  defp run_command(executable, args) do
    case System.cmd(executable, args, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, {:command_failed, executable, status, output}}
    end
  end

  defp ensure_exec(name) do
    case System.find_executable(name) do
      nil -> {:error, {:missing_executable, name}}
      _ -> :ok
    end
  end

  defp dbname_to_host_args(url) do
    with %URI{} = uri <- URI.parse(url),
         true <- is_binary(uri.host),
         true <- is_binary(uri.path),
         db when db != "" <- String.trim_leading(uri.path, "/") do
      user_args = if uri.userinfo, do: ["--username=#{userinfo_user(uri.userinfo)}"], else: []
      port_args = if uri.port, do: ["--port=#{uri.port}"], else: []
      {:ok, ["--host=#{uri.host}", "--dbname=#{db}"] ++ user_args ++ port_args}
    else
      _ -> {:error, {:invalid_db_url, url}}
    end
  end

  defp dbname_to_host_args_for_display(url) do
    case dbname_to_host_args(url) do
      {:ok, args} -> args
      _ -> ["--dbname=<invalid-url>"]
    end
  end

  defp userinfo_user(userinfo) do
    userinfo
    |> String.split(":", parts: 2)
    |> List.first()
  end

  defp redact_db_url(url) do
    uri = URI.parse(url)

    redacted_userinfo =
      case uri.userinfo do
        nil -> nil
        userinfo -> "#{userinfo_user(userinfo)}:****"
      end

    uri
    |> Map.put(:userinfo, redacted_userinfo)
    |> URI.to_string()
  end

  defp cleanup_files(files) do
    Enum.each(files, fn file ->
      if is_binary(file) and File.exists?(file) do
        File.rm(file)
      end
    end)
  end
end
