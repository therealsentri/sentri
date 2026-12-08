-- v88: WhatsApp-style chat upgrades.
--  - edited_at: the sender corrected the body (24h window enforced in code).
--  - media_mime / media_data: an attached photo or voice note, encrypted at
--    rest on the message row itself, so access control and the 90-day purge
--    are exactly the message's own.
ALTER TABLE chat_messages ADD COLUMN IF NOT EXISTS edited_at BIGINT;
ALTER TABLE chat_messages ADD COLUMN IF NOT EXISTS media_mime TEXT;
ALTER TABLE chat_messages ADD COLUMN IF NOT EXISTS media_data BYTEA;
