# API2 Umbrella

`api2_umbrella` is a multi-app Elixir project for promoting data between instances/environments.

NOTE: This application requires a secrets folder at root with a folder inside that called licenses, which contains the public key for license verification.

In order to run this application, you will need to obtain license keys from the API2 and place the public key in `secrets/licenses/public_key.b64`. Additionally, you will need to set the `API2_LICENSE_KEY` environment variable to a valid license token. Without these steps, the application will not function properly or start at all.

## Overview

The intended model is:
- Source instance exports versioned table data.
- Destination instance imports the data with upsert semantics.
- Promotion snapshots are logged so rollback is possible.
- Data movement can happen over API2 endpoints or direct Erlang RPC between distributed Elixir nodes.

## Apps

- `apps/api2_core`: shared database primitives (`Repo`, schemas like `PromotionLog` and `TableMeta`).
- `apps/api2_promotion`: orchestration and sync logic for export/import/rollback workflows.

## Current Focus

The active implementation is centered in `api2_promotion`, with these key modules:
- `Api2Promotion`: public façade.
- `Api2Promotion.Coordinator`: environment-to-environment promotion orchestration.
- `Api2Promotion.Sync`: row export/import and undo snapshot logging.
- `Api2Promotion.Undo`: rollback module restoring latest destination snapshot.

See the detailed module/function docs in [apps/api2_promotion/README.md](/Users/admin/Downloads/api2_umbrella/apps/api2_promotion/README.md).

## Product Goals

### 1. Reliable instance-to-instance migration
- Support one API2 instance promoting data to another instance safely.
- Support both transport modes:
  - Distributed Elixir (`:rpc`) for trusted network/internal clusters.
  - API-based transfer for cross-network or controlled access scenarios.

### 2. Deterministic versioned promotion
- Promote only tables belonging to an explicit `{environment, version}`.
- Keep promotions idempotent (repeatable without data corruption).
- Require explicit promotion logs for auditing.

### 3. Reversible operations
- Snapshot destination data before import when `log_undo: true`.
- Provide table-level rollback from the most recent snapshot.
- Keep rollback and promotion operations observable and traceable.

### 4. Operable umbrella architecture
- Keep `api2_core` focused on shared infra and schemas.
- Keep promotion behavior and orchestration in `api2_promotion`.
- Add tests that validate promotion, partial failures, and rollback correctness.

## Docker Setup

Container assets in this repo:
- [Dockerfile](/Users/admin/Downloads/api2_umbrella/Dockerfile)
- [docker-compose.yml](/Users/admin/Downloads/api2_umbrella/docker-compose.yml)
- [scripts/start_node.sh](/Users/admin/Downloads/api2_umbrella/scripts/start_node.sh)
- [config/runtime.exs](/Users/admin/Downloads/api2_umbrella/config/runtime.exs)
- [docker/initdb/source/01_schema.sql](/Users/admin/Downloads/api2_umbrella/docker/initdb/source/01_schema.sql)
- [docker/initdb/dest/01_schema.sql](/Users/admin/Downloads/api2_umbrella/docker/initdb/dest/01_schema.sql)

### Prerequisites

- Docker Desktop (or Docker Engine + Compose plugin) installed and running.
- Access to pull `registry.gitlab.com/kairos0ne/canopus-api:latest`.
- Optional: authenticated pull if your registry requires login.

### Services and Architecture

`docker-compose.yml` brings up:

- `postgres_staging` and `postgres_production` (separate DBs).
- shared infra: `elasticsearch`, `zookeeper`, `kafka`, `kafka_ui`.
- `api2_staging` and `api2_production` (external canopus-api images).
- `api2_ops` (this umbrella app image built locally) for promotion orchestration.

Distributed node names/cookie used by compose:

- `staging@staging`
- `production@production`
- `ops@ops`
- cookie: `api2_cookie`

### Environment Files

Compose reads:

