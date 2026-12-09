-- v90: WhatsApp-style "delete for everyone" on chat.
--  - deleted_at: the sender withdrew the message. The row stays (a tombstone
--    both sides render as "This message was deleted"), and delivery/read
--    history is untouched — deleting is not un-reading.
ALTER TABLE chat_messages ADD COLUMN IF NOT EXISTS deleted_at BIGINT;
