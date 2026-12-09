-- Separa o carimbo de sincronizacao do servidor (server_synced_at) do LWW do cliente (updated_at)
-- e cria indices compostos para paginacao deterministica por cursor e compactacao de tombstones.

ALTER TABLE vocabulary_entries
  ADD COLUMN IF NOT EXISTS server_synced_at timestamptz NOT NULL DEFAULT now();

ALTER TABLE transcriptions
  ADD COLUMN IF NOT EXISTS server_synced_at timestamptz NOT NULL DEFAULT now();

ALTER TABLE correction_prompts
  ADD COLUMN IF NOT EXISTS server_synced_at timestamptz NOT NULL DEFAULT now();

ALTER TABLE user_preferences
  ADD COLUMN IF NOT EXISTS server_synced_at timestamptz NOT NULL DEFAULT now();

CREATE INDEX IF NOT EXISTS vocabulary_entries_user_synced_idx
  ON vocabulary_entries (user_id, server_synced_at ASC, id ASC);

CREATE INDEX IF NOT EXISTS transcriptions_user_synced_idx
  ON transcriptions (user_id, server_synced_at ASC, id ASC);

CREATE INDEX IF NOT EXISTS correction_prompts_user_synced_idx
  ON correction_prompts (user_id, server_synced_at ASC, id ASC);

CREATE INDEX IF NOT EXISTS user_preferences_user_synced_idx
  ON user_preferences (user_id, server_synced_at ASC);

CREATE INDEX IF NOT EXISTS vocabulary_entries_deleted_idx
  ON vocabulary_entries (deleted_at)
  WHERE deleted_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS transcriptions_deleted_idx
  ON transcriptions (deleted_at)
  WHERE deleted_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS correction_prompts_deleted_idx
  ON correction_prompts (deleted_at)
  WHERE deleted_at IS NOT NULL;