- `.env.staging` for staging services.
- `.env.production` for production services.

Before first run, review at minimum:

- `POSTGRES_*`
- `ADMIN_*`
- `ELASTIC_*`
- `KAFKA_*`
- `COMPOSE_PROJECT_NAME`

### Start the Stack

```bash
docker compose up --build -d
```

### Verify Health

Check container status:

```bash
docker compose ps
```

Follow startup logs:

```bash
docker compose logs -f postgres_staging postgres_production api2_staging api2_production api2_ops
```

Infra quick checks:

- Elasticsearch: `http://localhost:9200`
- Kafka UI: `http://localhost:8090/kafka-ui`

### Open an Interactive Shell on Ops Node

```bash
docker exec -it api2_ops iex --name cli@ops --cookie api2_cookie --remsh ops@ops
```

### Run Promotion from Staging to Production

Inside the remote shell:

```elixir
Node.connect(:"staging@staging")
Node.connect(:"production@production")
Api2Promotion.promote("staging", "production", "v1", :"staging@staging")
```

### Run Full Database Sync (Optional)

Inside the remote shell:

```elixir
Api2Promotion.sync_database(
  source_db_url: "postgres://postgres:postgres@postgres_staging:5432/canopus_staging",
  dest_db_url: "postgres://postgres:postgres@postgres_production:5432/canopus_production"
)
```

### Rollback Example

Inside the remote shell:

```elixir
Api2Promotion.rollback("users", "production", "v1")
```

### Inspect Destination Data

```bash
docker exec -it api2_postgres_production psql -U postgres -d canopus_production -c "select * from users_production_v1 order by id;"
```

### Common Operations

Rebuild only ops image and restart ops:

```bash
docker compose up -d --build api2_ops
```

Restart a single service:

```bash
docker compose restart api2_ops
```

Stop all services:

```bash
docker compose down
```

Stop and remove volumes (destructive):

```bash
docker compose down -v
```

## Near-Term Build Plan

1. Add end-to-end tests for:
   - happy-path promotion,
   - RPC failure handling,
   - rollback integrity.

## LiveView Sync Console

This repo now includes a Phoenix LiveView frontend app:

- `apps/api2_web`

It provides:

- Web console at `/` for all sync operations.
- JSON endpoints for each operation under `/api/sync/*`.
- Theme tokens aligned to API2 color naming (`rock-blue`, `pickled`, `surf`, `bright-sun`).

### Run locally

From repo root:

```bash
mix deps.get
WEB_PORT=4001 DATABASE_URL=ecto://postgres:postgres@localhost:5432/canopus_production mix phx.server
```

Then open:

- `http://localhost:4001/`

### Sync HTTP endpoints

- `POST /api/sync/promote`
- `POST /api/sync/export`
- `POST /api/sync/import`
- `POST /api/sync/rollback`
- `POST /api/sync/rollback_to`
- `POST /api/sync/track_change`
- `POST /api/sync/env_status`
- `POST /api/sync/sync_database`
- `POST /api/sync/create_version`

## CLI for Sync Endpoints

A small CLI is available at:

- [scripts/api2](/Users/admin/Downloads/api2_umbrella/scripts/api2)

Install with `make`:

```bash
# System install (typically requires sudo)
make install

# User-local install (no sudo)
make install-user
```

Uninstall:

```bash
make uninstall
make uninstall-user
```

Make it executable once:

```bash
chmod +x scripts/api2
```

Use host-based routing via nginx (examples):

```bash
./scripts/api2 --base-url http://ops.localhost env_status --left-env staging --right-env production --version v1

./scripts/api2 --base-url http://ops.localhost promote \
  --from-env staging \
  --to-env production \
  --version v1 \
  --remote-node dynamic@staging \
  --source-db-url postgres://postgres:po5tgre5@postgres_staging:5432/canopus_staging
```

Raw mode (send full JSON payload directly):

