FROM elixir:1.18

ENV MIX_ENV=prod

RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential git ca-certificates postgresql-client && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY mix.exs mix.lock ./
COPY apps/api2_core/mix.exs apps/api2_core/mix.exs
COPY apps/api2_promotion/mix.exs apps/api2_promotion/mix.exs
COPY apps/api2_web/mix.exs apps/api2_web/mix.exs

RUN mix local.hex --force && mix local.rebar --force
RUN mix deps.get --only prod

COPY config config
COPY apps apps
COPY scripts scripts

RUN mix compile

CMD ["/app/scripts/start_node.sh"]
