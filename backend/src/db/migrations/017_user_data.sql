-- v92f: cloud backup for phone-only preferences (exercise history, awards,
-- avatar, themes, settings). Account, contacts, PINs, chat and billing were
-- already durable in Postgres; these local keys were lost on reinstall.
CREATE TABLE IF NOT EXISTS user_data (
  user_id TEXT PRIMARY KEY,
  data_enc BYTEA NOT NULL,
  updated_at BIGINT NOT NULL
);
