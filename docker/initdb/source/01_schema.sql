CREATE TABLE IF NOT EXISTS table_meta (
  id BIGSERIAL PRIMARY KEY,
  name TEXT NOT NULL,
  environment TEXT NOT NULL,
  version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS promotion_logs (
  id BIGSERIAL PRIMARY KEY,
  "table" TEXT NOT NULL,
  from_env TEXT,
  to_env TEXT NOT NULL,
  version TEXT NOT NULL,
  "timestamp" TIMESTAMPTZ NOT NULL,
  data_snapshot JSONB NOT NULL
);

CREATE TABLE IF NOT EXISTS change_events (
  id BIGSERIAL PRIMARY KEY,
  "table" TEXT NOT NULL,
  env TEXT NOT NULL,
  version TEXT NOT NULL,
  change_type TEXT NOT NULL,
  source TEXT,
  details JSONB,
  inserted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS users_dev_v1 (
  id BIGINT PRIMARY KEY,
  email TEXT NOT NULL,
  full_name TEXT,
  inserted_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW()
);

INSERT INTO users_dev_v1 (id, email, full_name)
VALUES
  (1, 'alice@example.com', 'Alice Source'),
  (2, 'bob@example.com', 'Bob Source')
ON CONFLICT (id) DO NOTHING;

INSERT INTO table_meta (name, environment, version)
VALUES ('users', 'dev', 'v1')
ON CONFLICT DO NOTHING;
