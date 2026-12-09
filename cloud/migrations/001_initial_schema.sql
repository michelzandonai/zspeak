CREATE TABLE IF NOT EXISTS schema_migrations (
  version text PRIMARY KEY,
  applied_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS users (
  id uuid PRIMARY KEY,
  email text NOT NULL,
  name text NOT NULL,
  password_hash text NOT NULL,
  entitlements text[] NOT NULL DEFAULT ARRAY['zspeak-desktop', 'zspeak-mobile'],
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  disabled_at timestamptz
);

CREATE UNIQUE INDEX IF NOT EXISTS users_email_lower_uq
  ON users (lower(email));

CREATE TABLE IF NOT EXISTS user_sessions (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  token_hash text NOT NULL UNIQUE,
  device_name text,
  device_platform text NOT NULL DEFAULT 'web'
    CHECK (device_platform IN ('ios', 'macos', 'android', 'windows', 'web')),
  app_version text,
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS user_sessions_active_idx
  ON user_sessions (user_id, revoked_at, expires_at);

CREATE TABLE IF NOT EXISTS vocabulary_entries (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  term text NOT NULL,
  aliases jsonb NOT NULL DEFAULT '[]'::jsonb,
  weight real NOT NULL DEFAULT 10.0,
  context text NOT NULL DEFAULT 'global'
    CHECK (context IN ('global', 'dev')),
  is_enabled boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz
);

CREATE UNIQUE INDEX IF NOT EXISTS vocabulary_entries_user_term_active_uq
  ON vocabulary_entries (user_id, lower(term))
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS vocabulary_entries_user_updated_idx
  ON vocabulary_entries (user_id, updated_at);

CREATE TABLE IF NOT EXISTS transcriptions (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  source_record_id uuid REFERENCES transcriptions(id) ON DELETE SET NULL,
  text text NOT NULL,
  recorded_at timestamptz NOT NULL,
  model_name text NOT NULL,
  duration_seconds double precision,
  processing_ms integer,
  target_app_name text,
  origin text NOT NULL DEFAULT 'local'
    CHECK (origin IN ('local', 'mobile', 'file')),
  device_name text,
  device_platform text,
  speaker_names jsonb,
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz
);

CREATE INDEX IF NOT EXISTS transcriptions_user_recorded_idx
  ON transcriptions (user_id, recorded_at DESC);

CREATE INDEX IF NOT EXISTS transcriptions_user_updated_idx
  ON transcriptions (user_id, updated_at);

CREATE TABLE IF NOT EXISTS correction_prompts (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name text NOT NULL,
  system_prompt text NOT NULL,
  is_active boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz
);

CREATE INDEX IF NOT EXISTS correction_prompts_user_updated_idx
  ON correction_prompts (user_id, updated_at);

CREATE TABLE IF NOT EXISTS user_preferences (
  user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  preferences jsonb NOT NULL DEFAULT '{}'::jsonb,
  updated_at timestamptz NOT NULL DEFAULT now()
);
