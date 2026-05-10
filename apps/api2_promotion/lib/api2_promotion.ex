defmodule Api2Promotion do
  @moduledoc """
  The Api2Promotion umbrella app main module.

  Provides functions to promote data between environments,
  export/import data, and rollback promotions.

  This module wraps the key functionality exposed by
  Coordinator, Sync, and Undo modules.
  """

  alias Api2Promotion.{ChangeTracker, Coordinator, DatabaseSync, Sync, Undo, Versioning}

  @doc """
  Promote all tables from one environment to another for a given version.

  Uses RPC to pull data from remote node and import locally,
  logging snapshots for undo support.
  """
  def promote(from_env, to_env, version, remote_node, opts \\ []) do
    Coordinator.promote_env(from_env, to_env, version, remote_node, opts)
  end

  @doc """
  Export data for a table from a given environment and version.
  """
  def export(table, env, version) do
    Sync.export(table, env, version)
  end

  @doc """
  Import data into a table for a given environment and version.

  Optionally logs undo snapshot with `log_undo: true`.
  """
  def import(data, table, env, version, opts \\ []) do
    Sync.import(data, table, env, version, opts)
  end

  @doc """
  Roll back a promotion by restoring the last saved snapshot.
  """
  def rollback(table, env, version) do
    Undo.rollback(table, env, version)
  end

  @doc """
  Roll back a promotion to a specific snapshot selector.

  Supported selectors:
  - `:latest`
  - `{:log_id, id}`
  - `{:at, datetime}` where datetime can be `DateTime`, `NaiveDateTime`, or ISO8601 string.
  """
  def rollback_to(table, env, version, selector) do
    Undo.rollback_to(table, env, version, selector)
  end

  @doc """
  Records a change event for a table/environment/version.

  Use this for dev writes so environment drift can be tracked.
  """
  def track_change(table, env, version, opts \\ []) do
    ChangeTracker.record_change(table, env, version, opts)
  end

  @doc """
  Compares two environments and reports which one is ahead per table for a version.
  """
  def env_status(left_env, right_env, version) do
    ChangeTracker.env_status(left_env, right_env, version)
  end

  @doc """
  Full Postgres DB sync using pg_dump/pg_restore.

  See `Api2Promotion.DatabaseSync.sync/1` for options.
  """
  def sync_database(opts) do
    DatabaseSync.sync(opts)
  end

  @doc """
  Creates a new environment version from an existing version.

  Example:
    create_version("dev", "v0", "v1")
  """
  def create_version(env, from_version, to_version, opts \\ []) do
    Versioning.create_version(env, from_version, to_version, opts)
  end
end
