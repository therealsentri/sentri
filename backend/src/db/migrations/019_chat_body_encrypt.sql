-- v94: chat bodies are encrypted at rest with FieldCrypto (AES-256-GCM).
-- 013_chat.sql already created body_enc BYTEA NOT NULL for the standard schema.
-- This migration makes that invariant explicit and safely upgrades any database
-- that still has a legacy plaintext `body` column:
--  - legacy plaintext is staged in chat_body_backfill for key-based
--    re-encryption on boot (DATA_KEY never enters Postgres, so SQL cannot
--    produce FieldCrypto ciphertext itself);
--  - `body` is wiped immediately, kept only for compatibility, and constrained
--    to '' so plaintext can never be written to it again;
--  - body_enc is NOT NULL so every chat row goes through PgChat's encrypt path.

ALTER TABLE chat_messages ADD COLUMN IF NOT EXISTS body_enc BYTEA;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = current_schema()
       AND table_name = 'chat_messages'
       AND column_name = 'body'
  ) THEN
    CREATE TABLE IF NOT EXISTS chat_body_backfill (
      id UUID PRIMARY KEY,
      body_plain TEXT NOT NULL
    );
    INSERT INTO chat_body_backfill (id, body_plain)
    SELECT id, body FROM chat_messages
     WHERE body IS NOT NULL AND body <> '' AND body_enc IS NULL
    ON CONFLICT (id) DO NOTHING;
    -- No plaintext stays in the active chat table.
    UPDATE chat_messages SET body = '' WHERE body IS NULL OR body <> '';
    ALTER TABLE chat_messages ALTER COLUMN body SET DEFAULT '';
    IF NOT EXISTS (
      SELECT 1 FROM pg_constraint
       WHERE conrelid = 'chat_messages'::regclass
         AND conname = 'chat_messages_body_no_plain'
    ) THEN
      ALTER TABLE chat_messages ADD CONSTRAINT chat_messages_body_no_plain CHECK (body = '');
    END IF;
  END IF;
END $$;

-- Rows with no ciphertext get an empty sentinel; FieldCrypto rejects it and
-- PgChat renders an empty body rather than ever exposing plaintext.
UPDATE chat_messages SET body_enc = ''::bytea WHERE body_enc IS NULL;
ALTER TABLE chat_messages ALTER COLUMN body_enc SET NOT NULL;