```bash
./scripts/api2 --base-url http://ops.localhost raw promote \
  --payload '{"from_env":"staging","to_env":"production","version":"v1","remote_node":"dynamic@staging"}'
```

You can also set defaults:

```bash
export API2_BASE_URL=http://ops.localhost
export API2_AUTH_HEADER="Authorization: Bearer <token>"
./scripts/api2 env_status --left-env staging --right-env production --version v1
```

### Shell Completion

Bash (current shell):

```bash
source scripts/completion/api2.bash
```

Bash (persist):

```bash
echo 'source /Users/admin/Downloads/api2_umbrella/scripts/completion/api2.bash' >> ~/.bashrc
```

Zsh (current shell):

```bash
fpath=(/Users/admin/Downloads/api2_umbrella/scripts/completion $fpath)
autoload -Uz compinit && compinit
```

Zsh (persist):

```bash
cat >> ~/.zshrc <<'EOF'
fpath=(/Users/admin/Downloads/api2_umbrella/scripts/completion $fpath)
autoload -Uz compinit
compinit
EOF
```

## Enterprise License Protection

You cannot fully protect source code in a git repo with a license key alone. The enterprise pattern is to enforce licensing at runtime, in server-side control paths.

This repo now includes a signed-license enforcement baseline:

- License verification module: `Api2Core.Licensing`
- Request gate plug: `Api2Web.Plugs.LicenseEnforcer`
- Status endpoint: `GET /api/license/status`
- Issuance tooling has moved to a dedicated repo: `~/Sites/canopus-lic`

### 1. Generate offline signing keys (in canopus-lic)

```bash
cd ~/Sites/canopus-lic
mix deps.get
mix canopus.license gen_keys --out-dir ./keys
```

Files created:

- `~/Sites/canopus-lic/keys/public_key.b64` (deploy with app)
- `~/Sites/canopus-lic/keys/private_key.b64` (keep offline; never deploy)

### 2. Issue a license token

```bash
cd ~/Sites/canopus-lic
mix canopus.license issue \
  --private-key ./keys/private_key.b64 \
  --subject acme-corp \
  --plan enterprise \
  --days 365 \
  --installation-id prod-cluster-1
```

### 3. Configure runtime env vars

Required:

- `API2_LICENSE_PUBLIC_KEY_BASE64` (contents of `public_key.b64`)
- `API2_LICENSE_KEY` (token generated by `mix canopus.license issue`)

Optional hardening:

- `API2_INSTALLATION_ID` (bind license to a specific install)
- `API2_LICENSE_ISSUER` (default: `api2-licensing`)
- `API2_LICENSE_AUDIENCE` (default: `api2`)
- `API2_LICENSE_CLOCK_SKEW_SECONDS` (default: `60`)
- `API2_LICENSE_ENFORCEMENT` (`off`/`false` disables checks; do not disable in prod)

### 4. Enforcement behavior

- All `/api/sync/*` endpoints and the LiveView dashboard are blocked if license validation fails.
- Failure response: HTTP `402` with JSON reason code.
- `/api/license/status` remains available for diagnostics.

### 5. Enterprise operating model

- Keep private key in KMS/HSM-backed licensing service.
- Rotate signing keys on a fixed schedule; overlap trusted public keys during migration.
- Issue short-lived licenses (for example 30-90 days) with automated renewal.
- Keep `jti` issuance logs for audit/revocation history.
- Pair license checks with authN/authZ and telemetry alerts on license failures.

### Post-promotion rebuild/caches

Promotion now runs post-promotion hooks automatically for logical metadata tables:

- `tables`: rebuild tables + refresh tables cache + recompile table/view schemas
- `views`: rebuild views + refresh views cache + recompile table/view schemas
- `endpoints`: rebuild endpoints + refresh endpoints cache
- `channels`: rebuild channels + refresh channels cache

Wire your runtime actions via `config :api2_promotion, :post_promotion_actions, ...` (see app README for callback format).
