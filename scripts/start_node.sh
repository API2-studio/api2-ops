#!/usr/bin/env sh
set -eu

if [ -z "${NODE_NAME:-}" ]; then
  echo "NODE_NAME is required (example: ops or source@source)"
  exit 1
fi

if [ -z "${ERLANG_COOKIE:-}" ]; then
  echo "ERLANG_COOKIE is required"
  exit 1
fi

export RELEASE_DISTRIBUTION="${RELEASE_DISTRIBUTION:-name}"
export RELEASE_NODE="$NODE_NAME"
export RELEASE_COOKIE="$ERLANG_COOKIE"

if [ "${RELEASE_DISTRIBUTION:-name}" = "sname" ]; then
  exec elixir --sname "$NODE_NAME" --cookie "$ERLANG_COOKIE" -S mix run --no-halt
else
  exec elixir --name "$NODE_NAME" --cookie "$ERLANG_COOKIE" -S mix run --no-halt
fi
